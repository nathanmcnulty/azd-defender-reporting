#Requires -Version 7.6

[CmdletBinding()]
param(
    [string]$SubscriptionId,
    [string]$TenantId,
    [Parameter(Mandatory = $true)]
    [string]$ResourceGroupName,
    [string]$StorageAccountName,
    [string]$ContainerAppName,
    [string]$AccessToken,
    [switch]$RequireAnonymousDenial,
    [switch]$AllowManagedLoginRedirect,
    [int]$MaxAttempts = 12,
    [int]$DelaySeconds = 15,
    [ValidateSet('AllowedViewer','DeniedViewer','WrongAudience', IgnoreCase = $false)][string]$ViewerScenario,
    [string]$ExpectedHostedReportSha256,
    [string]$ExpectedSmokeMode,
    [string]$ExpectedHostedOrigin,
    [string]$ExpectedContainerAppResourceId,
    [switch]$SweepHostedProtection
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($RequireAnonymousDenial -and -not [string]::IsNullOrWhiteSpace($AccessToken)) {
    throw 'Anonymous denial cannot be tested with a bearer.'
}

. (Join-Path $PSScriptRoot 'Common-AzurePublish.ps1')
. (Join-Path $PSScriptRoot 'HostedSmokePolicy.ps1')

Initialize-PublishTarget -SubscriptionId $SubscriptionId -TenantId $TenantId

function Test-SmokeManagedLoginRedirect {
    param([int]$StatusCode, [uri]$Endpoint, [uri]$Location)

    if ($StatusCode -notin @(301, 302, 303, 307, 308) -or $null -eq $Location) { return $false }
    $target = [uri]::new($Endpoint, $Location)
    return ($target.Scheme -ceq 'https' -and
        [string]::Equals($target.IdnHost, $Endpoint.IdnHost, [StringComparison]::OrdinalIgnoreCase) -and
        $target.Port -eq $Endpoint.Port -and -not $target.UserInfo -and -not $target.Fragment -and
        [string]::Equals($target.AbsolutePath, '/.auth/login/aad', [StringComparison]::Ordinal))
}

function Test-SmokeAnonymousResponse {
    param([int]$StatusCode, [switch]$RequireDenial, [bool]$ManagedLoginRedirect)

    if ($RequireDenial -and $StatusCode -notin @(401, 403) -and -not $ManagedLoginRedirect) {
        throw "Hosted surface did not explicitly deny anonymous access (HTTP $StatusCode)."
    }
    if ($StatusCode -notin @(200, 301, 302, 303, 307, 308, 401, 403)) {
        throw "Hosted surface returned unexpected HTTP status $StatusCode."
    }
    return $StatusCode -in @(401, 403)
}

function Get-VerifiedSmokeContainerApp {
    param([string]$Name)

    $containerApp = Get-AzCliJson -Arguments @(
        'resource', 'show',
        '--resource-group', $ResourceGroupName,
        '--resource-type', 'Microsoft.App/containerApps',
        '--name', $Name,
        '--query', '{id:id,fqdn:properties.configuration.ingress.fqdn}',
        '--output', 'json'
    )
    Assert-PublishResourceId -Resource $containerApp -ResourceGroupName $ResourceGroupName -ResourceType 'Microsoft.App/containerApps' -Name $Name
    $fqdn = $containerApp.PSObject.Properties['fqdn']?.Value
    $expectedHost = '\A' + [regex]::Escape($Name) + '(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+\.azurecontainerapps\.io\z'
    if ($fqdn -isnot [string] -or $fqdn -notmatch $expectedHost -or $fqdn.Length -gt 253) {
        throw 'Container App ingress does not match the approved public-cloud endpoint.'
    }
    if ($ExpectedHostedOrigin -and (
        -not [string]::Equals($ExpectedHostedOrigin.TrimEnd('/'), "https://$fqdn", [StringComparison]::Ordinal) -or
        -not [string]::Equals($ExpectedContainerAppResourceId, $containerApp.id, [StringComparison]::OrdinalIgnoreCase))) {
        throw 'The discovered Container App does not match the independently approved origin and resource ID.'
    }
    return [pscustomobject]@{ ResourceId = $containerApp.id; Uri = "https://$fqdn" }
}

function Test-DashboardBlob {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$AccountName,
        [Parameter(Mandatory = $true)]
        [string]$BlobName
    )

    Assert-PublishStorage -StorageAccountName $AccountName -ResourceGroupName $ResourceGroupName
    $blobPath = (@($BlobName -split '/' | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/')
    $uri = "https://$AccountName.blob.core.windows.net/dashboards/$blobPath"
    $headers = @{
        Authorization = 'Bearer {0}' -f (Get-AzAccessToken -Url $uri)
        'x-ms-version' = '2023-11-03'
        'x-ms-date' = [datetime]::UtcNow.ToString('R')
    }
    Assert-PublishTarget
    $response = Invoke-WebRequest -Method Head -Uri $uri -Headers $headers -MaximumRedirection 0 -TimeoutSec 120
    return ([int64]($response.Headers['Content-Length'] | Select-Object -First 1) -gt 0)
}

function Wait-ForDashboardBlob {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$AccountName,
        [Parameter(Mandatory = $true)]
        [string]$BlobName
    )

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            if (Test-DashboardBlob -AccountName $AccountName -BlobName $BlobName) {
                return
            }
        }
        catch {
            if ($attempt -eq $MaxAttempts) {
                throw
            }
        }
        Start-Sleep -Seconds $DelaySeconds
    }
    throw "Dashboard blob '$BlobName' was not available after $MaxAttempts attempts."
}

if (-not (Get-Command -Name 'az' -ErrorAction SilentlyContinue)) {
    throw 'Azure CLI (az) is required for live smoke testing.'
}

$mode = & (Join-Path $PSScriptRoot 'Get-DeploymentMode.ps1')
if ($ExpectedSmokeMode -and $ExpectedSmokeMode -cne "$($mode.ComputeKind)/$($mode.WebKind)/$($mode.EffectivePackageMode)") {
    throw 'Deployment smoke policy changed before the smoke check.'
}
if ($RequireAnonymousDenial -and -not $mode.RequiresHostedSurface) {
    throw 'Anonymous denial requires a hosted surface.'
}
$signedIn = -not [string]::IsNullOrWhiteSpace($AccessToken)
$split = $mode.RequiresHostedSurface -and $mode.EffectivePackageMode -in @('hosted','dual')
$scenario = Resolve-HostedSmokeScenario -Mode $mode -HasBearer $signedIn -ViewerScenario $ViewerScenario `
    -ExpectedHostedReportSha256 $ExpectedHostedReportSha256 -SweepHostedProtection $SweepHostedProtection `
    -ExpectedHostedOrigin $ExpectedHostedOrigin -ExpectedContainerAppResourceId $ExpectedContainerAppResourceId `
    -SubscriptionId $script:PublishTarget.SubscriptionId -ResourceGroupName $ResourceGroupName
$assetContract = Get-HostedAssetsContract
$resolvedStorageAccountName = Resolve-StorageAccountName -ResourceGroupName $ResourceGroupName -RequestedStorageAccountName $StorageAccountName
Assert-PublishStorage -StorageAccountName $resolvedStorageAccountName -ResourceGroupName $ResourceGroupName
if ($mode.RequiresHostedSurface) {
    $resolvedContainerAppName = if ([string]::IsNullOrWhiteSpace($ContainerAppName)) {
        Resolve-SingleResourceNameInGroup -ResourceGroupName $ResourceGroupName -ResourceType 'Microsoft.App/containerApps' -FriendlyName 'Container App'
    }
    else {
        $ContainerAppName
    }
    $boundApp = Get-VerifiedSmokeContainerApp -Name $resolvedContainerAppName
    if (($SweepHostedProtection -or $scenario -in 'AllowedViewer','SelfContained') -and -not ('AzdValidation.HostedReport' -as [type])) {
        Add-Type -Path (Join-Path $PSScriptRoot 'HostedReport.cs')
    }
    if ($scenario -eq 'AllowedViewer' -or $SweepHostedProtection) {
        $required = @($assetContract.assets | Where-Object required | ForEach-Object path)
        if ($assetContract.hostedAssetsDirectory -cne [AzdValidation.HostedReport]::DirectoryName -or
            (Compare-Object $required ([AzdValidation.HostedReport]::Required) -CaseSensitive)) {
            throw 'The required hosted routes differ from the reviewed layout.'
        }
    }
}
$dashboardBlobName = if ($mode.EffectivePackageMode -in @('hosted', 'dual')) {
    [string]$assetContract.dashboardBlobNames.hosted
}
else {
    [string]$assetContract.dashboardBlobNames.selfContained
}

Wait-ForDashboardBlob -AccountName $resolvedStorageAccountName -BlobName $dashboardBlobName

if ($mode.EffectivePackageMode -in @('hosted', 'dual')) {
    foreach ($asset in @($assetContract.assets) | Where-Object { [bool]$_.required }) {
        $blobName = '{0}/{1}' -f $assetContract.hostedAssetsDirectory, $asset.path
        if (-not (Test-DashboardBlob -AccountName $resolvedStorageAccountName -BlobName $blobName)) {
            throw "Required hosted dashboard asset '$blobName' is missing or empty."
        }
    }
}

$result = [ordered]@{
    TenantId = $script:PublishTarget.TenantId
    SubscriptionId = $script:PublishTarget.SubscriptionId
    ResourceGroupName = $ResourceGroupName
    StorageAccountResourceId = "/subscriptions/$($script:PublishTarget.SubscriptionId)/resourceGroups/$ResourceGroupName/providers/Microsoft.Storage/storageAccounts/$resolvedStorageAccountName"
    StorageAccountName = $resolvedStorageAccountName
    DashboardBlobName = $dashboardBlobName
    RequiredAssetCount = @($assetContract.assets | Where-Object { [bool]$_.required }).Count
}

if ($mode.RequiresHostedSurface) {
    # Re-read the bound app and endpoint immediately before sending a caller bearer.
    $app = Get-VerifiedSmokeContainerApp -Name $resolvedContainerAppName
    $uri = $app.Uri
    if ($uri -cne $boundApp.Uri) { throw 'Container App ingress changed during smoke validation.' }
    $observation = [ordered]@{
        ComputeKind = $mode.ComputeKind
        Scenario = $scenario
        HttpStatusCode = $null
        Reason = 'RequestFailed'
        ReportVerified = $false
    }
    $handler = [Net.Http.SocketsHttpHandler]::new()
    $handler.MaxResponseDrainSize = 0
    $handler.AllowAutoRedirect = $false
    $handler.UseCookies = $false
    $client = [Net.Http.HttpClient]::new($handler)
    $deadline = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(30))
    $anonymousAccessDenied = $false
    $anonymousLoginRedirect = $false
    try {
        # Only fixed routes can be requested, regardless of response content or Location.
        if ($SweepHostedProtection) {
            $observation.ProtectionSweepPassed = $false
            $observation.RouteChecks = [Collections.Generic.List[object]]::new()
        }
        $paths = @('')
        if ($scenario -eq 'AllowedViewer' -or $SweepHostedProtection) {
            $paths += [AzdValidation.HostedReport]::Required
        }
        $files = [Collections.Generic.Dictionary[string,byte[]]]::new()
        foreach ($path in $paths) {
            $route = if ($path) { "/$([AzdValidation.HostedReport]::DirectoryName)/$path" } else { '/' }
            $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, "$uri$route")
            $response = $null
            if ($path) {
                $observation.AssetPath = $path
                $observation.AssetStatusCode = $null
            }
            $observation.Reason = 'RequestFailed'
            try {
                if ($path) {
                    # Root was checked after the blob reads. Recheck before each asset, too.
                    $observation.Reason = 'TargetChanged'
                    $fresh = Get-VerifiedSmokeContainerApp -Name $resolvedContainerAppName
                    if ($fresh.Uri -cne $uri) { throw 'Ingress changed.' }
                    $observation.Reason = 'RequestFailed'
                }
                $deadline.Token.ThrowIfCancellationRequested()
                if ($signedIn) {
                    $request.Headers.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $AccessToken)
                }
                $response = $client.SendAsync($request, [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $deadline.Token).GetAwaiter().GetResult()
                $statusCode = [int]$response.StatusCode
                if ($path) { $observation.AssetStatusCode = $statusCode }
                else { $observation.HttpStatusCode = $statusCode }
                $observation.Reason = 'UnexpectedStatus'
                if ($scenario -eq 'Anonymous') {
                    $login = $AllowManagedLoginRedirect -and (Test-SmokeManagedLoginRedirect $statusCode $uri $response.Headers.Location)
                    $denied = Test-SmokeAnonymousResponse $statusCode -RequireDenial:($RequireAnonymousDenial -or $SweepHostedProtection) -ManagedLoginRedirect:$login
                    if (-not $path) {
                        $anonymousAccessDenied = $denied
                        $anonymousLoginRedirect = $login
                    }
                    $observation.Reason = if ($denied) { 'AnonymousDenied' }
                        elseif ($login) { 'ManagedLoginRedirect' }
                        else { 'ReachabilityOnly' }
                }
                elseif ($scenario -eq 'DeniedViewer') {
                    if ($statusCode -ne 403) { throw 'Unexpected status.' }
                    $observation.Reason = 'Forbidden'
                }
                elseif ($scenario -eq 'WrongAudience') {
                    if ($statusCode -ne 401) { throw 'Unexpected status.' }
                    $observation.Reason = 'Unauthorized'
                }
                else {
                    if ($statusCode -ne 200) { throw 'Unexpected status.' }
                    $observation.Reason = 'InvalidBody'
                    $limit = if ($split) { [AzdValidation.HostedReport]::Limit($path) } else { 32MB }
                    if ($response.Content.Headers.ContentLength -gt $limit) { throw 'Oversized body.' }
                    $stream = $response.Content.ReadAsStreamAsync($deadline.Token).GetAwaiter().GetResult()
                    $files[$path] = [AzdValidation.HostedReport]::Read($stream, $limit, $deadline.Token)
                    if ($null -ne $response.Content.Headers.ContentLength -and
                        $files[$path].Length -ne $response.Content.Headers.ContentLength) { throw 'Incomplete body.' }
                }
                if ($SweepHostedProtection) {
                    $observation.RouteChecks.Add([pscustomobject]@{
                        Route = $route
                        HttpStatusCode = $statusCode
                        Reason = $observation.Reason
                    })
                }
            } finally {
                if ($response) { $response.Dispose() }
                $request.Dispose()
            }
        }
        if ($SweepHostedProtection) {
            $observation.Remove('AssetPath')
            $observation.Remove('AssetStatusCode')
            $observation.ProtectionSweepPassed = $true
            $observation.Reason = $observation.RouteChecks[0].Reason
        }
        elseif ($scenario -eq 'AllowedViewer') {
            $observation.Remove('AssetPath')
            $observation.Remove('AssetStatusCode')
            $observation.Reason = 'InvalidReport'
            $report = [AzdValidation.HostedReport]::Measure($files, $uri, $mode.ComputeKind, (Get-UpstreamCompatibilityLock).commit, $deadline.Token)
            if ($report.ReportSha256 -ne $ExpectedHostedReportSha256) {
                $observation.Reason = 'ReportMismatch'
                throw 'Unexpected report.'
            }
            $observation.RequiredAssetsVerified = $paths.Count - 1
            $observation.Report = $report
            $observation.ReportVerified = $true
            $observation.Reason = 'ReportMatched'
        }
        elseif ($scenario -eq 'SelfContained') {
            if ([Text.Encoding]::UTF8.GetString($files['']) -match 'The dashboard has not been generated yet') {
                throw 'Placeholder.'
            }
            $observation.Reason = 'ReachabilityOnly'
        }
    } catch {
        if ($deadline.IsCancellationRequested) { $observation.Reason = 'Timeout' }
        $status = if ($observation.Contains('AssetStatusCode')) { $observation.AssetStatusCode } else { $observation.HttpStatusCode }
        $failure = [InvalidOperationException]::new("Hosted check failed ($scenario, $($observation.Reason), HTTP $status).")
        $failure.Data['HostedObservation'] = [pscustomobject]$observation
        throw $failure
    } finally {
        $deadline.Dispose()
        $client.Dispose()
    }
    $result.HostedObservation = [pscustomobject]$observation
    $result.ContainerAppResourceId = $app.ResourceId
    $result.AnonymousAccessDenied = $anonymousAccessDenied
    $result.AnonymousLoginRedirect = $anonymousLoginRedirect
    $result.ContainerAppName = $resolvedContainerAppName
    $result.ContainerAppUrl = $uri
    $result.HttpStatusCode = $observation.HttpStatusCode
}

[PSCustomObject]$result
