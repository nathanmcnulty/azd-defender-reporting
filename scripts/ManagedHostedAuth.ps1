#Requires -Version 7.6
# Managed Easy Auth only. Never return provider bodies or continuation URLs to the operator.
function Get-ManagedAuthObject {
    param([string]$Url)

    # Keep the publisher's target and token checks. Partial responses and ambiguous
    # JSON cannot establish effective policy, even when a matching item is visible.
    $headers = @{
        Authorization = 'Bearer {0}' -f (Get-AzAccessToken -Url $Url)
        Accept = 'application/json'
    }
    Assert-PublishTarget
    try {
        $response = Invoke-WebRequest -Method GET -Uri $Url -Headers $headers -UseBasicParsing:$true `
            -SkipHttpErrorCheck:$true -MaximumRedirection 0 -TimeoutSec 120
        if ($response.StatusCode -ne 200) { throw 'Incomplete response.' }
        $options = [System.Text.Json.JsonDocumentOptions]::new()
        $options.AllowDuplicateProperties = $false
        $document = [System.Text.Json.JsonDocument]::Parse([string]$response.Content, $options)
        try {
            if ($document.RootElement.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { throw 'Expected object.' }
            # ConvertFrom-Json also rejects keys differing only in case.
            return ConvertFrom-Json -InputObject $response.Content -DateKind String -ErrorAction Stop
        }
        finally { $document.Dispose() }
    }
    catch { throw 'Managed hosted auth could not read a complete, unambiguous configuration.' }
}

# Never turn an incomplete discovery response into a decision to create an object.
function Get-ManagedAuthCandidates {
    param([string]$Url)
    $page = Get-ManagedAuthObject -Url $Url
    if ($page.value -isnot [array] -or $page.PSObject.Properties['@odata.nextLink'] -or $page.PSObject.Properties['nextLink']) {
        throw 'Incomplete managed hosted auth discovery.'
    }
    foreach ($candidate in $page.value) {
        if ($candidate -isnot [pscustomobject]) { throw 'Invalid managed hosted auth discovery.' }
        Assert-ManagedObjectId $candidate.id
    }
    return ,$page.value
}

function Assert-ManagedObjectId {
    param($Value)
    if ($Value -isnot [string] -or $Value -cnotmatch '\A[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}\z' -or $Value -eq $zeroGuid) {
        throw 'Invalid managed hosted auth object identifier.'
    }
}

function Assert-SingleAuthValue {
    param($Values, [string]$Expected)
    if ($Values -isnot [array] -or $Values.Count -ne 1 -or $Values[0] -isnot [string] -or
        -not $Values[0].Equals($Expected, [StringComparison]::Ordinal)) {
        throw 'Expected exactly one matching value.'
    }
}

function Test-ExactGroupAssignment {
    param([string]$ServicePrincipalObjectId, [string]$SecurityGroupId)

    $path = "$graphApiBaseUrl/v1.0/servicePrincipals/$ServicePrincipalObjectId/appRoleAssignedTo"
    $fields = 'id,principalId,principalType,resourceId,appRoleId'
    $url = $path + '?' + (Join-QueryParameter -Name '$select' -Value $fields)
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $found = $false
    $expectedCount = $null
    try {
        while ($true) {
            if ($seen.Count -ge 100 -or -not $seen.Add($url)) { throw 'Incomplete inventory.' }
            $page = Get-ManagedAuthObject -Url $url
            if ($page.value -isnot [array] -or $page.PSObject.Properties['nextLink'] -or
                $page.PSObject.Properties['@odata.deltaLink']) { throw 'Invalid collection.' }
            $count = $page.PSObject.Properties['@odata.count']
            if ($null -ne $count) {
                if ($count.Value -isnot [long] -or $count.Value -notin 0,1 -or
                    ($null -ne $expectedCount -and $expectedCount -ne $count.Value)) { throw 'Invalid assignment count.' }
                $expectedCount = $count.Value
            }
            foreach ($item in $page.value) {
                if ($found -or $item -isnot [pscustomobject] -or $item.id -isnot [string] -or [string]::IsNullOrWhiteSpace($item.id) -or
                    $item.principalType -isnot [string] -or -not $item.principalType.Equals('Group') -or
                    $item.principalId -isnot [string] -or -not $item.principalId.Equals($SecurityGroupId, [StringComparison]::OrdinalIgnoreCase) -or
                    $item.resourceId -isnot [string] -or -not $item.resourceId.Equals($ServicePrincipalObjectId, [StringComparison]::OrdinalIgnoreCase) -or
                    $item.appRoleId -isnot [string] -or -not $item.appRoleId.Equals($zeroGuid)) {
                    throw 'Unexpected assignment.'
                }
                $found = $true
            }

            $next = $page.PSObject.Properties['@odata.nextLink']
            if ($null -eq $next) {
                if ($null -ne $expectedCount -and [int]$found -ne $expectedCount) { throw 'Incomplete assignment count.' }
                return $found
            }

            # Only the same unfiltered collection, projection and an opaque skip token.
            # Validate the raw URL before URI normalization or any token acquisition.
            $url = $next.Value
            $prefix = $path + '?'
            if ($url -isnot [string] -or -not $url.StartsWith($prefix, [StringComparison]::Ordinal)) { throw 'Unexpected continuation.' }
            $hasToken = $false
            $hasSelect = $false
            foreach ($part in $url.Substring($prefix.Length).Split('&')) {
                if (-not $hasToken -and $part -cmatch '\A(?:\$|%24)skiptoken=(?:[a-zA-Z0-9._+~=-]|%[0-9a-fA-F]{2})+\z') {
                    $hasToken = $true
                }
                elseif (-not $hasSelect -and [uri]::UnescapeDataString($part).Equals('$select=' + $fields)) {
                    $hasSelect = $true
                }
                else { throw 'Unexpected query.' }
            }
            if (-not $hasToken) { throw 'Missing continuation token.' }
        }
    }
    catch { throw 'Managed hosted auth could not verify the complete group assignment inventory.' }
}

function Get-VerifiedManagedAuthState {
    param([string]$ClientId, [string]$ApplicationId, [string]$PrincipalId, [string]$GroupId)

    $check = 'Container App ingress'
    try {
        $fresh = Get-AzCliJson -Arguments $containerAppArguments
        Assert-PublishResourceId -Resource $fresh -ResourceGroupName $ResourceGroupName -ResourceType 'Microsoft.App/containerApps' -Name $ContainerAppName
        if ($fresh.fqdn -isnot [string] -or -not $fresh.fqdn.Equals($containerApp.fqdn)) { throw 'Changed ingress.' }

        $check = 'Container App authConfigs/current'
        $config = Get-ManagedAuthObject -Url $authConfigUrl
        $properties = $config.properties
        $globalValidation = $properties.globalValidation
        $providers = $properties.identityProviders
        $aad = $providers.azureActiveDirectory
        foreach ($section in @($properties, $properties.platform, $globalValidation, $providers, $aad, $aad.registration, $aad.validation)) {
            if ($section -isnot [pscustomobject]) { throw 'Invalid authentication section.' }
        }
        $excluded = $globalValidation.PSObject.Properties['excludedPaths']?.Value
        if ($config.id -isnot [string] -or -not $config.id.Equals("$($containerApp.id)/authConfigs/current", [StringComparison]::OrdinalIgnoreCase) -or
            $properties.platform.enabled -isnot [bool] -or -not $properties.platform.enabled -or
            $globalValidation.requireAuthentication -isnot [bool] -or -not $globalValidation.requireAuthentication -or
            $globalValidation.unauthenticatedClientAction -isnot [string] -or -not $globalValidation.unauthenticatedClientAction.Equals('RedirectToLoginPage') -or
            $globalValidation.redirectToProvider -isnot [string] -or -not $globalValidation.redirectToProvider.Equals('azureactivedirectory', [StringComparison]::OrdinalIgnoreCase) -or
            ($null -ne $excluded -and ($excluded -isnot [array] -or $excluded.Count)) -or
            $aad.enabled -isnot [bool] -or -not $aad.enabled -or
            $aad.registration.clientId -isnot [string] -or -not $aad.registration.clientId.Equals($ClientId, [StringComparison]::OrdinalIgnoreCase) -or
            $aad.registration.openIdIssuer -isnot [string] -or -not $aad.registration.openIdIssuer.Equals("https://login.microsoftonline.com/$TenantId/v2.0")) {
            throw 'Unexpected authentication policy.'
        }
        Assert-SingleAuthValue $aad.validation.allowedAudiences $ClientId
        foreach ($provider in $providers.PSObject.Properties) {
            if ($provider.Name -ne 'azureActiveDirectory' -and $null -ne $provider.Value -and
                ($provider.Value.enabled -isnot [bool] -or $provider.Value.enabled)) { throw 'Unexpected identity provider.' }
        }

        $check = 'single-tenant application and callback'
        $app = Get-ManagedAuthObject -Url "$graphApiBaseUrl/v1.0/applications/${ApplicationId}?`$select=id,appId,signInAudience,web,spa,publicClient"
        if ($app.id -isnot [string] -or -not $app.id.Equals($ApplicationId, [StringComparison]::OrdinalIgnoreCase) -or
            $app.appId -isnot [string] -or -not $app.appId.Equals($ClientId, [StringComparison]::OrdinalIgnoreCase) -or
            $app.signInAudience -isnot [string] -or -not $app.signInAudience.Equals('AzureADMyOrg')) {
            throw 'Unexpected registration.'
        }
        if ($app.web -isnot [pscustomobject]) { throw 'Invalid web registration.' }
        Assert-SingleAuthValue $app.web.redirectUris $redirectUri
        foreach ($kind in 'spa', 'publicClient') {
            $other = $app.PSObject.Properties[$kind]?.Value
            if ($null -ne $other -and ($other -isnot [pscustomobject] -or $other.redirectUris -isnot [array] -or $other.redirectUris.Count)) { throw 'Unexpected callback.' }
        }

        $check = 'enterprise application assignment policy'
        $principal = Get-ManagedAuthObject -Url "$graphApiBaseUrl/v1.0/servicePrincipals/${PrincipalId}?`$select=id,appId,appRoleAssignmentRequired"
        $restricted = -not [string]::IsNullOrEmpty($GroupId)
        if ($principal.id -isnot [string] -or -not $principal.id.Equals($PrincipalId, [StringComparison]::OrdinalIgnoreCase) -or
            $principal.appId -isnot [string] -or -not $principal.appId.Equals($ClientId, [StringComparison]::OrdinalIgnoreCase) -or
            $principal.appRoleAssignmentRequired -isnot [bool] -or $principal.appRoleAssignmentRequired -ne $restricted) {
            throw 'Unexpected assignment policy.'
        }
        if ($restricted) {
            $check = 'complete group assignment inventory'
            if (-not (Test-ExactGroupAssignment $PrincipalId $GroupId)) { throw 'Missing assignment.' }
        }
        return [pscustomobject]@{ Enabled = $properties.platform.enabled; ClientId = $aad.registration.clientId }
    }
    catch { throw "Managed hosted auth readback failed for $check. Review applied state before retrying." }
}
