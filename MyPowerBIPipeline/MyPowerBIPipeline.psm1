function Publish-ReportDevToTest {
<#
.SYNOPSIS
    Promote a report (and dataset) from a Dev workspace to a Test workspace.

.DESCRIPTION
    - Exports a PBIX from a Dev workspace (by ReportId), naming the file after the report.
    - Imports the PBIX into a Test workspace with overwrite.
    - (Optional) Updates dataset SQL connection in Test and refreshes the dataset.
    - Deletes the temp PBIX by default.

.PARAMETER DevWorkspaceId
    The Dev workspace (Group) Id (GUID).

.PARAMETER TestWorkspaceId
    The Test workspace (Group) Id (GUID).

.PARAMETER ReportId
    The Report Id (GUID) in Dev to export.

.PARAMETER OutFolder
    Local folder for temporary PBIX file (default: C:\Temp).

.PARAMETER KeepTempFile
    If specified, keeps the exported PBIX (default behavior is to delete).

.PARAMETER ConnectInteractive
    If specified, calls Connect-PowerBIServiceAccount (interactive). Otherwise, uses existing session.

.PARAMETER TenantId
    Optional tenant Id for Connect-PowerBIServiceAccount.

.PARAMETER UpdateDataSource
    If specified, updates the dataset’s SQL connection in Test using Default.UpdateDatasources (In Group).

.PARAMETER TestServer
    SQL server name to use in Test (required if -UpdateDataSource is used).

.PARAMETER TestDatabase
    SQL database name to use in Test (required if -UpdateDataSource is used).

.PARAMETER RefreshAfterImport
    If specified, triggers a refresh of the imported dataset and waits.

.PARAMETER RefreshTimeoutSeconds
    Maximum wait time for refresh completion (default: 1800 seconds).

.OUTPUTS
    PSCustomObject with Report/ Dataset IDs and outcome flags.

.EXAMPLE
    Publish-ReportDevToTest `
      -DevWorkspaceId 7221c669-b598-42bd-adc6-8b69c9618372 `
      -TestWorkspaceId a369c278-80d0-4c93-b126-652bac6f0453 `
      -ReportId 65cac23d-e84e-4f47-8c79-8800c1874225 `
      -ConnectInteractive `
      -UpdateDataSource -TestServer "test-sql-server" -TestDatabase "test-db" `
      -RefreshAfterImport

#>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][Guid] $DevWorkspaceId,
        [Parameter(Mandatory)][Guid] $TestWorkspaceId,
        [Parameter(Mandatory)][Guid] $ReportId,
        [string] $OutFolder = "C:\Temp",
        [switch] $KeepTempFile,
        [switch] $ConnectInteractive,
        [string] $TenantId,
        [switch] $UpdateDataSource,
        [string] $TestServer,
        [string] $TestDatabase,
        [switch] $RefreshAfterImport,
        [int] $RefreshTimeoutSeconds = 1800
    )

    begin {
        $ErrorActionPreference = 'Stop'
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

        # Load modules
        Import-Module MicrosoftPowerBIMgmt.Profile     -ErrorAction Stop
        Import-Module MicrosoftPowerBIMgmt.Reports     -ErrorAction Stop
        Import-Module MicrosoftPowerBIMgmt.Workspaces  -ErrorAction Stop

        if ($ConnectInteractive) {
            if ($TenantId) {
                Connect-PowerBIServiceAccount -Tenant $TenantId
            } else {
                Connect-PowerBIServiceAccount
            }
        }

        # Ensure export folder
        New-Item -ItemType Directory -Path $OutFolder -Force | Out-Null
    }

    process {
        # Validate Dev visibility
        $wsDev = Get-PowerBIWorkspace -Scope Individual | Where-Object { $_.Id -eq $DevWorkspaceId }
        if (-not $wsDev) { throw "Dev workspace $DevWorkspaceId not visible to the signed-in user." }

        $reportDev = Get-PowerBIReport -WorkspaceId $DevWorkspaceId | Where-Object { $_.Id -eq $ReportId }
        if (-not $reportDev) { throw "Report $ReportId not found in Dev (or insufficient permissions)." }

        # Build PBIX filename from report name (sanitized)
        $invalidChars = [IO.Path]::GetInvalidFileNameChars() -join ''
        $regex        = "[{0}]" -f [Regex]::Escape($invalidChars)
        $reportFile   = ($reportDev.Name -replace $regex, '_') + ".pbix"
        $outFile      = Join-Path $OutFolder $reportFile

        if (Test-Path $outFile) { Remove-Item -Path $outFile -Force }

        Write-Host "Exporting PBIX: $($reportDev.Name) -> $outFile"
        Export-PowerBIReport -Id $ReportId -WorkspaceId $DevWorkspaceId -OutFile $outFile -ErrorAction Stop

        # Import to Test (overwrite)
        Write-Host "Importing into Test workspace (overwrite)..."
        $published = New-PowerBIReport `
            -Path $outFile `
            -WorkspaceId $TestWorkspaceId `
            -ConflictAction CreateOrOverwrite `
            -ErrorAction Stop

        $reportIdInTest  = $published.Id
        $datasetIdInTest = $published.DatasetId

        # Optional: update data source
        $dataSourceUpdated = $false
        if ($UpdateDataSource) {
            if (-not $TestServer -or -not $TestDatabase) {
                throw "When using -UpdateDataSource, you must provide -TestServer and -TestDatabase."
            }

            $token = (Get-PowerBIAccessToken).AccessToken
            $headers = @{ Authorization = "Bearer $token"; "Content-Type" = "application/json" }

            $updateUrl = "https://api.powerbi.com/v1.0/myorg/groups/$TestWorkspaceId/datasets/$datasetIdInTest/Default.UpdateDatasources"
            $bodyObj = @{
                updateDetails = @(
                    @{
                        datasourceSelector = @{
                            datasourceType    = "Sql"
                            connectionDetails = @{
                                server   = ""
                                database = ""
                            }
                        }
                        connectionDetails = @{
                            server   = $TestServer
                            database = $TestDatabase
                        }
                    }
                )
            }
            $bodyJson = $bodyObj | ConvertTo-Json -Depth 10
            Invoke-RestMethod -Method POST -Uri $updateUrl -Headers $headers -Body $bodyJson -ErrorAction Stop | Out-Null
            $dataSourceUpdated = $true
            Write-Host "Dataset connection updated to $TestServer / $TestDatabase"
        }

        # Optional: refresh (and wait)
        $refreshed = $false
        $finalRefreshStatus = $null
        if ($RefreshAfterImport) {
            $token = (Get-PowerBIAccessToken).AccessToken
            $headers = @{ Authorization = "Bearer $token"; "Content-Type" = "application/json" }
            $refreshUrl = "https://api.powerbi.com/v1.0/myorg/groups/$TestWorkspaceId/datasets/$datasetIdInTest/refreshes"

            Write-Host "Triggering refresh..."
            Invoke-RestMethod -Method POST -Uri $refreshUrl -Headers $headers -Body (@{ notifyOption = "NoNotification" } | ConvertTo-Json) -ErrorAction Stop | Out-Null

            $status = "Unknown"
            $elapsed = 0
            do {
                Start-Sleep -Seconds 15
                $elapsed += 15
                $listUrl = "$refreshUrl`?$top=1"
                $r = Invoke-RestMethod -Method GET -Uri $listUrl -Headers $headers -ErrorAction Stop
                $status = $r.value[0].status
                Write-Host ("  Refresh status: {0} (elapsed: {1}s)" -f $status, $elapsed)
            } while ($status -in @("Unknown","InProgress","Queued") -and $elapsed -lt $RefreshTimeoutSeconds)

            $finalRefreshStatus = $status
            $refreshed = ($status -eq "Completed")
            if ($refreshed) { Write-Host "Refresh completed successfully." }
            else { Write-Warning "Refresh finished with status: $status" }
        }

        # Cleanup file (default)
        $deletedTemp = $false
        if (-not $KeepTempFile -and (Test-Path $outFile)) {
            try {
                Remove-Item -Path $outFile -Force -ErrorAction Stop
                $deletedTemp = $true
                Write-Host "Deleted temp file: $outFile"
            } catch {
                Write-Warning "Could not delete temp file $outFile. $_"
            }
        }

        # Return a structured object
        [PSCustomObject]@{
            DevWorkspaceId   = $DevWorkspaceId.Guid
            DevReportId      = $ReportId.Guid
            ExportFile       = $outFile
            TempDeleted      = $deletedTemp
            TestWorkspaceId  = $TestWorkspaceId.Guid
            TestReportId     = $reportIdInTest
            TestDatasetId    = $datasetIdInTest
            DataSourceUpdated= $dataSourceUpdated
            Refreshed        = $refreshed
            RefreshStatus    = $finalRefreshStatus
        }
    }
}