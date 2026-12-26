#Requires -Version 7.6

[CmdletBinding()]
param(
    [string]$SubscriptionId,
    [string]$TenantId,
    [string]$ResourceGroupName = $env:AZURE_RESOURCE_GROUP,
    [switch]$PlanOnly,
    [switch]$SkipProvision,
    [switch]$SkipPublish,
    [switch]$SkipValidation,
    [switch]$ManualOnly,
    [switch]$RunSmokeTest,
    [switch]$RequireManagedHostedAuth,
    [string]$AccessToken,
    [string]$ExpectedHostedReportSha256,
    [ValidateSet('AllowedViewer','DeniedViewer','WrongAudience', IgnoreCase = $false)][string]$ViewerScenario,
    [string]$ExpectedHostedOrigin,
    [string]$ExpectedContainerAppResourceId,
    [switch]$SweepHostedProtection
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'Common-AzurePublish.ps1')
. (Join-Path $PSScriptRoot 'HostedSmokePolicy.ps1')
. (Join-Path $PSScriptRoot 'HostedAudience.ps1')

if (($SweepHostedProtection -or $ViewerScenario -or $ExpectedHostedOrigin -or $ExpectedContainerAppResourceId) -and
    (-not $RunSmokeTest -or $PlanOnly)) {
    throw 'Hosted viewer inputs and protection sweeps require -RunSmokeTest without -PlanOnly.'
}

function Get-VerifiedAzdSelection {
    $selected = Get-AzdEnvironmentValues -RequireSuccessfulRead
    if ($selected['AZURE_SUBSCRIPTION_ID'] -ine $script:PublishTarget.SubscriptionId -or
        $selected['AZURE_TENANT_ID'] -ine $script:PublishTarget.TenantId) {
        throw 'The selected azd environment must match the explicit subscription and tenant.'
    }
    return $selected
}

if ($ManualOnly) {
    $mode = & (Join-Path $PSScriptRoot 'Get-DeploymentMode.ps1')
    Assert-ManualAutomationMode -Mode $mode
    if (-not $PlanOnly -and -not $SkipProvision) {
        throw '-ManualOnly requires -SkipProvision for publication to a separately provisioned isolated Automation account.'
    }
}

function Get-DeploymentPolicy {
    param([hashtable]$Selection, [switch]$ProvisioningInputs)

    $mode = & (Join-Path $PSScriptRoot 'Get-DeploymentMode.ps1') -SelectedEnvironment $Selection -ProvisioningInputs:$ProvisioningInputs
    $managed = $false
    if ($mode.RequiresHostedSurface) {
        $managed = Test-ManagedHostedMode -Selection $Selection
    }
    $hasBearer = $RunSmokeTest -and -not [string]::IsNullOrWhiteSpace($AccessToken)
    if ($RequireManagedHostedAuth -and $managed -and $hasBearer) {
        throw 'Anonymous denial cannot be tested with a bearer. Run viewer verification separately.'
    }
    if ($RunSmokeTest) {
        $group = if ($ResourceGroupName) { $ResourceGroupName } else { $Selection['AZURE_RESOURCE_GROUP'] }
        $sub = if ($SubscriptionId) { $SubscriptionId } else { $Selection['AZURE_SUBSCRIPTION_ID'] }
        Resolve-HostedSmokeScenario -Mode $mode -HasBearer $hasBearer -ViewerScenario $ViewerScenario `
            -ExpectedHostedReportSha256 $ExpectedHostedReportSha256 -SweepHostedProtection $SweepHostedProtection `
            -ExpectedHostedOrigin $ExpectedHostedOrigin -ExpectedContainerAppResourceId $ExpectedContainerAppResourceId `
            -SubscriptionId $sub -ResourceGroupName $group | Out-Null
    }
    return [pscustomobject]@{
        Mode = "$($mode.ComputeKind)/$($mode.WebKind)/$($mode.EffectivePackageMode)"
        Managed = $managed
        # Pure smoke against an existing surface does not configure an audience.
        Audience = if ($managed -and (-not $SkipProvision -or -not $SkipPublish)) {
            Resolve-ManagedAudience -Selection $Selection
        }
        RequireDenial = $RequireManagedHostedAuth -and $managed
    }
}

function Get-VerifiedDeploymentPolicy {
    param([hashtable]$Selection, [switch]$ProvisioningInputs)

    $current = Get-DeploymentPolicy -Selection $Selection -ProvisioningInputs:$ProvisioningInputs
    if ($current.Mode -cne $intent.Mode -or $current.Managed -ne $intent.Managed -or
        -not [string]::Equals($current.Audience, $intent.Audience, [StringComparison]::Ordinal)) {
        throw 'Deployment smoke policy changed. Verify the selected mode and auth choice before continuing.'
    }
    return $current
}

function Get-DeploymentEnvironment {
    # Explicit targets can run without azd. Never substitute defaults for a failed azd read.
    $hasAzd = $null -ne (Get-Command -Name 'azd' -ErrorAction SilentlyContinue)
    return Get-AzdEnvironmentValues -Refresh -RequireSuccessfulRead:$hasAzd
}

function Get-CurrentDeploymentPolicy {
    if ($SkipProvision) {
        $selection = Get-DeploymentEnvironment
    } else {
        $selection = Get-VerifiedAzdSelection
        if ($selection['AZURE_RESOURCE_GROUP'] -ine $resolvedResourceGroupName) {
            throw 'The selected azd resource group changed after provisioning.'
        }
    }
    return Get-VerifiedDeploymentPolicy -Selection $selection
}

if (($RunSmokeTest -or -not $SkipPublish) -and -not $PlanOnly) {
    # With no provision stage the current resolved outputs are already authoritative.
    $initial = Get-DeploymentEnvironment
    $intent = Get-DeploymentPolicy -Selection $initial -ProvisioningInputs:(-not $SkipProvision)
}

Initialize-PublishTarget -SubscriptionId $SubscriptionId -TenantId $TenantId
$SubscriptionId = $script:PublishTarget.SubscriptionId
$TenantId = $script:PublishTarget.TenantId


if ((-not $SkipProvision -or $PlanOnly) -and -not (Get-Command -Name 'azd' -ErrorAction SilentlyContinue)) {
    throw 'Azure Developer CLI (azd) is required.'
}

if (-not $SkipValidation) {
    & (Join-Path $PSScriptRoot 'Validate-Repository.ps1') -ValidateAllUpstreamContracts
}

if (-not $SkipProvision -or $PlanOnly) {
    $provisionArguments = @('provision')
    if ($PlanOnly) {
        $provisionArguments += '--preview'
    }

    Assert-PublishTarget
    $selected = Get-VerifiedAzdSelection
    if (-not [string]::IsNullOrWhiteSpace($ResourceGroupName) -and
        -not [string]::Equals($selected['AZURE_RESOURCE_GROUP'], $ResourceGroupName, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The selected azd resource group must match the explicit resource group before provisioning.'
    }

    if (-not $PlanOnly) {
        if ($RunSmokeTest -or -not $SkipPublish) {
            Get-VerifiedDeploymentPolicy -Selection $selected -ProvisioningInputs | Out-Null
        } else {
            # Provision-only still runs the managed hosted preprovision hook.
            Get-DeploymentPolicy -Selection $selected -ProvisioningInputs | Out-Null
        }
    }
    & azd @provisionArguments
    if ($LASTEXITCODE -ne 0) {
        throw "azd $($provisionArguments -join ' ') failed."
    }
    if ($PlanOnly) {
        return
    }

    if ([string]::IsNullOrWhiteSpace($ResourceGroupName) -and (-not $SkipPublish -or $RunSmokeTest)) {
        # Provisioning can create and record the resource group in the selected environment.
        $selected = Get-VerifiedAzdSelection
        $ResourceGroupName = $selected['AZURE_RESOURCE_GROUP']
    }
}

$resolvedResourceGroupName = if ($SkipProvision -and [string]::IsNullOrWhiteSpace($ResourceGroupName)) {
    Get-EnvironmentValue -Name 'AZURE_RESOURCE_GROUP'
}
else {
    $ResourceGroupName
}

if (-not $SkipPublish) {
    if ([string]::IsNullOrWhiteSpace($resolvedResourceGroupName)) {
        throw 'ResourceGroupName could not be resolved after provisioning.'
    }
    $publishPolicy = Get-CurrentDeploymentPolicy
    & (Join-Path $PSScriptRoot 'Publish-Deployment.ps1') -ExpectedDeploymentPolicy $publishPolicy `
        -SubscriptionId $SubscriptionId -TenantId $TenantId -ResourceGroupName $resolvedResourceGroupName -ManualOnly:$ManualOnly
}

if ($RunSmokeTest) {
    if ([string]::IsNullOrWhiteSpace($resolvedResourceGroupName)) {
        throw 'ResourceGroupName is required for live smoke testing.'
    }
    $policy = Get-CurrentDeploymentPolicy
    $requireDenial = $policy.RequireDenial
    $expectation = @{ ExpectedSmokeMode = $policy.Mode }
    foreach ($key in 'ExpectedHostedReportSha256','ViewerScenario','ExpectedHostedOrigin','ExpectedContainerAppResourceId','SweepHostedProtection') {
        if ($PSBoundParameters.ContainsKey($key)) { $expectation[$key] = $PSBoundParameters[$key] }
    }
    & (Join-Path $PSScriptRoot 'Test-LiveDeployment.ps1') @expectation -SubscriptionId $SubscriptionId -TenantId $TenantId `
        -ResourceGroupName $resolvedResourceGroupName -AccessToken $AccessToken `
        -RequireAnonymousDenial:$requireDenial -AllowManagedLoginRedirect:$requireDenial
}
