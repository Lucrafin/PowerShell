function Publish-PbipToWorkspace {

    param(
        [Parameter(Mandatory)][Guid] $WorkspaceId,
        [Parameter(Mandatory)][string] $PbipPath,
        [string] $ItemName,
        [switch] $ConnectInteractive,
        [string] $TenantId,
        [string] $ServicePrincipalId,
        [string] $ServicePrincipalSecret,
        [hashtable] $SemanticModelParameters,
        [string[]] $BindToConnectionIds,
        [switch] $RefreshAfterImport,
        [int] $RefreshTimeoutSeconds = 1800
    )

    # Build params for child
    $paramsObj = [PSCustomObject]@{
        WorkspaceId             = $WorkspaceId
        PbipPath                = $PbipPath
        ItemName                = $ItemName
        ConnectInteractive      = $ConnectInteractive.IsPresent
        TenantId                = $TenantId
        ServicePrincipalId      = $ServicePrincipalId
        ServicePrincipalSecret  = $ServicePrincipalSecret
        SemanticModelParameters = $SemanticModelParameters
        BindToConnectionIds     = $BindToConnectionIds
        RefreshAfterImport      = $RefreshAfterImport.IsPresent
        RefreshTimeoutSeconds   = $RefreshTimeoutSeconds
    }

    $argsFile = Join-Path $env:TEMP "pbip_args.json"
    $paramsObj | ConvertTo-Json -Depth 20 | Set-Content -Path $argsFile

    # Locate child script inside module subfolder
    $childScript = Join-Path $PSScriptRoot "Child\Publish-PBIP-Child.ps1"

    # Execute isolated subprocess
    $jsonOutput = pwsh -NoProfile -ExecutionPolicy Bypass `
        -File $childScript `
        -Args $argsFile

    Remove-Item $argsFile -ErrorAction Ignore

    return ($jsonOutput | ConvertFrom-Json -Depth 20)
}