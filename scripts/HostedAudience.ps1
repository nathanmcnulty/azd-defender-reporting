#Requires -Version 7.6

function Resolve-ManagedAudience {
    param([Parameter(Mandatory)][hashtable]$Selection, [string]$Group)

    $groups = @($Group, $env:HOSTED_AUTH_SECURITY_GROUP, $Selection['HOSTED_AUTH_SECURITY_GROUP']) |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique
    $choices = @($env:HOSTED_AUTH_ALLOW_TENANT_WIDE, $Selection['HOSTED_AUTH_ALLOW_TENANT_WIDE']) |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique
    if (@($groups).Count -gt 1 -or @($choices).Count -gt 1 -or
        ($choices -and $choices -notmatch '\A(?:true|false)\z') -or ($groups -and $choices -eq 'true')) {
        throw 'Ambiguous managed viewer policy. Select only one group or explicit tenant-wide access.'
    }
    if ($groups) { return [string]$groups }
    if ($choices -eq 'true') { return '' }
    throw 'Select a managed viewer group or explicitly set HOSTED_AUTH_ALLOW_TENANT_WIDE=true before publishing.'
}

function Test-ManagedHostedMode {
    param([Parameter(Mandatory)][hashtable]$Selection)

    $selectedSkip = Resolve-BooleanString -Value $Selection['SKIP_HOSTED_AUTH_SETUP'] -Default $false
    $skip = Resolve-BooleanString -Value $env:SKIP_HOSTED_AUTH_SETUP -Default $selectedSkip
    if ($Selection.ContainsKey('SKIP_HOSTED_AUTH_SETUP') -and $skip -ne $selectedSkip) {
        throw 'Conflicting process and azd auth choices for the deployment smoke policy.'
    }
    return -not $skip
}
