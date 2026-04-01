param($ArgsFile)

# Clear loaded modules except core
Get-Module | Where-Object { $_.Name -ne "Microsoft.PowerShell.Core" } |
    ForEach-Object { Remove-Module $_.Name -Force -ErrorAction Ignore }

# Load args
$params = Get-Content -Raw -Path $ArgsFile | ConvertFrom-Json

# Prep local module folder
$modulesDir = Join-Path (Split-Path $ArgsFile) "FabricModules"
if (-not (Test-Path $modulesDir)) {
    New-Item -ItemType Directory -Path $modulesDir | Out-Null
}

# Download FabricPS-PBIP if missing
$psm1 = Join-Path $modulesDir "FabricPS-PBIP.psm1"
$psd1 = Join-Path $modulesDir "FabricPS-PBIP.psd1"

if (-not (Test-Path $psm1)) {
    Invoke-WebRequest "https://raw.githubusercontent.com/microsoft/Analysis-Services/master/pbidevmode/fabricps-pbip/FabricPS-PBIP.psm1" -OutFile $psm1
    Invoke-WebRequest "https://raw.githubusercontent.com/microsoft/Analysis-Services/master/pbidevmode/fabricps-pbip/FabricPS-PBIP.psd1" -OutFile $psd1
}

Import-Module $psm1 -Force

# Authentication
if ($params.ServicePrincipalId -and $params.ServicePrincipalSecret -and $params.TenantId) {
    Set-FabricAuthToken -ServicePrincipalId $params.ServicePrincipalId `
                        -ServicePrincipalSecret $params.ServicePrincipalSecret `
                        -TenantId $params.TenantId -reset | Out-Null
}
elseif ($params.ConnectInteractive -eq $true) {
    if ($params.TenantId) { Set-FabricAuthToken -TenantId $params.TenantId -reset }
    else { Set-FabricAuthToken -reset }
}
else {
    try { Set-FabricAuthToken | Out-Null } catch { Set-FabricAuthToken -reset }
}

# Resolve PBIP root
if (Test-Path $params.PbipPath -PathType Leaf -and $params.PbipPath -like "*.pbip") {
    $root = Split-Path $params.PbipPath -Parent
} elseif (Test-Path $params.PbipPath -PathType Container) {
    $root = $params.PbipPath
} else {
    throw "Invalid PbipPath"
}

# Find items
$sm = Get-ChildItem -Path $root -Directory -Filter "*.SemanticModel"
$rp = Get-ChildItem -Path $root -Directory -Filter "*.Report"

if ($params.ItemName) {
    $sm = $sm | Where-Object { $_.Name -eq "$($params.ItemName).SemanticModel" }
    $rp = $rp | Where-Object { $_.Name -eq "$($params.ItemName).Report" }
}

if (-not $sm -or -not $rp) { throw "PBIP item folders not found." }

# Apply parameters
if ($params.SemanticModelParameters) {
    Set-SemanticModelParameters -path $sm[0].FullName -parameters $params.SemanticModelParameters
}

# Import PBIP
$imports = Import-FabricItems -workspaceId $params.WorkspaceId -path $root

$semanticModel = $imports | Where-Object { $_.Type -match "SemanticModel" } | Select-Object -First 1
$report        = $imports | Where-Object { $_.Type -match "Report"        } | Select-Object -First 1

if (-not $semanticModel -or -not $report) { throw "PBIP import incomplete." }

# Bind to SCC
$bound = $false
if ($params.BindToConnectionIds) {
    $token = Get-FabricAuthToken
    $headers = @{ Authorization="Bearer $token"; "Content-Type"="application/json" }

    $body = @{
        gatewayObjectId = "00000000-0000-0000-0000-000000000000"
        datasourceObjectIds = $params.BindToConnectionIds
    } | ConvertTo-Json

    $url = "https://api.powerbi.com/v1.0/myorg/groups/$($params.WorkspaceId)/datasets/$($semanticModel.Id)/Default.BindToGateway"
    Invoke-RestMethod -Method POST -Uri $url -Headers $headers -Body $body
    $bound = $true
}

# Optional refresh
$refreshed = $false
$refreshStatus = $null

if ($params.RefreshAfterImport -eq $true) {
    $token = Get-FabricAuthToken
    $headers = @{ Authorization="Bearer $token"; "Content-Type"="application/json" }

    $refreshUrl = "https://api.powerbi.com/v1.0/myorg/groups/$($params.WorkspaceId)/datasets/$($semanticModel.Id)/refreshes"

    Invoke-RestMethod -Method POST -Uri $refreshUrl -Headers $headers `
        -Body (@{ notifyOption="NoNotification" } | ConvertTo-Json)

    $elapsed = 0
    do {
        Start-Sleep -Seconds 15
        $elapsed += 15
        $r = Invoke-RestMethod -Method GET -Uri ($refreshUrl + "?`$top=1") -Headers $headers
        $refreshStatus = $r.value[0].status
    } while ($refreshStatus -in @("Unknown","InProgress","Queued") -and $elapsed -lt $params.RefreshTimeoutSeconds)

    $refreshed = ($refreshStatus -eq "Completed")
}

# Output
[PSCustomObject]@{
    WorkspaceId     = $params.WorkspaceId
    SemanticModelId = $semanticModel.Id
    ReportId        = $report.Id
    BoundToSCC      = $bound
    Refreshed       = $refreshed
    RefreshStatus   = $refreshStatus
} | ConvertTo-Json -Depth 12
