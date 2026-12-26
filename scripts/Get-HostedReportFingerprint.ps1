#Requires -Version 7.6
# Use only the approved generator output and its private normalized validation sidecar.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Directory,
    [Parameter(Mandatory)][ValidateSet('functionapp','automation')][string]$ComputeKind,
    [Parameter(Mandatory)][string]$Origin
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Common-AzurePublish.ps1')
if (-not ('AzdValidation.HostedReport' -as [type])) {
    Add-Type -Path (Join-Path $PSScriptRoot 'HostedReport.cs')
}
if ($Origin -cnotmatch '\Ahttps://[a-z0-9-]+(?:\.[a-z0-9-]+)+\.azurecontainerapps\.io/?\z') {
    throw 'Expected an exact HTTPS Container App origin.'
}

function Read-ApprovedFile([string]$RelativePath, [int]$Limit) {
    $stream = [IO.File]::OpenRead((Join-Path $directoryPath $RelativePath))
    try { return ,([AzdValidation.HostedReport]::Read($stream, $Limit, [Threading.CancellationToken]::None)) }
    finally { $stream.Dispose() }
}

$contract = Get-HostedAssetsContract
$commit = (Get-UpstreamCompatibilityLock).commit
try {
    $directoryPath = (Resolve-Path -LiteralPath $Directory).ProviderPath
    $files = [Collections.Generic.Dictionary[string,byte[]]]::new()
    $html = $contract.dashboardBlobNames.hosted
    $files[''] = Read-ApprovedFile $html ([AzdValidation.HostedReport]::Limit(''))
    foreach ($path in [AzdValidation.HostedReport]::Required) {
        $files[$path] = Read-ApprovedFile "$($contract.hostedAssetsDirectory)/$path" ([AzdValidation.HostedReport]::Limit($path))
    }
    $report = [AzdValidation.HostedReport]::Measure($files, $Origin.TrimEnd('/'), $ComputeKind.ToLowerInvariant(), $commit, [Threading.CancellationToken]::None)
    $report.CheckNormalized((Read-ApprovedFile "$html.validation.json" 2MB))
    $report
} catch {
    throw 'Approved hosted output or normalized validation sidecar failed verification.'
}
