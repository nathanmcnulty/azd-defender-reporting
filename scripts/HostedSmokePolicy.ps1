#Requires -Version 7.6

# Validate caller intent before deployment and again at the smoke entrypoint.
# Discovery and the report fingerprint cannot supply either approval.
function Resolve-HostedSmokeScenario {
    param(
        $Mode, [bool]$HasBearer, [string]$ViewerScenario, [string]$ExpectedHostedReportSha256,
        [bool]$SweepHostedProtection, [string]$ExpectedHostedOrigin, [string]$ExpectedContainerAppResourceId,
        [string]$SubscriptionId, [string]$ResourceGroupName
    )

    $split = $Mode.RequiresHostedSurface -and $Mode.EffectivePackageMode -in 'hosted','dual'
    if (($ViewerScenario -or $ExpectedHostedReportSha256) -and (-not $HasBearer -or -not $split)) {
        throw 'Viewer evidence requires an explicit bearer and a hosted split-assets report.'
    }
    $scenario = if (-not $HasBearer) { 'Anonymous' }
        elseif (-not $split) { 'SelfContained' }
        elseif ($ViewerScenario) { $ViewerScenario }
        else { 'AllowedViewer' }
    if ($scenario -ne 'AllowedViewer' -and $ExpectedHostedReportSha256) {
        throw 'Only an allowed viewer can verify a report.'
    }
    if ($SweepHostedProtection -and (-not $split -or $scenario -notin 'Anonymous','DeniedViewer')) {
        throw 'A protection sweep requires anonymous or denied-viewer checks on a hosted split-assets report.'
    }

    if ($HasBearer -or $ExpectedHostedOrigin -or $ExpectedContainerAppResourceId) {
        $label = '[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?'
        $guid = '[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}'
        $armId = "\A/subscriptions/(?<sub>$guid)/resourceGroups/(?<group>[A-Za-z0-9_().-]{1,90})" +
            '/providers/Microsoft\.App/containerApps/(?<app>[a-z0-9][a-z0-9-]{0,62})\z'
        if (-not $Mode.RequiresHostedSurface -or $ExpectedHostedOrigin.TrimEnd('/').Length -gt ('https://'.Length + 253) -or
            $ExpectedHostedOrigin -cnotmatch "\Ahttps://$label(?:\.$label)+\.azurecontainerapps\.io/?\z" -or
            $ExpectedContainerAppResourceId -cnotmatch $armId) {
            throw 'Supply the independently approved HTTPS origin and exact Container App ARM ID.'
        }
        $scope = $Matches
        if ($scope.group.EndsWith('.') -or
            ($SubscriptionId -and $scope.sub -ine $SubscriptionId) -or
            ($ResourceGroupName -and $scope.group -ine $ResourceGroupName) -or
            -not $ExpectedHostedOrigin.StartsWith("https://$($scope.app).", [StringComparison]::Ordinal)) {
            throw 'The approved hosted target does not match the selected scope or app.'
        }
    }
    if ($scenario -eq 'AllowedViewer' -and $ExpectedHostedReportSha256 -notmatch '\A[0-9a-f]{64}\z') {
        throw 'Allowed viewer requires an independently approved hosted report SHA-256.'
    }
    return $scenario
}
