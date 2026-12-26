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
    [string]$ExpectedHostedReportSha256
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'Common-AzurePublish.ps1')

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

# Resolve the smoke policy once, before any provisioning or publication.
$requireDenial = $false
if ($RunSmokeTest -and -not $PlanOnly) {
    $hasBearer = -not [string]::IsNullOrWhiteSpace($AccessToken)
    $mode = & (Join-Path $PSScriptRoot 'Get-DeploymentMode.ps1')
    if ($RequireManagedHostedAuth -and $mode.RequiresHostedSurface) {
        $skipAuthSetup = Resolve-BooleanString -Value (Get-EnvironmentValue -Name 'SKIP_HOSTED_AUTH_SETUP') -Default $false
        $requireDenial = -not $skipAuthSetup
        if ($requireDenial -and $hasBearer) {
            throw 'Anonymous denial cannot be tested with a bearer. Run viewer verification separately.'
        }
    }
    if ($mode.RequiresHostedSurface -and $mode.EffectivePackageMode -in @('hosted','dual')) {
        if (($hasBearer -or $ExpectedHostedReportSha256) -and
            (-not $hasBearer -or $ExpectedHostedReportSha256 -notmatch '\A[0-9a-f]{64}\z')) {
            throw 'Hosted viewer smoke requires a bearer and an independently approved hosted report SHA-256.'
        }
    } elseif ($ExpectedHostedReportSha256) {
        throw 'Expected hosted report SHA-256 requires a hosted split-assets report.'
    }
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
    & (Join-Path $PSScriptRoot 'Publish-Deployment.ps1') -SubscriptionId $SubscriptionId -TenantId $TenantId -ResourceGroupName $resolvedResourceGroupName -ManualOnly:$ManualOnly
}

if ($RunSmokeTest) {
    if ([string]::IsNullOrWhiteSpace($resolvedResourceGroupName)) {
        throw 'ResourceGroupName is required for live smoke testing.'
    }
    $expectation = @{}
    if ($ExpectedHostedReportSha256) { $expectation.ExpectedHostedReportSha256 = $ExpectedHostedReportSha256 }
    & (Join-Path $PSScriptRoot 'Test-LiveDeployment.ps1') @expectation -SubscriptionId $SubscriptionId -TenantId $TenantId `
        -ResourceGroupName $resolvedResourceGroupName -AccessToken $AccessToken `
        -RequireAnonymousDenial:$requireDenial -AllowManagedLoginRedirect:$requireDenial
}
