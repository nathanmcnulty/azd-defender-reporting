#Requires -Version 7.6

[CmdletBinding()]
param(
    [switch]$ApplyDefaults,
    [switch]$PersistAzdEnv,
    [switch]$CheckUpstreamPath,
    [string]$CommandName = 'manual'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptRoot = Split-Path -Path $PSCommandPath -Parent
$repoRoot = Split-Path -Path $scriptRoot -Parent

. (Join-Path $scriptRoot 'Common-AzurePublish.ps1')

# Persistent defaults depend on a fresh, valid snapshot of the selected environment.
if ($CommandName -in 'preprovision', 'predeploy') {
    # Check the same snapshot before persisting any defaults or discovering an identity.
    . (Join-Path $scriptRoot 'HostedAudience.ps1')
    $selection = Get-AzdEnvironmentValues -RequireSuccessfulRead
    $intent = & (Join-Path $scriptRoot 'Get-DeploymentMode.ps1') -SelectedEnvironment $selection -ProvisioningInputs:($CommandName -eq 'preprovision')
    if ($intent.RequiresHostedSurface -and (Test-ManagedHostedMode -Selection $selection)) {
        Resolve-ManagedAudience -Selection $selection | Out-Null
    }
} elseif ($ApplyDefaults -and $PersistAzdEnv) {
    Get-AzdEnvironmentValues -RequireSuccessfulRead | Out-Null
}

function Set-ProcessAndAzdDefault {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [Parameter(Mandatory = $true)]
        [string]$Value
    )

    $current = [Environment]::GetEnvironmentVariable($Name, 'Process')
    if (-not [string]::IsNullOrWhiteSpace($current) -or -not $ApplyDefaults) {
        return
    }

    if ($PersistAzdEnv) {
        $azd = Get-Command -Name 'azd' -ErrorAction Stop
        & $azd.Source env set $Name $Value | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "Unable to persist azd environment default '$Name'."
        }
    }

    [Environment]::SetEnvironmentVariable($Name, $Value, 'Process')
}

function Set-DeployerPrincipalDefaults {
    [CmdletBinding()]
    param()

    if (-not [string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable('DEPLOYER_PRINCIPAL_ID', 'Process'))) {
        return
    }

    Initialize-PublishTarget
    $account = Get-AzCliJson -Arguments @('account', 'show', '--output', 'json')
    if ($account.user.type -eq 'user') {
        $principal = Invoke-AzRestJson -Method GET -Url 'https://graph.microsoft.com/v1.0/me?$select=id'
        Set-ProcessAndAzdDefault -Name 'DEPLOYER_PRINCIPAL_ID' -Value ([string]$principal.id)
        Set-ProcessAndAzdDefault -Name 'DEPLOYER_PRINCIPAL_TYPE' -Value 'User'
    } else {
        $appId = [guid]::Parse([string]$account.user.name).ToString()
        $principal = Invoke-AzRestJson -Method GET -Url "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=appId%20eq%20'$appId'&`$select=id"
        if (@($principal.value).Count -ne 1) { throw 'The selected deployer service principal is ambiguous.' }
        Set-ProcessAndAzdDefault -Name 'DEPLOYER_PRINCIPAL_ID' -Value ([string]$principal.value[0].id)
        Set-ProcessAndAzdDefault -Name 'DEPLOYER_PRINCIPAL_TYPE' -Value 'ServicePrincipal'
    }
}

function Import-AzdEnvironmentValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name
    )

    $processValue = [Environment]::GetEnvironmentVariable($Name, 'Process')
    if (-not [string]::IsNullOrWhiteSpace($processValue)) {
        return $processValue
    }

    $azdValues = Get-AzdEnvironmentValues
    if (-not $azdValues.ContainsKey($Name)) {
        return $null
    }

    $resolvedValue = [string]$azdValues[$Name]
    if ([string]::IsNullOrWhiteSpace($resolvedValue)) {
        return $null
    }

    [Environment]::SetEnvironmentVariable($Name, $resolvedValue, 'Process')
    return $resolvedValue
}

function Test-CanPrompt {
    [CmdletBinding()]
    param()

    if ($env:CI -or $env:GITHUB_ACTIONS) {
        return $false
    }

    try {
        $null = $Host.UI.RawUI
        return [Environment]::UserInteractive
    }
    catch {
        return $false
    }
}

function Resolve-HostedAuthSecurityGroupSetting {
    [CmdletBinding()]
    param(
        [string]$CurrentValue,
        [bool]$RequiresHostedSurface,
        [bool]$SkipHostedAuthSetup
    )

    if (-not [string]::IsNullOrWhiteSpace($CurrentValue) -or -not $RequiresHostedSurface -or $SkipHostedAuthSetup) {
        return $CurrentValue
    }

    if ($CommandName -notin @('preprovision', 'publish-deployment')) {
        return $CurrentValue
    }

    if (-not (Test-CanPrompt)) {
        return $CurrentValue
    }

    if ((Get-EnvironmentValue -Name 'HOSTED_AUTH_ALLOW_TENANT_WIDE') -eq 'true') { return $null }
    Write-Warning 'Managed publication requires a viewer group or explicit HOSTED_AUTH_ALLOW_TENANT_WIDE=true approval.'
    $promptValue = Read-Host 'HOSTED_AUTH_SECURITY_GROUP'
    if ([string]::IsNullOrWhiteSpace($promptValue)) {
        return $null
    }

    $resolvedValue = $promptValue.Trim()
    Set-ProcessAndAzdDefault -Name 'HOSTED_AUTH_SECURITY_GROUP' -Value $resolvedValue
    return $resolvedValue
}

@(
    'AZURE_RESOURCE_GROUP',
    'COMPUTE_KIND',
    'WEB_KIND',
    'DASHBOARD_PACKAGE_MODE',
    'SKIP_HOSTED_AUTH_SETUP',
    'HOSTED_AUTH_SECURITY_GROUP',
    'HOSTED_AUTH_ALLOW_TENANT_WIDE',
    'HOSTED_AUTH_APP_DISPLAY_NAME',
    'DEFENDER_REPORTING_REPO',
    'DEFENDER_REPORTING_REF',
    'DEFENDER_REPORTING_PATH',
    'DEPLOYER_PRINCIPAL_ID',
    'DEPLOYER_PRINCIPAL_TYPE'
) | ForEach-Object {
    Import-AzdEnvironmentValue -Name $_ | Out-Null
}

# Resolved deployment outputs outrank raw selectors. Keep defaults out of the
# raw azd settings when a resolved output already supplies the effective choice.
if (-not (Get-EnvironmentValue -Name 'computeKindResolved')) {
    Set-ProcessAndAzdDefault -Name 'COMPUTE_KIND' -Value 'functionapp'
}
if (-not (Get-EnvironmentValue -Name 'webKindResolved')) {
    Set-ProcessAndAzdDefault -Name 'WEB_KIND' -Value 'containerapp'
}
if (-not (Get-EnvironmentValue -Name 'dashboardPackageModeResolved')) {
    Set-ProcessAndAzdDefault -Name 'DASHBOARD_PACKAGE_MODE' -Value 'auto'
}
Set-ProcessAndAzdDefault -Name 'SKIP_HOSTED_AUTH_SETUP' -Value 'false'
$compatibilityLock = Get-UpstreamCompatibilityLock
Set-ProcessAndAzdDefault -Name 'DEFENDER_REPORTING_REPO' -Value ([string]$compatibilityLock.repository)
Set-ProcessAndAzdDefault -Name 'DEFENDER_REPORTING_REF' -Value ([string]$compatibilityLock.ref)

# Offline validation and publication do not infer an ambient deployer identity.
if ($CommandName -eq 'preprovision') { Set-DeployerPrincipalDefaults }

$mode = & (Join-Path $scriptRoot 'Get-DeploymentMode.ps1')
$resolvedSkipHostedAuthSetup = Resolve-BooleanString -Value (Get-EnvironmentValue -Name 'SKIP_HOSTED_AUTH_SETUP') -Default $false
$hostedAuthSecurityGroup = Resolve-HostedAuthSecurityGroupSetting `
    -CurrentValue (Get-EnvironmentValue -Name 'HOSTED_AUTH_SECURITY_GROUP') `
    -RequiresHostedSurface ([bool]$mode.RequiresHostedSurface) `
    -SkipHostedAuthSetup $resolvedSkipHostedAuthSetup
$deployerPrincipalId = Get-EnvironmentValue -Name 'DEPLOYER_PRINCIPAL_ID'
$deployerPrincipalType = Get-EnvironmentValue -Name 'DEPLOYER_PRINCIPAL_TYPE'
$upstreamRepository = Get-EnvironmentValue -Name 'DEFENDER_REPORTING_REPO'
$upstreamRef = Get-EnvironmentValue -Name 'DEFENDER_REPORTING_REF'
$upstreamPath = Get-EnvironmentValue -Name 'DEFENDER_REPORTING_PATH'

if ($CheckUpstreamPath -and -not [string]::IsNullOrWhiteSpace($upstreamPath)) {
    $fullPath = [System.IO.Path]::GetFullPath($upstreamPath)
    if (-not (Test-Path -LiteralPath $fullPath -PathType Container)) {
        throw "DEFENDER_REPORTING_PATH does not exist: $fullPath"
    }
}

$azdPath = (Get-Command -Name 'azd' -ErrorAction SilentlyContinue)?.Source
$azPath = (Get-Command -Name 'az' -ErrorAction SilentlyContinue)?.Source

Write-Output "[$CommandName] Wrapper environment contract"
Write-Output "  Repo root: $repoRoot"
Write-Output "  Compute kind: $($mode.ComputeKind)"
Write-Output "  Web kind: $($mode.WebKind)"
Write-Output "  Requested package mode: $($mode.RequestedPackageMode)"
Write-Output "  Effective package mode: $($mode.EffectivePackageMode)"
Write-Output "  Skip hosted auth setup: $resolvedSkipHostedAuthSetup"
Write-Output "  Hosted auth security group: $(if ([string]::IsNullOrWhiteSpace($hostedAuthSecurityGroup)) { '<not set>' } else { '<selected>' })"
Write-Output "  Upstream repo: $upstreamRepository"
Write-Output "  Upstream ref: $upstreamRef"
Write-Output "  Upstream path override: $(if ([string]::IsNullOrWhiteSpace($upstreamPath)) { '<none>' } else { [System.IO.Path]::GetFullPath($upstreamPath) })"
Write-Output "  Deployer principal id: $(if ([string]::IsNullOrWhiteSpace($deployerPrincipalId)) { '<not set>' } else { $deployerPrincipalId })"
Write-Output "  Deployer principal type: $(if ([string]::IsNullOrWhiteSpace($deployerPrincipalType)) { '<not set>' } else { $deployerPrincipalType })"
Write-Output "  azd: $(if ($azdPath) { $azdPath } else { '<missing>' })"
Write-Output "  az: $(if ($azPath) { $azPath } else { '<missing>' })"

$shouldWarnAboutHostedAuth = $CommandName -in @('preprovision', 'publish-deployment', 'predeploy', 'postdeploy')
if ($shouldWarnAboutHostedAuth -and $mode.RequiresHostedSurface -and -not $resolvedSkipHostedAuthSetup -and [string]::IsNullOrWhiteSpace($hostedAuthSecurityGroup)) {
    if ((Get-EnvironmentValue -Name 'HOSTED_AUTH_ALLOW_TENANT_WIDE') -ne 'true') {
        Write-Warning 'Before managed publication, specify the approved group or set HOSTED_AUTH_ALLOW_TENANT_WIDE=true with owner approval.'
    }
}

Write-Output '  Publish RBAC note: template upload, package upload, and SAS generation use storage data-plane APIs. The signed-in principal or DEPLOYER_PRINCIPAL_ID needs Storage Blob Data Contributor on the wrapper storage account.'

[PSCustomObject]@{
    ComputeKind = $mode.ComputeKind
    WebKind = $mode.WebKind
    RequestedPackageMode = $mode.RequestedPackageMode
    EffectivePackageMode = $mode.EffectivePackageMode
    SkipHostedAuthSetup = $resolvedSkipHostedAuthSetup
    HostedAuthSecurityGroup = $hostedAuthSecurityGroup
    UpstreamRepository = $upstreamRepository
    UpstreamRef = $upstreamRef
    UpstreamPath = $upstreamPath
    DeployerPrincipalId = $deployerPrincipalId
    DeployerPrincipalType = $deployerPrincipalType
    AzdPath = $azdPath
    AzPath = $azPath
}
