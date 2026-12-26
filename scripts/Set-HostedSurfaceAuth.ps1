#Requires -Version 7.6

[CmdletBinding()]
param(
    [string]$SubscriptionId,
    [string]$TenantId,
    [Parameter(Mandatory = $true)]
    [string]$ResourceGroupName,
    [Parameter(Mandatory = $true)]
    [string]$ContainerAppName,
    [string]$SecurityGroup = '',
    [string]$AppRegistrationDisplayName = '',
    [switch]$SkipAuthSetup,
    [object]$ExpectedAuthPlan,
    [switch]$PlanOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'Common-AzurePublish.ps1')

Initialize-PublishTarget -SubscriptionId $SubscriptionId -TenantId $TenantId
$SubscriptionId = $script:PublishTarget.SubscriptionId
$TenantId = $script:PublishTarget.TenantId


$containerAppApiVersion = '2024-03-01'
$graphApiBaseUrl = 'https://graph.microsoft.com'
$msGraphResourceAppId = '00000003-0000-0000-c000-000000000000'
$delegatedPermissions = @(
    @{ id = '37f7f235-527c-4136-accd-4a02d197296e'; type = 'Scope' }
    @{ id = '64a6cdd6-aab1-4aaf-94b8-3cc8405e90d0'; type = 'Scope' }
    @{ id = '14dad69e-099b-42c9-810b-d002981feec1'; type = 'Scope' }
)
$zeroGuid = '00000000-0000-0000-0000-000000000000'

function Escape-ODataStringLiteral {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Value
    )

    return $Value.Replace("'", "''")
}

function Join-QueryParameter {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [Parameter(Mandatory = $true)]
        [string]$Value
    )

    return '{0}={1}' -f $Name, [System.Uri]::EscapeDataString($Value)
}

function Resolve-SecurityGroupDefinition {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Group
    )

    $parsedGuid = [guid]::Empty
    if ([guid]::TryParse($Group, [ref]$parsedGuid)) {
        $groupResult = Get-ManagedAuthObject -Url "$graphApiBaseUrl/v1.0/groups/$($parsedGuid.ToString('D'))?`$select=id,displayName,securityEnabled"
        Assert-ManagedObjectId $groupResult.id
        if ([guid]$groupResult.id -ne $parsedGuid -or $groupResult.securityEnabled -isnot [bool] -or -not $groupResult.securityEnabled) {
            throw 'The requested Entra security group could not be verified.'
        }
        return [PSCustomObject]@{ Id = $groupResult.id; DisplayName = [string]$groupResult.displayName }
    }

    $query = Join-QueryParameter -Name '$filter' -Value ("displayName eq '$(Escape-ODataStringLiteral $Group)'")
    $groupMatches = Get-ManagedAuthCandidates -Url "$graphApiBaseUrl/v1.0/groups?$query&`$select=id,displayName,securityEnabled"
    if ($groupMatches.Count -ne 1 -or
        $groupMatches[0].displayName -isnot [string] -or -not $groupMatches[0].displayName.Equals($Group, [StringComparison]::OrdinalIgnoreCase) -or
        $groupMatches[0].securityEnabled -isnot [bool] -or -not $groupMatches[0].securityEnabled) {
        throw 'Expected one verified Entra security group. Pass the exact object ID.'
    }

    return [PSCustomObject]@{
        Id = [string]$groupMatches[0].id
        DisplayName = [string]$groupMatches[0].displayName
    }
}

function Resolve-AppRegistrationDisplayName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ContainerAppName,
        [string]$RequestedDisplayName
    )

    if (-not [string]::IsNullOrWhiteSpace($RequestedDisplayName)) {
        return $RequestedDisplayName
    }

    $environmentName = Get-EnvironmentValue -Name 'AZURE_ENV_NAME'
    if (-not [string]::IsNullOrWhiteSpace($environmentName)) {
        return "Defender Reporting Dashboard ($environmentName)"
    }

    return "Defender Reporting Dashboard ($ContainerAppName)"
}

function Resolve-ExistingApplication {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DisplayName,
        [Parameter(Mandatory = $true)]
        [string]$RedirectUri
    )

    $escapedName = Escape-ODataStringLiteral -Value $DisplayName
    $queryUrl = '{0}/v1.0/applications?{1}&{2}' -f `
        $graphApiBaseUrl, `
        (Join-QueryParameter -Name '$filter' -Value ("displayName eq '$escapedName'")), `
        (Join-QueryParameter -Name '$select' -Value 'id,appId,displayName,signInAudience,web,spa,publicClient')

    $existingApps = Get-ManagedAuthCandidates -Url $queryUrl
    if ($existingApps.Count -gt 1) { throw 'Ambiguous managed Entra application. Specify a unique registration display name.' }
    if ($existingApps.Count -eq 0) { return $null }

    $candidate = $existingApps[0]
    Assert-ManagedObjectId $candidate.appId
    Assert-ManagedRegistration $candidate $RedirectUri
    return $candidate
}

function Ensure-ApplicationRegistration {
    param([string]$DisplayName, [string]$RedirectUri, $ExistingApplication)
    $appBody = @{
        displayName = $DisplayName
        signInAudience = 'AzureADMyOrg'
        web = @{
            redirectUris = @($RedirectUri)
            implicitGrantSettings = @{
                enableIdTokenIssuance = $true
            }
        }
        requiredResourceAccess = @(
            @{
                resourceAppId = $msGraphResourceAppId
                resourceAccess = $delegatedPermissions
            }
        )
    } | ConvertTo-Json -Depth 8

    if ($null -eq $existingApplication) {
        return Invoke-AzRestJson -Method POST -Url "$graphApiBaseUrl/v1.0/applications" -Body $appBody
    }

    Assert-ManagedObjectId $existingApplication.appId
    Invoke-AzRestJson -Method PATCH -Url "$graphApiBaseUrl/v1.0/applications/$($existingApplication.id)" -Body $appBody | Out-Null
    $updated = Get-ManagedAuthObject -Url "$graphApiBaseUrl/v1.0/applications/$($existingApplication.id)?`$select=id,appId"
    Assert-ManagedObjectId $updated.id
    Assert-ManagedObjectId $updated.appId
    if ($updated.id -ne $existingApplication.id -or $updated.appId -ne $existingApplication.appId) {
        throw 'Managed application identity changed after update.'
    }
    return $updated
}

function Resolve-ExistingServicePrincipal {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$AppClientId
    )

    $queryUrl = '{0}/v1.0/servicePrincipals?{1}&{2}' -f `
        $graphApiBaseUrl, `
        (Join-QueryParameter -Name '$filter' -Value ("appId eq '$AppClientId'")), `
        (Join-QueryParameter -Name '$select' -Value 'id,appId,appRoleAssignmentRequired')
    $servicePrincipals = Get-ManagedAuthCandidates -Url $queryUrl

    if ($servicePrincipals.Count -gt 1) {
        throw 'Multiple enterprise applications matched the managed client ID.'
    }

    if ($servicePrincipals.Count -eq 0) { return $null }
    $principal = $servicePrincipals[0]
    Assert-ManagedObjectId $principal.appId
    if ($principal.appId -ne $AppClientId -or $principal.appRoleAssignmentRequired -isnot [bool]) {
        throw 'Invalid enterprise application binding.'
    }
    if ($null -eq $securityGroupDefinition -and $principal.appRoleAssignmentRequired) {
        throw 'Refusing to widen an assignment-restricted enterprise application.'
    }
    if ($null -ne $securityGroupDefinition) {
        Test-ExactGroupAssignment $principal.id $securityGroupDefinition.Id | Out-Null
    }
    return $principal
}

function Ensure-ServicePrincipal {
    param([string]$AppClientId, $ExistingPrincipal)
    if ($null -ne $ExistingPrincipal) { return $ExistingPrincipal }
    Assert-ManagedWriteTarget
    return Invoke-AzRestJson -Method POST -Url "$graphApiBaseUrl/v1.0/servicePrincipals" -Body (@{ appId = $AppClientId } | ConvertTo-Json)
}

function Ensure-DelegatedPermissionGrant {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ServicePrincipalObjectId,
        [Parameter(Mandatory = $true)]
        [string]$AppClientId
    )

    $msGraphSpQueryUrl = '{0}/v1.0/servicePrincipals?{1}&{2}' -f `
        $graphApiBaseUrl, `
        (Join-QueryParameter -Name '$filter' -Value ("appId eq '$msGraphResourceAppId'")), `
        (Join-QueryParameter -Name '$select' -Value 'id')
    $msGraphServicePrincipal = Invoke-AzRestJson -Method GET -Url $msGraphSpQueryUrl
    $msGraphServicePrincipalId = [string]$msGraphServicePrincipal.value[0].id

    $grantQueryUrl = '{0}/v1.0/oauth2PermissionGrants?{1}&{2}' -f `
        $graphApiBaseUrl, `
        (Join-QueryParameter -Name '$filter' -Value ("clientId eq '$ServicePrincipalObjectId' and resourceId eq '$msGraphServicePrincipalId'")), `
        (Join-QueryParameter -Name '$select' -Value 'id,scope')
    $existingGrants = @((Invoke-AzRestJson -Method GET -Url $grantQueryUrl).value)
    if ($existingGrants.Count -gt 0) {
        return
    }

    $grantBody = @{
        clientId = $ServicePrincipalObjectId
        consentType = 'AllPrincipals'
        principalId = $null
        resourceId = $msGraphServicePrincipalId
        scope = 'openid email profile'
    } | ConvertTo-Json

    Assert-ManagedWriteTarget
    try {
        Invoke-AzRestJson -Method POST -Url "$graphApiBaseUrl/v1.0/oauth2PermissionGrants" -Body $grantBody | Out-Null
    }
    catch {
        if ($_.Exception.Message -match 'already exists') {
            return
        }

        $consentUrl = "https://login.microsoftonline.com/$tenantId/adminconsent?client_id=$AppClientId"
        throw "Granting admin consent for openid/email/profile failed. An administrator may need to approve the app first: $consentUrl`n$($_.Exception.Message)"
    }
}

function Ensure-ServicePrincipalAssignmentRequirement {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ServicePrincipalObjectId,
        [Parameter(Mandatory = $true)]
        [bool]$Required
    )

    # Avoid disabling a restriction that changed since discovery.
    if (-not $Required) {
        $current = Get-ManagedAuthObject -Url "$graphApiBaseUrl/v1.0/servicePrincipals/${ServicePrincipalObjectId}?`$select=id,appId,appRoleAssignmentRequired"
        Assert-ManagedObjectId $current.id
        Assert-ManagedObjectId $current.appId
        if ($current.id -ne $ServicePrincipalObjectId -or $current.appId -ne $application.appId -or
            $current.appRoleAssignmentRequired -isnot [bool] -or $current.appRoleAssignmentRequired) {
            throw 'Refusing to widen an unverified or assignment-restricted enterprise application.'
        }
        return
    }
    Assert-ManagedWriteTarget
    $patchBody = @{ appRoleAssignmentRequired = $Required } | ConvertTo-Json
    Invoke-AzRestJson -Method PATCH -Url "$graphApiBaseUrl/v1.0/servicePrincipals/$ServicePrincipalObjectId" -Body $patchBody | Out-Null
}

function Ensure-SecurityGroupAssignment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ServicePrincipalObjectId,
        [Parameter(Mandatory = $true)]
        [string]$SecurityGroupId
    )

    $assignmentBody = @{
        principalId = $SecurityGroupId
        resourceId = $ServicePrincipalObjectId
        appRoleId = $zeroGuid
    } | ConvertTo-Json

    Assert-ManagedWriteTarget
    try {
        Invoke-AzRestJson -Method POST -Url "$graphApiBaseUrl/v1.0/servicePrincipals/$ServicePrincipalObjectId/appRoleAssignments" -Body $assignmentBody | Out-Null
    }
    catch {
        if ($_.Exception.Message -match 'already exists|EntitlementGrant entry already exists|Permission being assigned already exists') {
            return
        }

        throw
    }
}

function Get-CurrentAuthState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$AuthConfigUrl
    )

    $authConfig = Invoke-AzRestJson -Method GET -Url $AuthConfigUrl -AllowNotFound
    $authEnabled = $false
    $clientId = ''
    if ($null -ne $authConfig -and $null -ne $authConfig.properties) {
        $authEnabled = [bool]($authConfig.properties.platform.enabled)
        if ($null -ne $authConfig.properties.identityProviders -and $null -ne $authConfig.properties.identityProviders.azureActiveDirectory) {
            $clientId = [string]$authConfig.properties.identityProviders.azureActiveDirectory.registration.clientId
        }
    }

    return [PSCustomObject]@{
        Enabled = $authEnabled
        ClientId = $clientId
        Raw = $authConfig
    }
}

if (-not (Get-Command -Name 'az' -ErrorAction SilentlyContinue)) {
    throw 'Azure CLI (az) is required for hosted auth configuration.'
}

$resolvedSkipAuthSetup = if ($PSBoundParameters.ContainsKey('SkipAuthSetup')) {
    [bool]$SkipAuthSetup
}
else {
    Resolve-BooleanString -Value (Get-EnvironmentValue -Name 'SKIP_HOSTED_AUTH_SETUP') -Default $false
}

$resolvedSecurityGroup = if ([string]::IsNullOrWhiteSpace($SecurityGroup)) {
    Get-EnvironmentValue -Name 'HOSTED_AUTH_SECURITY_GROUP'
}
else {
    $SecurityGroup
}

$requestedAppRegistrationDisplayName = if ([string]::IsNullOrWhiteSpace($AppRegistrationDisplayName)) {
    Get-EnvironmentValue -Name 'HOSTED_AUTH_APP_DISPLAY_NAME'
}
else {
    $AppRegistrationDisplayName
}

$resolvedAppRegistrationDisplayName = Resolve-AppRegistrationDisplayName `
    -ContainerAppName $ContainerAppName `
    -RequestedDisplayName $requestedAppRegistrationDisplayName

# SubscriptionId and TenantId are the validated explicit selectors.

$containerAppArguments = @(
    'resource', 'show',
    '--resource-group', $ResourceGroupName,
    '--resource-type', 'Microsoft.App/containerApps',
    '--name', $ContainerAppName,
    '--query', '{id:id,fqdn:properties.configuration.ingress.fqdn}',
    '--output', 'json'
)

$containerApp = Get-AzCliJson -Arguments $containerAppArguments
if ($null -eq $containerApp -or [string]::IsNullOrWhiteSpace([string]$containerApp.fqdn)) {
    throw "Container App '$ContainerAppName' was not found in resource group '$ResourceGroupName' or does not expose an ingress FQDN."
}

Assert-PublishResourceId -Resource $containerApp -ResourceGroupName $ResourceGroupName -ResourceType 'Microsoft.App/containerApps' -Name $ContainerAppName

$containerAppUrl = 'https://{0}' -f ([string]$containerApp.fqdn)
$redirectUri = '{0}/.auth/login/aad/callback' -f $containerAppUrl
$authConfigUrl = "https://management.azure.com/subscriptions/$subscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.App/containerApps/$ContainerAppName/authConfigs/current?api-version=$containerAppApiVersion"
if ($resolvedSkipAuthSetup) {
    $currentAuthState = Get-CurrentAuthState -AuthConfigUrl $authConfigUrl
}
else {
    . (Join-Path $PSScriptRoot 'ManagedHostedAuth.ps1')
    . (Join-Path $PSScriptRoot 'HostedAudience.ps1')
    $hasAzd = $null -ne (Get-Command -Name azd -ErrorAction SilentlyContinue)
    $selection = Get-AzdEnvironmentValues -Refresh -RequireSuccessfulRead:$hasAzd
    $resolvedSecurityGroup = Resolve-ManagedAudience -Selection $selection -Group $resolvedSecurityGroup
    $currentAuthState = Get-ManagedAuthBinding
}

$result = [PSCustomObject]@{
    ResourceGroupName = $ResourceGroupName
    ContainerAppName = $ContainerAppName
    ContainerAppUrl = $containerAppUrl
    SkipAuthSetup = $resolvedSkipAuthSetup
    CurrentAuthEnabled = $currentAuthState.Enabled
    AppRegistrationDisplayName = $resolvedAppRegistrationDisplayName
    RedirectUri = $redirectUri
    SecurityGroup = if ([string]::IsNullOrWhiteSpace($resolvedSecurityGroup)) { '' } else { $resolvedSecurityGroup }
    SecurityGroupId = ''
    SecurityGroupDisplayName = ''
    AuthAccessScope = if ($resolvedSkipAuthSetup) { 'ExistingConfiguration' } elseif ([string]::IsNullOrWhiteSpace($resolvedSecurityGroup)) { 'TenantWide' } else { 'SecurityGroupRestricted' }
    AppRegistrationClientId = if ([string]::IsNullOrWhiteSpace($currentAuthState.ClientId)) { '' } else { $currentAuthState.ClientId }
    AuthManagementMode = if ($resolvedSkipAuthSetup) { 'Skipped' } else { 'Managed' }
    ValidationExpectation = if ($resolvedSkipAuthSetup) {
        if ($currentAuthState.Enabled) { 'CurrentAuthState' } else { 'Anonymous200' }
    }
    else {
        'RedirectOrAuthChallenge'
    }
    ReadyToApply = $true
}

if ($resolvedSkipAuthSetup) {
    $result
    return
}

$expectedHost = '\A' + [regex]::Escape($ContainerAppName) + '(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+\.azurecontainerapps\.io\z'
if ($containerApp.fqdn -isnot [string] -or $containerApp.fqdn -notmatch $expectedHost -or $containerApp.fqdn.Length -gt 253) {
    throw 'Container App ingress does not match the approved public-cloud endpoint.'
}

$securityGroupDefinition = $null
if (-not [string]::IsNullOrWhiteSpace($resolvedSecurityGroup)) {
    $securityGroupDefinition = Resolve-SecurityGroupDefinition -Group $resolvedSecurityGroup
    $result.SecurityGroupId = $securityGroupDefinition.Id
    $result.SecurityGroupDisplayName = $securityGroupDefinition.DisplayName
}

$existingApplication = Resolve-ExistingApplication -DisplayName $resolvedAppRegistrationDisplayName -RedirectUri $redirectUri
if ($currentAuthState.ClientId -and ($null -eq $existingApplication -or $existingApplication.appId -ne $currentAuthState.ClientId)) {
    throw 'The current hosted client does not match the selected registration.'
}
$existingPrincipal = $null
if ($null -ne $existingApplication) {
    $existingPrincipal = Resolve-ExistingServicePrincipal -AppClientId $existingApplication.appId
    if ($currentAuthState.Enabled -and $null -eq $existingPrincipal) { throw 'The active enterprise application could not be verified.' }
    $result.AppRegistrationClientId = $existingApplication.appId
}
if ($null -ne $ExpectedAuthPlan) {
    if ($ExpectedAuthPlan.PolicyDigest -cne $currentAuthState.PolicyDigest) {
        throw 'Managed hosted auth policy changed after publisher preflight.'
    }
    foreach ($field in 'ContainerAppUrl','AppRegistrationDisplayName','AppRegistrationClientId','AuthAccessScope','SecurityGroupId') {
        if (-not [string]::Equals($ExpectedAuthPlan.$field, $result.$field, [StringComparison]::Ordinal)) {
            throw 'Managed hosted auth selection changed after publisher preflight.'
        }
    }
}

Assert-ManagedWriteTarget
if ($PlanOnly) {
    $result | Add-Member -NotePropertyName PolicyDigest -NotePropertyValue $currentAuthState.PolicyDigest
    $result
    return
}

$application = Ensure-ApplicationRegistration -DisplayName $resolvedAppRegistrationDisplayName -RedirectUri $redirectUri -ExistingApplication $existingApplication
Assert-ManagedObjectId $application.id
Assert-ManagedObjectId $application.appId
if ($null -eq $existingApplication) {
    $existingPrincipal = Resolve-ExistingServicePrincipal -AppClientId $application.appId
}
$servicePrincipal = Ensure-ServicePrincipal -AppClientId $application.appId -ExistingPrincipal $existingPrincipal
Assert-ManagedObjectId $servicePrincipal.id
Assert-ManagedObjectId $servicePrincipal.appId
if ($servicePrincipal.appId -ne $application.appId) { throw 'Enterprise application client ID mismatch.' }
# Existing enterprise apps passed inventory admission before any writes. A new
# principal can only be inspected once its object ID exists. Admit it before
# consent, assignment policy or assignment writes.
$needsAssignment = $null -ne $securityGroupDefinition -and
    -not (Test-ExactGroupAssignment $servicePrincipal.id $securityGroupDefinition.Id)
Ensure-ServicePrincipalAssignmentRequirement -ServicePrincipalObjectId $servicePrincipal.id -Required ($null -ne $securityGroupDefinition)
Ensure-DelegatedPermissionGrant -ServicePrincipalObjectId $servicePrincipal.id -AppClientId $application.appId
if ($needsAssignment) {
    Ensure-SecurityGroupAssignment -ServicePrincipalObjectId ([string]$servicePrincipal.id) -SecurityGroupId $securityGroupDefinition.Id
}

$authConfigPayload = @{
    properties = @{
        platform = @{
            enabled = $true
        }
        globalValidation = @{
            excludedPaths = @()
            redirectToProvider = 'azureactivedirectory'
            unauthenticatedClientAction = 'RedirectToLoginPage'
        }
        identityProviders = @{
            azureActiveDirectory = @{
                enabled = $true
                registration = @{
                    openIdIssuer = "https://login.microsoftonline.com/$tenantId/v2.0"
                    clientId = [string]$application.appId
                }
                validation = @{
                    allowedAudiences = @([string]$application.appId)
                }
            }
        }
    }
} | ConvertTo-Json -Depth 10

Assert-ManagedWriteTarget
Invoke-AzRestJson -Method PUT -Url $authConfigUrl -Body $authConfigPayload | Out-Null

$verified = Get-VerifiedManagedAuthState -ClientId $application.appId -ApplicationId $application.id `
    -PrincipalId $servicePrincipal.id -GroupId $result.SecurityGroupId

$result.AppRegistrationClientId = $verified.ClientId
$result.CurrentAuthEnabled = $verified.Enabled
$result
