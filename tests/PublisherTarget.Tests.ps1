#Requires -Version 7.6
Describe 'Actual publisher target boundaries' {
BeforeAll {
    $global:PublisherRealGetCommand = Microsoft.PowerShell.Core\Get-Command Get-Command -CommandType Cmdlet
    $sourceRoot = Split-Path $PSScriptRoot -Parent
    $script:root = Join-Path $TestDrive 'publisher-wrapper'
    New-Item $root -ItemType Directory -Force | Out-Null
    foreach($directory in @('scripts','contracts','vendor')) { Copy-Item (Join-Path $sourceRoot $directory) -Destination $root -Recurse }
    $script:subscription = '11111111-1111-4111-8111-111111111111'
    $script:tenant = '22222222-2222-4222-8222-222222222222'
    $script:approvedTarget = @{
        ExpectedHostedOrigin = 'https://ca.fixture.westus.azurecontainerapps.io'
        ExpectedContainerAppResourceId = "/subscriptions/$subscription/resourceGroups/rg/providers/Microsoft.App/containerApps/ca"
    }
    $script:target = @{ SubscriptionId = $subscription; TenantId = $tenant }
    $script:saved = @{}
    foreach ($name in @('ASTRA_AZD_FIXTURE','DEPLOYER_PRINCIPAL_ID','HOSTED_AUTH_ALLOW_TENANT_WIDE','HOSTED_AUTH_SECURITY_GROUP','HOSTED_AUTH_APP_DISPLAY_NAME','SKIP_HOSTED_AUTH_SETUP','AZURE_SUBSCRIPTION_ID','AZURE_TENANT_ID','AZURE_RESOURCE_GROUP','COMPUTE_KIND','WEB_KIND','DASHBOARD_PACKAGE_MODE','computeKindResolved','webKindResolved','dashboardPackageModeResolved','CI','DEFENDER_REPORTING_PATH','DEFENDER_REPORTING_REPO','DEFENDER_REPORTING_REF')) {
        $script:saved[$name] = [Environment]::GetEnvironmentVariable($name)
        [Environment]::SetEnvironmentVariable($name, $null)
    }
    $env:CI = 'true'
    $script:azdFixture = Join-Path $TestDrive 'azd-fixture'
    New-Item $azdFixture -ItemType Directory | Out-Null
    $env:ASTRA_AZD_FIXTURE = $azdFixture
    $nativeScript = Join-Path $azdFixture 'azd-stub.ps1'
    @'
$root = $env:ASTRA_AZD_FIXTURE
$call = $args -join ' '
Add-Content -LiteralPath "$root/calls" -Value $call
if (Test-Path "$root/failure") {
    if ($call.StartsWith((Get-Content "$root/failure" -Raw).Trim())) { exit 29 }
}
if ($call -eq 'provision' -and (Test-Path -LiteralPath "$root/after-provision")) {
    Copy-Item -LiteralPath "$root/after-provision" -Destination "$root/values" -Force
}
if ($call -in @('env get-values', 'env get-values --output json')) {
    if (Test-Path -LiteralPath "$root/stderr") {
        [Console]::Error.WriteLine((Get-Content -LiteralPath "$root/stderr" -Raw).TrimEnd())
    }
    Get-Content -LiteralPath "$root/values"
}
exit 0
'@ | Set-Content -LiteralPath $nativeScript
    if ($IsWindows) {
        $script:nativeAzd = Join-Path $azdFixture 'azd.cmd'
        '@pwsh -NoLogo -NoProfile -File "%~dp0azd-stub.ps1" %*' | Set-Content -LiteralPath $nativeAzd
    }
    else {
        $script:nativeAzd = Join-Path $azdFixture 'azd'
        @'
#!/bin/sh
exec pwsh -NoLogo -NoProfile -File "$(dirname "$0")/azd-stub.ps1" "$@"
'@ | Set-Content -LiteralPath $nativeAzd
        chmod +x $nativeAzd
        if ($LASTEXITCODE -ne 0) { throw 'Unable to make the inert CLI executable.' }
    }
    Copy-Item (Join-Path $sourceRoot 'scripts/Validate-Repository.ps1') (Join-Path $root 'scripts/Validate-Repository.maintained.ps1')
    $workflow = Get-Content (Join-Path $sourceRoot '.github/workflows/live-smoke.yml') -Raw
    $configureMatch = [regex]::Match($workflow, '(?ms)^      - name: Configure azd environment\r?\n.*?^        run: \|\r?\n(?<body>.*?)^      - name: Deploy and smoke test')
    if (-not $configureMatch.Success) { throw 'Could not locate the scheduled smoke configure step.' }
    $configureBody = $configureMatch.Groups['body'].Value.Replace('${{ secrets.AZURE_CLIENT_ID }}', 'fixture-client').Replace('${{ secrets.AZURE_TENANT_ID }}', 'fixture-tenant')
    $script:smokeConfigure = [scriptblock]::Create(($configureBody -replace '\$env:AZURE_[A-Z_]+', "'fixture-value'"))
    $deployMatch = [regex]::Match($workflow, '(?m)^      - name: Deploy and smoke test\r?\n        shell: pwsh\r?\n        run: (?<command>[^\r\n]+)')
    if (-not $deployMatch.Success) { throw 'Could not locate the live smoke deployment step.' }
    $script:smokeDeployCommand = $deployMatch.Groups['command'].Value
    $command=$smokeDeployCommand.Replace('.\scripts\Deploy.ps1', ('& "' + (Join-Path $root 'scripts/Deploy.ps1') + '"')).
        Replace('$env:AZURE_SUBSCRIPTION_ID', "'$subscription'").Replace('$env:AZURE_TENANT_ID', "'$tenant'").
        Replace('$env:AZURE_RESOURCE_GROUP', "'rg'")
    $script:workflowDeploy=[scriptblock]::Create($command)
    $check=[regex]::Match($workflow, '(?ms)^      - name: Validate managed viewer selection\r?\n.*?^        run: \|\r?\n(?<body>.*?)^      - uses: azure/login@')
    if (-not $check.Success) { throw 'Expected viewer selection before login.' }
    $script:workflowAudience=[scriptblock]::Create($check.Groups['body'].Value)
    $script:workflowText=$workflow
    function global:az {
        $a = @($args); $global:LASTEXITCODE = 0
        if ($global:pub.NativeAzFailure -and ($a -join ' ').StartsWith($global:pub.NativeAzFailure)) {
            & $global:pub.NativeAzd @a
            $global:LASTEXITCODE = $LASTEXITCODE
            return
        }
        $global:pub.Cli.Add(($a -join ' '))
        if ($a[0] -eq 'account' -and $a[1] -eq 'show') {
            if ($a -notcontains '--subscription') { return @{ id='99999999-9999-4999-8999-999999999999'; tenantId='88888888-8888-4888-8888-888888888888'; environmentName='AzureCloud'; state='Enabled' } | ConvertTo-Json }
            return @{ id=$global:pub.Subscription; tenantId=$global:pub.Tenant; environmentName='AzureCloud'; state='Enabled' } | ConvertTo-Json
        }
        if ($a[0] -eq 'account' -and $a[1] -eq 'get-access-token') {
            if ($a -notcontains '--subscription' -and $a -notcontains '--tenant') { throw 'Unscoped token tripwire.' }
            $global:pub.TokenRequests.Add(($a -join ' '))
            $tokenSub = if ($global:pub.TokenMismatch) { '99999999-9999-4999-8999-999999999999' } else { $global:pub.Subscription }
            $tokenTenant = if($global:pub.TokenTenantMismatch -or ($global:pub.GraphMismatch -and $a -contains '--tenant')){'99999999-9999-4999-8999-999999999999'}else{$global:pub.Tenant}
            return @{ accessToken='fixture-not-a-credential'; subscription=$tokenSub; tenant=$tokenTenant; expiresOn=[datetime]::UtcNow.AddHours(1).ToString('o') } | ConvertTo-Json
        }
        if ($a[0] -eq 'resource' -and $a[1] -eq 'list') {
            if ($a -notcontains '--subscription') { throw 'Unscoped discovery tripwire.' }
            $type=$a[[array]::IndexOf($a,'--resource-type')+1]
            $name=switch($type){'Microsoft.Web/sites'{'fn'} 'Microsoft.Automation/automationAccounts'{'aa'} 'Microsoft.App/containerApps'{'ca'} 'Microsoft.Storage/storageAccounts'{'reportstore'} default {throw 'Unexpected resource type'}}
            return ConvertTo-Json -InputObject @($name)
        }
        if ($a[0] -eq 'resource' -and $a[1] -eq 'show') {
            if ($a -notcontains '--subscription') { throw 'Ambient resource tripwire.' }
            $name=$a[[array]::IndexOf($a,'--name')+1]; $type=$a[[array]::IndexOf($a,'--resource-type')+1]
            $id="/subscriptions/$($global:pub.Subscription)/resourceGroups/rg/providers/$type/$name"
            if($global:pub.ResourceMismatch -and (-not $global:pub.ResourceMismatchType -or $type -eq $global:pub.ResourceMismatchType)){$id=$id.Replace('/rg/','/other/')}
            return @{id=$id;location='westus';deploymentContainerUrl='https://reportstore.blob.core.windows.net/packages'; fqdn=$global:pub.Fqdn;provisioningState='Succeeded';properties=@{primaryEndpoints=@{blob=$global:pub.BlobEndpoint}}} | ConvertTo-Json -Depth 5
        }
        if (($a[0] -eq 'storage' -and $a[1] -eq 'blob') -or ($a[0] -eq 'deployment' -and $a[2] -eq 'create')) {
            if ($a -notcontains '--subscription') { throw 'Unscoped mutation tripwire.' }
            $global:pub.Writes.Add(($a -join ' '))
            if ($a -contains 'generate-sas') {
                $global:LASTEXITCODE = $global:pub.SasExitCode
                return $global:pub.PackageSas
            }
            if ($a[0] -eq 'deployment' -and $global:pub.ObserveOneDeploy) {
                $template = $a[[array]::IndexOf($a, '--template-file') + 1]
                $parameters = $a[[array]::IndexOf($a, '--parameters') + 1].Substring(1)
                $global:pub.OneDeployDirectory = Split-Path $parameters -Parent
                $global:pub.OneDeployTemplate = Get-Content -LiteralPath $template -Raw
                if (-not $IsWindows) {
                    $global:pub.OneDeployDirectoryMode = [IO.File]::GetUnixFileMode($global:pub.OneDeployDirectory)
                }
                $packageUri = (Get-Content -LiteralPath $parameters -Raw | ConvertFrom-Json).parameters.packageUri.value
                $global:pub.OneDeployInput = $packageUri
                $global:pub.OneDeployAttempts++
                $global:LASTEXITCODE = if ($global:pub.OneDeployAttempts -le $global:pub.OneDeployFailures) { $global:pub.OneDeployExitCode } else { 0 }
                return @($global:pub.OneDeployDiagnostic, "Fixture provider diagnostic: $packageUri", "Fixture encoded diagnostic: sig%3Dfixture%2Bprivate%2Fsignature", 'Fixture decoded signature: fixture+private/signature')
            }
            return
        }
        throw "Unexpected CLI tripwire: $($a -join ' ')"
    }
    function global:Invoke-RestMethod {
        param($Uri,$Method,$Headers,$MaximumRedirection,$TimeoutSec,$Body)
        $global:pub.Requests.Add([pscustomobject]@{Uri=[string]$Uri;Method=[string]$Method;Body=$Body})
        if ($Uri -match '/subscriptions/[^/?]+\?api-version=2022-12-01$' -and $Method -eq 'Get') {
            $global:pub.Reads++
            if($global:pub.ReadFailure){throw 'Fixture fresh read failure'}
            if($global:pub.Malformed){return 'not an object'}
            $state=if($global:pub.Writes.Count -ge $global:pub.DisableAfter){'Disabled'}else{$global:pub.State}
            return @{id="/subscriptions/$($global:pub.ArmSubscription)";subscriptionId=$global:pub.ArmSubscription;tenantId=$global:pub.ArmTenant;state=$state}
        }
        if ($global:pub.ReplaceRunbookFile -and $Method -eq 'PUT' -and $Uri -match '/runtimeEnvironments/PowerShell-76-AzAccounts\?') {
            $runbook = @(Get-ChildItem -LiteralPath $global:pub.BundleRoot -Recurse -Filter Invoke-DashboardPipeline.ps1 |
                Where-Object { $_.Directory.Name -eq 'azure' })
            if ($runbook.Count -ne 1) { throw 'Expected one generated runbook fixture.' }
            Set-Content -LiteralPath $runbook[0].FullName -Value '# replaced after verification'
        }
        if($Method -ne 'Get'){$global:pub.Writes.Add("HTTP $Method $Uri");return @{}}
        if($Uri -match '/runtimeEnvironments/PowerShell-76-AzAccounts/packages/Az.Accounts\?'){
            $global:pub.PackageReads++
            $state=if($global:pub.PackageMode -eq 'CreatedThenSucceeded' -and $global:pub.PackageReads -eq 1){'Created'}elseif($global:pub.PackageMode -eq 'Failed'){'Failed'}else{'Succeeded'}
            return @{properties=@{provisioningState=$state;version=$(if($global:pub.PackageMode -eq 'WrongVersion'){'5.3.4'}else{'5.5.0'})}}
        }
        if($Uri -match '/runtimeEnvironments/PowerShell-76-AzAccounts/packages\?'){
            $id=([string]$Uri -split '\?')[0] -replace '^https://management.azure.com',''
            $value=@(@{id=$id+'/Az.Accounts';name='Az.Accounts';properties=@{version='5.5.0';provisioningState='Succeeded';default=$false;sizeInBytes=9999717}})
            if($global:pub.PackageMode -eq 'ExtraPackage'){$value+=@{name='unexpected'}}
            return @{value=$value}
        }
        if($Uri -match '/runtimeEnvironments/PowerShell-76-AzAccounts\?'){
            $id=([string]$Uri -split '\?')[0] -replace '^https://management.azure.com',''
            return @{id=$id;properties=@{runtime=@{language='PowerShell';version='7.6'};defaultPackages=@{}}}
        }
        if($Uri -match 'jobSchedules'){return [pscustomobject]@{value=@()}}
        return @{properties=@{provisioningState='Succeeded'}}
    }
    function global:Invoke-WebRequest {
        param($Uri,$Method,$Headers,$MaximumRedirection,$TimeoutSec,$Body,$ContentType,$InFile,$UseBasicParsing,$SkipHttpErrorCheck)
        $global:pub.Requests.Add([pscustomobject]@{Uri=[string]$Uri;Method=[string]$Method;Body=$Body})
        if ($Method -eq 'GET' -and $Uri -match '/(schedules|jobSchedules|webhooks)\?') {
            $collection=$Matches[1]
            if ($global:pub.ScheduleState -eq 'PinnedApiVersions') {
                $apiVersion = if ($collection -eq 'webhooks') { '2024-10-23' } else { '2023-11-01' }
                if (-not $Uri.EndsWith("?api-version=$apiVersion", [StringComparison]::Ordinal)) {
                    return @{StatusCode=404;Content='{"error":{"code":"NotFound"}}'}
                }
            }
            if($global:pub.ScheduleReadFailure){throw 'Fixture schedule read failure'}
            $value=switch($global:pub.ScheduleState){
                'Malformed' {@{unexpected='missing value'}}
                'NullValue' {@{value=$null}}
                'ScalarValue' {@{value='not an array'}}
                'Paged' {@{value=@();nextLink='https://management.azure.com/more'}}
                'ArrayNextLink' {@{value=@();nextLink=@()}}
                'NumericNextLink' {@{value=@();nextLink=0}}
                'WhitespaceNextLink' {@{value=@();nextLink=' '}}
                'NullNextLink' {@{value=@();nextLink=$null}}
                'EmptyNextLink' {@{value=@();nextLink=''}}
                'ExistingSchedule' {if($collection -eq 'schedules'){@{value=@(@{name='existing'})}}else{@{value=@()}}}
                'ExistingLink' {if($collection -eq 'jobSchedules'){@{value=@(@{name='existing-link'})}}else{@{value=@()}}}
                'ExistingWebhook' {if($collection -eq 'webhooks'){@{value=@(@{name='existing-webhook'})}}else{@{value=@()}}}
                'LateSchedule' {
                    if ($collection -eq 'schedules' -and @($global:pub.Requests | Where-Object { $_.Uri -match '/schedules\?' }).Count -gt 1) {
                        @{value=@(@{name='late-schedule'})}
                    } else { @{value=@()} }
                }
                default {@{value=@()}}
            }
            $content=switch($global:pub.ScheduleState){
                'ArrayRoot' {'[{"value":[]}]'}
                'NullRoot' {'null'}
                'InvalidJson' {'not-json'}
                'NulNextLink' {'{"value":[],"nextLink":"\u0000"}'}
                'SoftHyphenNextLink' {'{"value":[],"nextLink":"\u00ad"}'}
                'DuplicateValue' {'{"value":[{"name":"existing"}],"value":[]}'}
                'EscapedDuplicateValue' {'{"valu\u0065":[{"name":"existing"}],"value":[]}'}
                'DuplicateNextLink' {'{"value":[],"nextLink":"https://management.azure.com/more","nextLink":null}'}
                'CaseDuplicateNextLink' {'{"value":[],"NextLink":"https://management.azure.com/more","nextLink":null}'}
                'LateDuplicateValue' {
                    if ($collection -eq 'schedules' -and @($global:pub.Requests | Where-Object { $_.Uri -match '/schedules\?' }).Count -gt 1) {
                        '{"value":[{"name":"existing"}],"value":[]}'
                    } else { '{"value":[]}' }
                }
                default {ConvertTo-Json -InputObject $value -Depth 10}
            }
            $statusCode=switch($global:pub.ScheduleState){'PartialResponse'{206};'HttpFailure'{500};default{200}}
            return @{StatusCode=$statusCode;Content=$content}
        }
        if ($Method -eq 'Head') {
            $global:pub.BlobReads++
            if ($global:pub.BlobReads -eq 7) {
                switch ($global:pub['ChangeBeforeRoot']) {
                    'origin' { $global:pub.Fqdn='ca.changed.westus.azurecontainerapps.io' }
                    'ID' {
                        $global:pub.ResourceMismatch=$true
                        $global:pub.ResourceMismatchType='Microsoft.App/containerApps'
                    }
                }
            }
            if (-not $global:pub.AllowBlobRead -or $Uri -notlike 'https://reportstore.blob.core.windows.net/dashboards/*' -or
                $Headers.Authorization -ne 'Bearer fixture-not-a-credential' -or $MaximumRedirection -ne 0) {
                throw 'Unexpected smoke data dispatch.'
            }
            return @{StatusCode=200; Headers=@{'Content-Length'=@('1')}}
        }
        if($Method -ne 'Get'){$global:pub.Writes.Add("HTTP $Method $Uri")}
        $auth = $global:pub.Auth
        if ($Uri -match '/authConfigs/' -or $Uri.StartsWith('https://graph.microsoft.com/')) {
            if ($MaximumRedirection -ne 0 -or $Headers.Authorization -ne 'Bearer fixture-not-a-credential') { throw 'Unsafe auth dispatch.' }
            $graph = 'https://graph.microsoft.com/v1.0'
            if ($Uri.StartsWith($graph) -and $auth.MoveDuringGraph -eq $global:pub.Writes.Count) {
                $global:pub.Fqdn = 'ca.changed.westus.azurecontainerapps.io'
            }
            $value = if ($Uri -eq $auth.Url) {
                if ($Method -eq 'PUT') {
                    $auth.Applied = $true
                    if ($auth.MoveHost) { $global:pub.Fqdn = 'ca.changed.westus.azurecontainerapps.io' }
                    @{ accepted = $true }
                }
                elseif (-not $auth.Applied -and $auth.Drift -and $global:pub.Writes.Count -ge $auth.ChangeAfter -and $auth.ReadInitial) {
                    $auth.Drift
                }
                elseif (-not $auth.Applied -and $auth.PreConfig) { $auth.ReadInitial=$true; $auth.PreConfig }
                elseif (-not $auth.Applied) { @{id=$auth.ConfigId;properties=@{platform=@{enabled=$false};identityProviders=$null}} }
                elseif ($auth.FailRead) { return @{StatusCode=403;Content='private-fixture-response'} }
                else { $auth.Config }
            }
            elseif ($Uri -like "$graph/groups/*") { $auth.Group }
            elseif ($Uri.StartsWith("$graph/groups?")) { @{value=@($auth.Group)} }
            elseif ($Uri.StartsWith("$graph/applications?")) { $auth.Apps }
            elseif ($Uri -eq "$graph/applications") { @{id=$auth.AppId;appId=$auth.ClientId} }
            elseif ($Uri.StartsWith("$graph/applications/$($auth.AppId)?")) {
                if ($auth.Applied) { $auth.App } else { $auth.Updated }
            }
            elseif ($Uri -match '/servicePrincipals\?' -and $Uri -match '00000003') { @{value=@(@{id='graph-sp'})} }
            elseif ($Uri -match '/servicePrincipals\?' -and $auth.ExistingSp) { @{value=@($auth.ExistingSp)} }
            elseif ($Uri -match '/servicePrincipals\?|/oauth2PermissionGrants\?') { @{value=@()} }
            elseif ($Uri -eq "$graph/servicePrincipals") { @{id=$auth.SpId;appId=$auth.ClientId} }
            elseif ($Uri.StartsWith("$graph/servicePrincipals/$($auth.SpId)?")) {
                if ($auth.Applied) { $auth.Sp } else { $auth.PreSp }
            }
            elseif ($Uri.StartsWith($auth.Collection + '?')) {
                $auth.PagesRead++
                $pages = if ($auth.Applied) { $auth.After } else { $auth.Before }
                $index = [int]($Uri -eq $auth.Next)
                $page = @($pages)[$index]
                if ($page -is [string]) { return @{StatusCode=200;Content=$page} }
                if ($auth.Applied -and $auth.Partial) { return @{StatusCode=206;Content=($page | ConvertTo-Json -Depth 8)} }
                $page
            }
            elseif ($Method -ne 'GET') { @{} }
            else { throw 'Unexpected Graph read.' }
            return @{StatusCode=200;Content=($value | ConvertTo-Json -Depth 10)}
        }
        return @{StatusCode=200;Content='{}'}
    }
}
BeforeEach {
    Mock Get-Command -MockWith { if ($Name -eq 'azd') { if ($global:pub.UseNativeAzd) { return @{Source=$global:pub.NativeAzd} }; return $null }; & $global:PublisherRealGetCommand -Name $Name -ErrorAction SilentlyContinue }
    $global:pub = @{Subscription=$subscription;Tenant=$tenant;State='Enabled';Reads=0;DisableAfter=[int]::MaxValue;ReadFailure=$false;Malformed=$false;TokenMismatch=$false;TokenTenantMismatch=$false;GraphMismatch=$false;ArmSubscription=$subscription;ArmTenant=$tenant;ResourceMismatch=$false;ResourceMismatchType='';Cli=[Collections.Generic.List[string]]::new();Writes=[Collections.Generic.List[string]]::new();TokenRequests=[Collections.Generic.List[string]]::new()}
    $global:pub.ScheduleState = 'Empty'
    $global:pub.ScheduleReadFailure = $false
    $global:pub.Requests = [Collections.Generic.List[object]]::new()
    $global:pub.UseNativeAzd = $false
    $global:pub.NativeAzFailure = $null
    $global:pub.NativeAzd = $nativeAzd
    $global:pub.PackageSas = 'sp=r&sig=fixture-sas'
    $global:pub.SasExitCode = 0
    $global:pub.OneDeployAttempts = 0
    $global:pub.OneDeployFailures = 0
    $global:pub.OneDeployDiagnostic = ''
    $global:pub.ObserveOneDeploy = $false
    $global:pub.OneDeployExitCode = 0
    $global:pub.AllowBlobRead = $false
    $global:pub.BlobReads = 0
    $global:pub.Fqdn = 'ca.fixture.westus.azurecontainerapps.io'
    $global:pub.BlobEndpoint = 'https://reportstore.blob.core.windows.net/'
    $armId = "/subscriptions/$subscription/resourceGroups/rg/providers/Microsoft.App/containerApps/ca/authConfigs/current"
    $client = '33333333-3333-4333-8333-333333333333'
    $appId = '44444444-4444-4444-8444-444444444444'
    $spId = '55555555-5555-4555-8555-555555555555'
    $group = '66666666-6666-4666-8666-666666666666'
    $collection = "https://graph.microsoft.com/v1.0/servicePrincipals/$spId/appRoleAssignedTo"
    $assignment = @{
        id='fixture'; principalType='Group'; principalId=$group; resourceId=$spId
        appRoleId='00000000-0000-0000-0000-000000000000'
    }
    $global:pub.Auth = @{
        Url="https://management.azure.com$($armId)?api-version=2024-03-01"
        Drift=$null; ChangeAfter=0; ReadInitial=$false
        PreConfig=$null; ConfigId=$armId; ExistingSp=$null; MoveDuringGraph=-1
        MoveHost=$false; FailRead=$false; Partial=$false; Applied=$false; AppId=$appId; ClientId=$client; SpId=$spId
        Config=@{id=$armId;properties=@{
            platform=@{enabled=$true}
            globalValidation=@{unauthenticatedClientAction='RedirectToLoginPage';redirectToProvider='AzureActiveDirectory'}
            identityProviders=@{azureActiveDirectory=@{
                enabled=$true
                registration=@{clientId=$client;openIdIssuer="https://login.microsoftonline.com/$tenant/v2.0"}
                validation=@{allowedAudiences=@($client)}
            }}
        }}
        Apps=@{value=@()}; Updated=@{id=$appId;appId=$client}
        App=@{id=$appId;appId=$client;signInAudience='AzureADMyOrg';web=@{redirectUris=@("https://$($global:pub.Fqdn)/.auth/login/aad/callback")}}
        PreSp=@{id=$spId;appId=$client;appRoleAssignmentRequired=$false}
        Sp=@{id=$spId;appId=$client;appRoleAssignmentRequired=$false}
        Group=@{id=$group;displayName='Fixture Viewers';securityEnabled=$true}
        Collection=$collection; Next=($collection + '?%24skiptoken=opaque%2Bpage%3D'); PagesRead=0
        Before=@(@{value=@()}); After=@(@{value=@($assignment)})
    }

    Remove-Item "$azdFixture/calls", "$azdFixture/failure", "$azdFixture/stderr", "$azdFixture/after-provision" -ErrorAction SilentlyContinue
    Set-Content "$azdFixture/values" -Value '{}'
    $env:DEPLOYER_PRINCIPAL_ID = $null
    $env:HOSTED_AUTH_SECURITY_GROUP = $null
    $env:HOSTED_AUTH_ALLOW_TENANT_WIDE = $null
    $env:SKIP_HOSTED_AUTH_SETUP = $null
    $env:AZURE_RESOURCE_GROUP = $null
    $env:COMPUTE_KIND='functionapp';$env:WEB_KIND='none';$env:DASHBOARD_PACKAGE_MODE='auto'
    $global:pub.ReplaceRunbookFile = $false
    $global:pub.BundleRoot = Join-Path $root '.local/bundled'
    $global:pub.PackageMode='';$global:pub.PackageReads=0
    foreach($name in @('computeKindResolved','webKindResolved','dashboardPackageModeResolved')){[Environment]::SetEnvironmentVariable($name,$null)}
}
AfterAll {
    foreach($name in $script:saved.Keys){[Environment]::SetEnvironmentVariable($name,$script:saved[$name])}
    Remove-Item Function:/az,Function:/Invoke-RestMethod,Function:/Invoke-WebRequest
    Remove-Variable pub,PublisherRealGetCommand -Scope Global
}
    It 'rejects invalid target before writes for <Entry> (<Failure>)' -ForEach @(
        foreach($entry in @('Publish-FunctionAppPackage','Publish-AutomationRunbook','Publish-TemplateAssets','Publish-HostedSurface','Set-HostedSurfaceAuth','Publish-Deployment','Deploy')) {
            foreach($failure in @('Missing','MalformedId','WrongSubscription','WrongTenant','Disabled','MissingState','FailedRead','MalformedRead','TokenMismatch','TokenTenantMismatch','ArmSubscriptionMismatch','ArmTenantMismatch')) { @{Entry=$entry;Failure=$failure} }
        }
    ) {
        $parameters=@{}+$target
        switch($Failure){
            Missing {$parameters=@{SubscriptionId='';TenantId=''}}
            MalformedId {$parameters.SubscriptionId='not-a-guid'}
            WrongSubscription {$global:pub.Subscription='99999999-9999-4999-8999-999999999999'}
            WrongTenant {$global:pub.Tenant='99999999-9999-4999-8999-999999999999'}
            Disabled {$global:pub.State='Disabled'}
            MissingState {$global:pub.State=$null}
            FailedRead {$global:pub.ReadFailure=$true}
            MalformedRead {$global:pub.Malformed=$true}
            TokenMismatch {$global:pub.TokenMismatch=$true}
            TokenTenantMismatch {$global:pub.TokenTenantMismatch=$true}
            ArmSubscriptionMismatch {$global:pub.ArmSubscription='99999999-9999-4999-8999-999999999999'}
            ArmTenantMismatch {$global:pub.ArmTenant='99999999-9999-4999-8999-999999999999'}
        }
        switch($Entry){
            Publish-FunctionAppPackage {$parameters.ResourceGroupName='rg';$parameters.FunctionAppName='fn'}
            Publish-AutomationRunbook {$parameters.ResourceGroupName='rg';$parameters.AutomationAccountName='aa';$parameters.StorageAccountName='reportstore'}
            Publish-TemplateAssets {$parameters.StorageAccountName='reportstore';$parameters.ResourceGroupName='rg'}
            Publish-HostedSurface {$parameters.ResourceGroupName='rg';$parameters.ContainerAppName='ca';$parameters.StorageAccountName='reportstore';$env:WEB_KIND='containerapp'}
            Set-HostedSurfaceAuth {$parameters.ResourceGroupName='rg';$parameters.ContainerAppName='ca'}
            Publish-Deployment {$parameters.ResourceGroupName='rg';$parameters.FunctionAppName='fn';$parameters.StorageAccountName='reportstore'}
            Deploy {$parameters.SkipValidation=$true}
        }
        { & (Join-Path $root "scripts/$Entry.ps1") @parameters | Out-Null } | Should -Throw $(if($Failure -in @('Missing','MalformedId')){'*explicit*'}else{'*Enabled*'})
        $global:pub.Writes.Count | Should -Be 0
        @($global:pub.Cli | Where-Object {$_ -match '^(login|account set)' }).Count | Should -Be 0
    }
    It 'publishes Function with explicit target regardless of unrelated global default' {
        & "$root/scripts/Publish-FunctionAppPackage.ps1" @target -ResourceGroupName rg -FunctionAppName fn -SkipTemplatePublish | Out-Null
        $global:pub.Writes.Count | Should -Be 3
        foreach($write in $global:pub.Writes){$write | Should -Match "--subscription $subscription"}
        @($global:pub.Cli | Where-Object {$_ -match '^account set'}).Count | Should -Be 0
        (az account show | ConvertFrom-Json).id | Should -Be '99999999-9999-4999-8999-999999999999'
    }
    It 'protects the OneDeploy SAS and removes staging after exit <ExitCode>' -ForEach @( @{ ExitCode = 0 }, @{ ExitCode = 17 } ) {
        $global:pub.ObserveOneDeploy = $true
        $global:pub.OneDeployExitCode = $ExitCode
        $global:pub.OneDeployFailures = if ($ExitCode -eq 0) { 0 } else { 1 }
        $global:pub.PackageSas = 'sp=r&sig=fixture%2Bprivate%2Fsignature'
        $output = [Collections.Generic.List[object]]::new()
        $publish = {
            & "$root/scripts/Publish-FunctionAppPackage.ps1" @target -ResourceGroupName rg -FunctionAppName fn -SkipTemplatePublish |
                ForEach-Object { $output.Add($_) }
        }
        if ($ExitCode -eq 0) { & $publish } else { $publish | Should -Throw '*OneDeploy failed*' }

        $global:pub.OneDeployInput | Should -BeExactly 'https://reportstore.blob.core.windows.net/packages/released-package.zip?sp=r&sig=fixture%2Bprivate%2Fsignature'
        $global:pub.OneDeployTemplate | Should -Match '(?m)^@secure\(\)\s+param packageUri string\r?$'
        if (-not $IsWindows) {
            $global:pub.OneDeployDirectoryMode | Should -Be ([IO.UnixFileMode]448)
        }
        $diagnostics = $output | Out-String
        $diagnostics | Should -Match 'Fixture provider diagnostic:'
        $diagnostics | Should -Match 'Fixture encoded diagnostic: sig=\[redacted\]'
        $diagnostics | Should -Not -Match 'fixture%2Bprivate%2Fsignature|fixture\+private/signature'
        $global:pub.OneDeployDirectory | Should -Not -Exist
    }
    It 'keeps failed SAS generation output out of diagnostics and skips OneDeploy' {
        $global:pub.PackageSas = 'provider failure containing sp=r&sig=fixture-do-not-echo'
        $global:pub.SasExitCode = 19
        $failure = $null
        try {
            & "$root/scripts/Publish-FunctionAppPackage.ps1" @target -ResourceGroupName rg -FunctionAppName fn -SkipTemplatePublish | Out-Null
        }
        catch { $failure = $_.Exception.Message }
        $failure | Should -Match 'Generating a read-only SAS.*19'
        $failure | Should -Not -Match 'fixture-do-not-echo'
        $global:pub.Writes | Should -HaveCount 2
        ($global:pub.Writes -join ' ') | Should -Not -Match 'deployment group create'
    }
    It 'preserves classified deployment retries through <Outcome>' -ForEach @(
        @{ Outcome = 'success'; Diagnostic = 'BadGatewayConnection'; Failures = 1; Attempts = 2 }
        @{ Outcome = 'exhaustion'; Diagnostic = 'InaccessibleStorageException'; Failures = 5; Attempts = 5 }
    ) {
        Mock Start-Sleep { }
        $global:pub.ObserveOneDeploy = $true
        $global:pub.OneDeployExitCode = 17
        $global:pub.OneDeployFailures = $Failures
        $global:pub.OneDeployDiagnostic = $Diagnostic
        $publish = {
            & "$root/scripts/Publish-FunctionAppPackage.ps1" @target -ResourceGroupName rg -FunctionAppName fn -SkipTemplatePublish | Out-Null
        }
        if ($Outcome -eq 'success') { & $publish }
        else { $publish | Should -Throw '*attempt 5/5*' }
        $global:pub.OneDeployAttempts | Should -Be $Attempts
        Should -Invoke Start-Sleep -Times ($Attempts - 1) -Exactly
        $global:pub.OneDeployDirectory | Should -Not -Exist
    }
    It 'rejects a wrong resource binding before the first write' {
        $global:pub.ResourceMismatch=$true
        {& "$root/scripts/Publish-FunctionAppPackage.ps1" @target -ResourceGroupName rg -FunctionAppName fn -SkipTemplatePublish | Out-Null} | Should -Throw '*resource binding*'
        $global:pub.Writes.Count | Should -Be 0
    }
    It 'rejects selected resource mismatch before orchestration or hosted template writes' -ForEach @(@{Entry='Publish-Deployment';Kind='functionapp'},@{Entry='Publish-Deployment';Kind='automation'},@{Entry='Publish-HostedSurface';Kind='functionapp'}) {
        $global:pub.ResourceMismatch=$true
        $env:COMPUTE_KIND=$Kind
        $global:pub.ResourceMismatchType=if($Entry -eq 'Publish-HostedSurface'){'Microsoft.App/containerApps'}elseif($Kind -eq 'automation'){'Microsoft.Automation/automationAccounts'}else{'Microsoft.Web/sites'}
        $env:WEB_KIND='containerapp'
        $parameters=@{}+$target
        $parameters.ResourceGroupName='rg';$parameters.ContainerAppName='ca';$parameters.StorageAccountName='reportstore'
        if($Entry -eq 'Publish-Deployment'){$parameters.FunctionAppName='fn';$parameters.AutomationAccountName='aa'}
        {& "$root/scripts/$Entry.ps1" @parameters | Out-Null} | Should -Throw '*resource binding*'
        $global:pub.Writes.Count | Should -Be 0
    }
    It 'stops Function after one write if fresh state becomes Disabled' {
        $global:pub.DisableAfter=1
        {& "$root/scripts/Publish-FunctionAppPackage.ps1" @target -ResourceGroupName rg -FunctionAppName fn -SkipTemplatePublish | Out-Null} | Should -Throw '*Enabled*'
        $global:pub.Writes.Count | Should -Be 1
    }
    It 'publishes Automation through bound shared tokens' {
        & "$root/scripts/Publish-AutomationRunbook.ps1" @target -ResourceGroupName rg -AutomationAccountName aa -StorageAccountName reportstore -SkipTemplatePublish | Out-Null
        $global:pub.Writes.Count | Should -BeGreaterThan 8
        foreach($write in $global:pub.Writes){$write | Should -Match "/subscriptions/$subscription/"}
        $schedule=@($global:pub.Requests | Where-Object {$_.Method -eq 'PUT' -and $_.Uri -match '/schedules/DashboardPipeline-Daily\?'})
        $schedule.Count | Should -Be 1
        $payload=$schedule[0].Body | ConvertFrom-Json
        $payload.properties.isEnabled | Should -BeTrue
        $payload.properties.frequency | Should -Be 'Day'
        $payload.properties.interval | Should -Be 1
        @($global:pub.Requests | Where-Object {$_.Method -eq 'PUT' -and $_.Uri -match '/jobSchedules/'}).Count | Should -Be 1
    }
    It 'uses the locked version/hash in the actual publisher request and records the runtime contract' {
        $env:COMPUTE_KIND='automation'
        $result=& "$root/scripts/Publish-AutomationRunbook.ps1" @target -ResourceGroupName rg -AutomationAccountName aa -StorageAccountName reportstore -ManualOnly -SkipTemplatePublish
        $import=@($global:pub.Requests | Where-Object {$_.Method -eq 'PUT' -and $_.Uri -match '/packages/Az.Accounts\?'})
        $import.Count | Should -Be 1
        $link=($import[0].Body | ConvertFrom-Json).properties.contentLink
        $link.uri | Should -BeExactly 'https://www.powershellgallery.com/api/v2/package/Az.Accounts/5.5.0'
        $link.contentHash.value | Should -BeExactly '748a0abc2391b80385f25d41d740dc48d098cd2d6365bd70624fa165a4466044'
        $result.RuntimeContractSha256 | Should -Match '^[a-f0-9]{64}$'
        $result.AzAccountsVersion | Should -BeExactly '5.5.0'
    }
    It 'waits past Created and verifies import before publishing the runbook' {
        Mock Start-Sleep {}
        $global:pub.PackageMode='CreatedThenSucceeded'
        $env:COMPUTE_KIND='automation'
        & "$root/scripts/Publish-AutomationRunbook.ps1" @target -ResourceGroupName rg -AutomationAccountName aa -StorageAccountName reportstore -ManualOnly -SkipTemplatePublish | Out-Null
        $global:pub.PackageReads | Should -Be 2
    }
    It 'publishes exactly the BOM-bearing runbook bytes bound by the manifest' {
        $env:COMPUTE_KIND='automation'
        $result=& "$root/scripts/Publish-AutomationRunbook.ps1" @target -ResourceGroupName rg -AutomationAccountName aa -StorageAccountName reportstore -ManualOnly -SkipTemplatePublish
        $requests=@($global:pub.Requests | Where-Object {$_.Method -eq 'PUT' -and $_.Uri -match '/runbooks/Invoke-DashboardPipeline/draft/content\?'})
        $requests.Count | Should -Be 1
        $body=$requests[0].Body
        ($body -is [byte[]]) | Should -BeTrue
        ($body[0..2] -join ',') | Should -BeExactly '239,187,191'
        $bodyHash=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($body)).ToLowerInvariant()
        $bodyHash | Should -BeExactly $result.RunbookSha256
        $manifest=Get-Content -LiteralPath $result.RunbookManifestPath -Raw | ConvertFrom-Json
        $manifest.runbookSizeBytes | Should -Be $body.LongLength
        $manifest.runbookSha256 | Should -BeExactly $bodyHash
        (Get-FileHash -LiteralPath $result.RunbookScriptPath -Algorithm SHA256).Hash.ToLowerInvariant() | Should -BeExactly $bodyHash
    }
    It 'uploads only the verified snapshot when the generated file changes after verification' {
        $env:COMPUTE_KIND = 'automation'
        $global:pub.ReplaceRunbookFile = $true
        $result = & "$root/scripts/Publish-AutomationRunbook.ps1" @target -ResourceGroupName rg -AutomationAccountName aa -StorageAccountName reportstore -ManualOnly -SkipTemplatePublish
        $draft = @($global:pub.Requests | Where-Object { $_.Method -eq 'PUT' -and $_.Uri -match '/draft/content\?' })
        $draft.Count | Should -Be 1
        ($draft[0].Body -is [byte[]]) | Should -BeTrue
        [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($draft[0].Body)).ToLowerInvariant() |
            Should -BeExactly $result.RunbookSha256
        (Get-FileHash -LiteralPath $result.RunbookScriptPath).Hash.ToLowerInvariant() | Should -Not -Be $result.RunbookSha256
    }

    It 'stops publication on package failure or drift: <_>' -ForEach @('Failed','WrongVersion','ExtraPackage') {
        $global:pub.PackageMode=$_
        $env:COMPUTE_KIND='automation'
        {& "$root/scripts/Publish-AutomationRunbook.ps1" @target -ResourceGroupName rg -AutomationAccountName aa -StorageAccountName reportstore -ManualOnly -SkipTemplatePublish | Out-Null} | Should -Throw
        @($global:pub.Requests | Where-Object {$_.Method -in @('PUT','POST') -and $_.Uri -match '/runbooks/'}).Count | Should -Be 0
    }
    It 'publishes manual-only Automation through <Entry> without changing schedules or starting jobs' -ForEach @(
        @{Entry='Publish-AutomationRunbook'},@{Entry='Publish-Deployment'},@{Entry='Deploy'}
    ) {
        $env:COMPUTE_KIND='automation'
        $parameters=@{}+$target
        $parameters.ResourceGroupName='rg';$parameters.ManualOnly=$true
        if($Entry -eq 'Deploy'){$parameters.SkipProvision=$true;$parameters.SkipValidation=$true}
        else {$parameters.AutomationAccountName='aa';$parameters.StorageAccountName='reportstore'}
        $result=@(& "$root/scripts/$Entry.ps1" @parameters) | Where-Object {$_.PSObject.Properties['ManualOnly']} | Select-Object -Last 1
        $result.ManualOnly | Should -BeTrue
        if($Entry -eq 'Publish-AutomationRunbook'){$result.ScheduleName | Should -Be ''}
        else {$result.AutomationPublish.ManualOnly | Should -Contain $true}
        @($global:pub.Writes | Where-Object {$_ -match '/(schedules|jobSchedules|webhooks|jobs)(/|\?)'}).Count | Should -Be 0
        @($global:pub.Writes | Where-Object {$_ -match '/runbooks/Invoke-DashboardPipeline/publish\?'}).Count | Should -Be 1
        @($global:pub.Requests | Where-Object {$_.Method -eq 'GET' -and $_.Uri -match '/(schedules|jobSchedules|webhooks)\?'}).Count | Should -BeGreaterOrEqual 3
    }
    It 'rejects unsafe manual-only scheduling state before any write through <Entry> (<State>)' -ForEach @(
        foreach($entry in @('Publish-AutomationRunbook','Publish-Deployment')){
            foreach($state in @('ExistingSchedule','ExistingLink','ExistingWebhook','Malformed','NullValue','ScalarValue','Paged','FailedRead',
                'PartialResponse','ArrayRoot','ArrayNextLink','NumericNextLink','WhitespaceNextLink','NullRoot','InvalidJson','HttpFailure','NulNextLink','SoftHyphenNextLink')){
                @{Entry=$entry;State=$state}
            }
        }
    ) {
        $env:COMPUTE_KIND='automation'
        $global:pub.ScheduleState=$State
        $global:pub.ScheduleReadFailure=($State -eq 'FailedRead')
        $expectedError=if($State -eq 'FailedRead'){'*Fixture schedule read failure*'}else{'*ManualOnly*'}
        {& "$root/scripts/$Entry.ps1" @target -ResourceGroupName rg -AutomationAccountName aa -StorageAccountName reportstore -ManualOnly | Out-Null} | Should -Throw $expectedError
        $global:pub.Writes.Count | Should -Be 0
    }
    It 'rejects duplicate manual-only inventory properties through <Entry> (<State>)' -ForEach @(
        foreach ($entry in @('Publish-AutomationRunbook','Publish-Deployment')) {
            foreach ($state in @('DuplicateValue','EscapedDuplicateValue','DuplicateNextLink','CaseDuplicateNextLink')) {
                @{Entry=$entry;State=$state}
            }
        }
    ) {
        $env:COMPUTE_KIND = 'automation'
        $global:pub.ScheduleState = $State
        { & "$root/scripts/$Entry.ps1" @target -ResourceGroupName rg -AutomationAccountName aa -StorageAccountName reportstore -ManualOnly | Out-Null } |
            Should -Throw '*ManualOnly*'
        $global:pub.Writes.Count | Should -Be 0
    }
    It 'withholds manual-only activation when duplicate manual-only inventory properties appear after staging' {
        $env:COMPUTE_KIND = 'automation'
        $global:pub.ScheduleState = 'LateDuplicateValue'
        { & "$root/scripts/Publish-AutomationRunbook.ps1" @target -ResourceGroupName rg -AutomationAccountName aa -StorageAccountName reportstore -ManualOnly -SkipTemplatePublish } |
            Should -Throw '*ManualOnly*'
        @($global:pub.Writes | Where-Object { $_ -match '/draft/' }).Count | Should -BeGreaterThan 0
        @($global:pub.Writes | Where-Object { $_ -match '/publish\?' }).Count | Should -Be 0
    }
    It 'accepts a complete empty manual-only inventory with <State>' -ForEach @(
        @{State='NullNextLink'},@{State='EmptyNextLink'}
    ) {
        $env:COMPUTE_KIND='automation'
        $global:pub.ScheduleState=$State
        $result=& "$root/scripts/Publish-AutomationRunbook.ps1" @target -ResourceGroupName rg -AutomationAccountName aa -StorageAccountName reportstore -ManualOnly
        $result.ManualOnly | Should -BeTrue
        @($global:pub.Writes | Where-Object {$_ -match '/(schedules|jobSchedules|webhooks|jobs)(/|\?)'}).Count | Should -Be 0
    }
    It 'uses the documented Automation inventory API versions before admitting manual-only publication' {
        $env:COMPUTE_KIND = 'automation'
        $global:pub.ScheduleState = 'PinnedApiVersions'
        $published = & "$root/scripts/Publish-AutomationRunbook.ps1" @target -ResourceGroupName rg -AutomationAccountName aa -StorageAccountName reportstore -ManualOnly
        $published.ManualOnly | Should -BeTrue
        @($global:pub.Requests | Where-Object { $_.Method -eq 'GET' -and $_.Uri -match '/webhooks\?api-version=2024-10-23$' }).Count | Should -Be 2
    }
    It 'rejects manual-only mode on <Compute>/<Web>/<Package> before any write through <Entry>' -ForEach @(
        foreach($entry in @('Publish-AutomationRunbook','Publish-Deployment','Deploy')){
            @{Entry=$entry;Compute='functionapp';Web='none';Package='auto'}
            @{Entry=$entry;Compute='automation';Web='containerapp';Package='auto'}
            @{Entry=$entry;Compute='automation';Web='none';Package='dual'}
        }
    ) {
        $env:COMPUTE_KIND=$Compute;$env:WEB_KIND=$Web;$env:DASHBOARD_PACKAGE_MODE=$Package
        {& "$root/scripts/$Entry.ps1" @target -ResourceGroupName rg -ManualOnly | Out-Null} | Should -Throw '*ManualOnly requires*'
        $global:pub.Writes.Count | Should -Be 0
    }
    It 'keeps manual-only BuildOnly and fully specified planning offline without claiming scheduling readback' {
        $env:COMPUTE_KIND='automation'
        & "$root/scripts/Publish-AutomationRunbook.ps1" -ManualOnly -BuildOnly | Out-Null
        $plan=& "$root/scripts/Publish-Deployment.ps1" -ResourceGroupName rg -AutomationAccountName aa -StorageAccountName reportstore -ManualOnly -PlanOnly
        $plan.ManualOnly | Should -BeTrue
        $plan.Operations | Should -Contain 'Publish Automation runbook without schedules (requires an account without schedules or webhooks)'
        $global:pub.Cli.Count | Should -Be 0
        $global:pub.Requests.Count | Should -Be 0
    }
    It 'blocks manual-only Deploy from entering provisioning before admission' {
        $env:COMPUTE_KIND = 'automation'
        { & "$root/scripts/Deploy.ps1" @target -ResourceGroupName rg -ManualOnly -SkipValidation } |
            Should -Throw '*ManualOnly requires -SkipProvision*'
        $global:pub.Cli.Count | Should -Be 0
        $global:pub.Writes.Count | Should -Be 0
    }

    It 'stops manual-only runbook activation when a schedule appears after draft staging' {
        $env:COMPUTE_KIND = 'automation'
        $global:pub.ScheduleState = 'LateSchedule'
        { & "$root/scripts/Publish-AutomationRunbook.ps1" @target -ResourceGroupName rg -AutomationAccountName aa -StorageAccountName reportstore -ManualOnly -SkipTemplatePublish } |
            Should -Throw '*ManualOnly requires an Automation account with no schedules*'
        @($global:pub.Writes | Where-Object { $_ -match '/draft/' }).Count | Should -BeGreaterThan 0
        @($global:pub.Writes | Where-Object { $_ -match '/publish\?|/(schedules|jobSchedules|webhooks|jobs)(/|\?)' }).Count | Should -Be 0
    }

    It 'stops Automation after one mutation even with a cached token' {
        $global:pub.DisableAfter=1
        {& "$root/scripts/Publish-AutomationRunbook.ps1" @target -ResourceGroupName rg -AutomationAccountName aa -StorageAccountName reportstore -SkipTemplatePublish | Out-Null} | Should -Throw '*Enabled*'
        $global:pub.Writes.Count | Should -Be 1
    }
    It 'publishes template files using the maintained bound path and stops on state change' {
        $templates=Join-Path $TestDrive templates;New-Item $templates -ItemType Directory -Force|Out-Null
        'one'|Set-Content "$templates/one.html";'two'|Set-Content "$templates/two.html"
        $global:pub.DisableAfter=1
        {& "$root/scripts/Publish-TemplateAssets.ps1" @target -ResourceGroupName rg -StorageAccountName reportstore -TemplatesPath $templates | Out-Null} | Should -Throw '*Enabled*'
        $global:pub.Writes.Count | Should -Be 1
    }
    It 'propagates explicit selectors through hosted orchestration and auth planning without uploads' {
        $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
        $env:WEB_KIND='containerapp'
        $result=& "$root/scripts/Publish-Deployment.ps1" @target -ResourceGroupName rg -FunctionAppName fn -ContainerAppName ca -StorageAccountName reportstore -PlanOnly
        $result.HostedSurfacePlan.AuthManagementMode | Should -Be 'Managed'
        $global:pub.Writes.Count | Should -Be 0
        $global:pub.Reads | Should -BeGreaterThan 4
    }
    Context 'Managed hosted auth readback' {
        BeforeEach {
            $auth = $global:pub.Auth
            $params = $target + @{ResourceGroupName='rg';ContainerAppName='ca';WarningAction='SilentlyContinue'}
            $entry = "$root/scripts/Set-HostedSurfaceAuth.ps1"
        }
        It 'refuses <Fault> drift before the first dependent Graph write' -ForEach @(
            @{Fault='Action'}, @{Fault='Exclusions'}, @{Fault='Provider'}, @{Fault='Issuer'}, @{Fault='Audience'},
            @{Fault='DisabledProvider'}, @{Fault='PolicyAdded'}, @{Fault='PathType'}, @{Fault='HttpSettings'}
        ) {
            $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
            $auth.PreConfig=$auth.Config
            $auth.Apps.value=@($auth.App)
            $auth.ExistingSp=$auth.PreSp
            $auth.ChangeAfter=0
            $auth.Drift=$auth.Config | ConvertTo-Json -Depth 12 | ConvertFrom-Json -AsHashtable
            $properties=$auth.Drift.properties
            $aad=$properties.identityProviders.azureActiveDirectory
            switch ($Fault) {
                Action { $properties.globalValidation.unauthenticatedClientAction='Return401' }
                Exclusions { $properties.globalValidation.excludedPaths=@('/private-fixture') }
                Provider { $properties.globalValidation.redirectToProvider='other' }
                Issuer { $aad.registration.openIdIssuer='https://other.invalid' }
                Audience { $aad.validation.allowedAudiences+= $auth.SpId }
                DisabledProvider { $aad.enabled=$false }
                PolicyAdded { $properties.identityProviders.google=@{enabled=$true} }
                PathType { $auth.PreConfig.properties.globalValidation.excludedPaths=@(); $properties.globalValidation.excludedPaths=$null }
                HttpSettings { $properties.httpSettings=@{requireHttps=$false} }
            }
            { & $entry @params } | Should -Throw '*auth policy changed*'
            $global:pub.Writes.Count | Should -Be 0
        }
        It 'binds the full policy across planning and apply before any writes' {
            $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
            $auth.PreConfig=$auth.Config
            $auth.Apps.value=@($auth.App)
            $auth.ExistingSp=$auth.PreSp
            $plan=& $entry @params -PlanOnly
            $auth.PreConfig.properties.globalValidation.unauthenticatedClientAction='Return401'
            { & $entry @params -ExpectedAuthPlan $plan } | Should -Throw '*auth policy changed after publisher preflight*'
            $global:pub.Writes.Count | Should -Be 0
        }
        It 'stops same-client action drift after <Count> Graph writes without a PUT' -ForEach @(
            @{Count=1}, @{Count=2}
        ) {
            $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
            $auth.PreConfig=$auth.Config
            $auth.Apps.value=@($auth.App)
            $auth.ExistingSp=$auth.PreSp
            $auth.ChangeAfter=$Count
            $auth.Drift=$auth.Config | ConvertTo-Json -Depth 12 | ConvertFrom-Json -AsHashtable
            $auth.Drift.properties.globalValidation.unauthenticatedClientAction='Return401'
            { & $entry @params } | Should -Throw '*auth policy changed*'
            $global:pub.Writes.Count | Should -Be $Count
            $auth.Applied | Should -BeFalse
        }
        It 'allows stable policy with reordered fields and unrelated resource metadata' {
            $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
            $auth.PreConfig=$auth.Config
            $auth.Apps.value=@($auth.App)
            $auth.ExistingSp=$auth.PreSp
            $auth.ChangeAfter=0
            $properties=$auth.Config.properties
            $auth.Drift=@{id=$auth.ConfigId;systemData=@{modified='later'};properties=[ordered]@{
                identityProviders=$properties.identityProviders
                globalValidation=$properties.globalValidation
                platform=$properties.platform
            }}
            (& $entry @params).CurrentAuthEnabled | Should -BeTrue
        }
        It 'rejects <Change> in the publisher handoff before uploading templates' -ForEach @(
            @{Change='audience'},@{Change='auth management'},@{Change='mode'}
        ) {
            $env:WEB_KIND='containerapp'
            $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
            $policy=[pscustomobject]@{ Mode='functionapp/containerapp/hosted'; Managed=$true; Audience=$auth.Group.id }
            if ($Change -eq 'auth management') { $env:SKIP_HOSTED_AUTH_SETUP='true' }
            if ($Change -eq 'mode') { $env:WEB_KIND='none' }
            { & "$root/scripts/Publish-Deployment.ps1" @params -ExpectedDeploymentPolicy $policy } |
                Should -Throw '*changed before publication*'
            $global:pub.Writes.Count | Should -Be 0
        }
        It 'refuses an omitted audience before any publisher write in <Publisher>' -ForEach @(
            @{Publisher='Set-HostedSurfaceAuth'}, @{Publisher='Publish-HostedSurface'}, @{Publisher='Publish-Deployment'}
        ) {
            $env:WEB_KIND='containerapp'
            $auth.PreConfig = $auth.Config
            $auth.ExistingSp = @{id=$auth.SpId;appId=$auth.ClientId;appRoleAssignmentRequired=$true}
            $auth.Apps.value=@($auth.App)
            { & "$root/scripts/$Publisher.ps1" @params } | Should -Throw '*Select a managed viewer group*'
            $global:pub.Writes.Count | Should -Be 0
        }
        It 'does not implicitly migrate a restricted enterprise app with tenant-wide approval' {
            $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
            $auth.PreConfig = $auth.Config
            $auth.ExistingSp = @{id=$auth.SpId;appId=$auth.ClientId;appRoleAssignmentRequired=$true}
            $auth.Apps.value=@($auth.App)
            { & $entry @params } | Should -Throw '*widen*'
            $global:pub.Writes.Count | Should -Be 0
        }
        It 'rejects a conflicting viewer policy before mutation' {
            $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
            { & $entry @params -SecurityGroup $auth.Group.id } | Should -Throw '*Ambiguous*'
            $global:pub.Writes.Count | Should -Be 0
        }
        It 'rejects a conflicting azd selection before mutation' {
            $global:pub.UseNativeAzd=$true
            Set-Content "$azdFixture/values" '{"HOSTED_AUTH_SECURITY_GROUP":"Fixture Viewers"}'
            $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
            { & $entry @params } | Should -Throw '*Ambiguous*'
            $global:pub.Writes.Count | Should -Be 0
        }
        It 'accepts explicit tenant-wide approval from azd' {
            $global:pub.UseNativeAzd=$true
            Set-Content "$azdFixture/values" '{"HOSTED_AUTH_ALLOW_TENANT_WIDE":"true"}'
            $result = & $entry @params
            $result.AuthAccessScope | Should -Be 'TenantWide'
        }
        It 'does not adopt a same-name app with <Fault>' -ForEach @(
            @{Fault='NoCallback'},@{Fault='OtherTenantPolicy'},@{Fault='ActiveClientMismatch'},@{Fault='Duplicate'}
        ) {
            $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
            $auth.Apps.value=@($auth.App)
            switch ($Fault) {
                NoCallback { $auth.App.web.redirectUris=@() }
                OtherTenantPolicy { $auth.App.signInAudience='AzureADMultipleOrgs' }
                ActiveClientMismatch { $auth.PreConfig=$auth.Config; $auth.App.appId=$auth.SpId }
                Duplicate { $auth.Apps.value+= $auth.App }
            }
            { & $entry @params } | Should -Throw
            $global:pub.Writes.Count | Should -Be 0
        }
        It 'preserves active external configuration without managed reads or writes' {
            $auth.PreConfig=$auth.Config
            $auth.PreConfig.properties.identityProviders.azureActiveDirectory.validation.allowedAudiences += $auth.SpId
            $result=& $entry @params -SkipAuthSetup
            $result.CurrentAuthEnabled | Should -BeTrue
            $result.AuthManagementMode | Should -Be 'Skipped'
            $result.AppRegistrationClientId | Should -Be $auth.ClientId
            $global:pub.Writes.Count | Should -Be 0
            @($global:pub.Requests | Where-Object Uri -Match 'graph.microsoft.com').Count | Should -Be 0
            @($global:pub.Requests | Where-Object Uri -EQ $auth.Url).Count | Should -Be 1
        }
        It 'stops at the first ingress change after <Count> writes' -ForEach @(
            @{Count=0},@{Count=1},@{Count=3}
        ) {
            $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
            $auth.MoveDuringGraph=$Count
            { & $entry @params } | Should -Throw '*ingress changed*'
            $global:pub.Writes.Count | Should -Be $Count
            $auth.Applied | Should -BeFalse
        }
        It 'rejects an existing narrower policy before any writes' {
            $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
            $auth.PreConfig=$auth.Config
            $auth.Config.properties.identityProviders.azureActiveDirectory.validation.defaultAuthorizationPolicy=@{
                allowedPrincipals=@{groups=@($auth.Group.id)}
            }
            { & $entry @params } | Should -Throw '*restrictions*'
            $global:pub.Writes.Count | Should -Be 0
        }
        It 'rejects a nonsecurity group before mutation' {
            $auth.Group.securityEnabled=$false
            { & $entry @params -SecurityGroup $auth.Group.id } | Should -Throw '*security group*'
            $global:pub.Writes.Count | Should -Be 0
        }
        It 'stops a changed audience between planning and apply' {
            $plan = & $entry @params -SecurityGroup $auth.Group.id -PlanOnly
            $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
            { & $entry @params -ExpectedAuthPlan $plan } | Should -Throw '*selection changed*'
            $global:pub.Writes.Count | Should -Be 0
        }
        It 'requires authentication and reads back tenant-wide policy after the existing PUT' {
            $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
            $result = & $entry @params
            $result.CurrentAuthEnabled | Should -BeTrue
            $result.AuthAccessScope | Should -Be 'TenantWide'
            $auth.PagesRead | Should -Be 0
            $calls = @($global:pub.Requests | Where-Object Uri -EQ $auth.Url)
            ($calls.Method -join ',') | Should -Be 'GET,GET,GET,GET,GET,PUT,GET'
            $payload = (($calls | Where-Object Method -EQ 'PUT').Body | ConvertFrom-Json).properties
            $payload.globalValidation.PSObject.Properties.Name | Should -Not -Contain 'requireAuthentication'
            $payload.globalValidation.unauthenticatedClientAction | Should -BeExactly 'RedirectToLoginPage'
            $payload.globalValidation.excludedPaths.Count | Should -Be 0
            $payload.globalValidation.redirectToProvider | Should -BeExactly 'azureactivedirectory'
            $payload.identityProviders.azureActiveDirectory.enabled | Should -BeTrue
            $global:pub.Writes.Count | Should -Be 4
            @($global:pub.Writes | Where-Object { $_ -match 'PATCH .*servicePrincipals' }).Count | Should -Be 0
        }
        It 'checks the new restricted grant independently after apply' {
            $auth.Sp.appRoleAssignmentRequired = $true
            $result = & $entry @params -SecurityGroup 'Fixture Viewers'
            $result.CurrentAuthEnabled | Should -BeTrue
            $result.AuthAccessScope | Should -Be 'SecurityGroupRestricted'
            $auth.PagesRead | Should -Be 2
            $global:pub.Writes.Count | Should -Be 6
            $global:pub.Writes[-1] | Should -Be "HTTP PUT $($auth.Url)"
        }
        It 'finds the exact assignment on page two before and after apply without another grant' {
            $auth.Sp.appRoleAssignmentRequired = $true
            $auth.Before = $auth.After = @(@{value=@();'@odata.nextLink'=$auth.Next},$auth.After[0])
            $result = & $entry @params -SecurityGroup $auth.Group.id
            $result.CurrentAuthEnabled | Should -BeTrue
            $auth.PagesRead | Should -Be 4
            $global:pub.Writes.Count | Should -Be 5
        }
        It 'does no managed apply for <Mode>' -ForEach @(@{Mode='PlanOnly'},@{Mode='SkipAuthSetup'}) {
            $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
            $params[$Mode] = $true
            $result = & $entry @params
            $result.CurrentAuthEnabled | Should -BeFalse
            $global:pub.Writes.Count | Should -Be 0
        }
        It 'rejects <_> after a successful PUT' -ForEach @(
            'ArmId','Ingress','ReadDenied','Platform','MissingAction','ExtraPolicy','ClaimChecks','Anonymous','StringTrue','ArrayPlatform','Action','RedirectProvider',
            'Exclusion','AdditionalProvider','DisabledEntra','Issuer','Client','Audience','ExtraAudience','ScalarAudience',
            'Application','ApplicationClient','MultiTenant','CallbackCase','ExtraCallback','SpaCallback',
            'Principal','PrincipalClient','TenantPolicy','UntypedPolicy','MissingPolicy'
        ) {
            $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
            $properties = $auth.Config.properties
            $validation = $properties.globalValidation
            $aad = $properties.identityProviders.azureActiveDirectory
            $Fault = $_
            switch ($Fault) {
                ArmId { $auth.Config.id = $auth.Config.id.Replace('/ca/', '/other/') }
                Ingress { $auth.MoveHost = $true }
                ReadDenied { $auth.FailRead = $true }
                Platform { $properties.platform.enabled = $false }
                MissingAction { $validation.Remove('unauthenticatedClientAction') }
                ExtraPolicy { $aad.validation.defaultAuthorizationPolicy=@{allowedPrincipals=@{groups=@($auth.Group.id)}} }
                ClaimChecks { $aad.validation.jwtClaimChecks=@{allowedClientApplications=@($auth.AppId)} }
                Anonymous { $validation.requireAuthentication = $false }
                StringTrue { $validation.requireAuthentication = 'true' }
                ArrayPlatform { $properties.platform = @($properties.platform) }
                Action { $validation.unauthenticatedClientAction = 'AllowAnonymous' }
                RedirectProvider { $validation.redirectToProvider = 'other' }
                Exclusion { $validation.excludedPaths = @('/data/*') }
                AdditionalProvider { $properties.identityProviders.google = @{enabled=$true} }
                DisabledEntra { $aad.enabled = $false }
                Issuer { $aad.registration.openIdIssuer = "https://login.microsoftonline.com/$subscription/v2.0" }
                Client { $aad.registration.clientId = $auth.SpId }
                Audience { $aad.validation.allowedAudiences = @($auth.SpId) }
                ExtraAudience { $aad.validation.allowedAudiences += $auth.SpId }
                ScalarAudience { $aad.validation.allowedAudiences = $auth.ClientId }
                Application { $auth.App.id = $auth.SpId }
                ApplicationClient { $auth.App.appId = $auth.SpId }
                MultiTenant { $auth.App.signInAudience = 'AzureADMultipleOrgs' }
                CallbackCase { $auth.App.web.redirectUris[0] = $auth.App.web.redirectUris[0].Replace('callback','Callback') }
                ExtraCallback { $auth.App.web.redirectUris += 'https://other.invalid' }
                SpaCallback { $auth.App.spa = @{redirectUris=@('https://other.invalid')} }
                Principal { $auth.Sp.id = $auth.AppId }
                PrincipalClient { $auth.Sp.appId = $auth.AppId }
                TenantPolicy { $auth.Sp.appRoleAssignmentRequired = $true }
                UntypedPolicy { $auth.Sp.appRoleAssignmentRequired = 'false' }
                MissingPolicy { $auth.Sp.Remove('appRoleAssignmentRequired') }
            }
            { & $entry @params } | Should -Throw 'Managed hosted auth readback failed for *Review applied state before retrying.'
            $auth.Applied | Should -BeTrue
            $global:pub.Writes.Count | Should -Be 4
        }
        It 'rejects restricted <_> after the grant and PUT' -ForEach @(
            'Unrestricted','Missing','WrongGroup','User','WrongRole','WrongResource','Duplicate','LateExtra','Partial',
            'ConflictingCount','MissingCollection','Scalar','DuplicateKey','ArrayRoot','NullLink','OffHost','OtherPrincipal','Filtered','Loop'
        ) {
            $auth.Sp.appRoleAssignmentRequired = $true
            $page = $auth.After[0]
            $grant = $page.value[0]
            $Fault = $_
            switch ($Fault) {
                Unrestricted { $auth.Sp.appRoleAssignmentRequired = $false }
                Missing { $page.value = @() }
                WrongGroup { $grant.principalId = $auth.AppId }
                User { $grant.principalType = 'User' }
                WrongRole { $grant.appRoleId = $auth.AppId }
                WrongResource { $grant.resourceId = $auth.AppId }
                Duplicate { $page.value += $grant }
                LateExtra {
                    $page['@odata.nextLink'] = $auth.Next
                    $extra = $grant.Clone()
                    $extra.principalId = $auth.AppId
                    $auth.After += @{value=@($extra)}
                }
                Partial { $auth.Partial = $true }
                ConflictingCount { $page['@odata.count'] = 2 }
                MissingCollection { $page.Remove('value') }
                Scalar { $page.value = $grant }
                DuplicateKey { $auth.After = @('{"value":[],"value":' + (ConvertTo-Json -InputObject $page.value) + '}') }
                ArrayRoot { $auth.After = @('[' + ($page | ConvertTo-Json -Depth 5) + ']') }
                NullLink { $page['@odata.nextLink'] = $null }
                OffHost { $page['@odata.nextLink'] = $auth.Next.Replace('graph.microsoft.com','other.invalid') }
                OtherPrincipal { $page['@odata.nextLink'] = $auth.Next.Replace($auth.SpId,$auth.AppId) }
                Filtered { $page['@odata.nextLink'] = $auth.Next + '&$filter=private-fixture' }
                Loop {
                    $page['@odata.nextLink'] = $auth.Next
                    $auth.After += @{value=@();'@odata.nextLink'=$auth.Next}
                }
            }
            { & $entry @params -SecurityGroup $auth.Group.id } | Should -Throw 'Managed hosted auth readback failed for *Review applied state before retrying.'
            $auth.Applied | Should -BeTrue
            $global:pub.Writes.Count | Should -Be 6
            if ($Fault -in 'LateExtra','Loop') { $auth.PagesRead | Should -Be 3 }
            if ($Fault -in 'OffHost','OtherPrincipal','Filtered') {
                @($global:pub.Requests | Where-Object Uri -Match 'skiptoken').Count | Should -Be 0
            }
        }
        It 'binds an existing registration across patch and final readback' {
            $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
            $auth.Apps.value = @($auth.App)
            $result = & $entry @params
            $result.AppRegistrationClientId | Should -Be $auth.ClientId
            @($global:pub.Requests | Where-Object { $_.Uri -like "*/applications/$($auth.AppId)?*" -and $_.Method -eq 'GET' }).Count | Should -Be 2
        }
        It 'stops when an existing application changes identity after PATCH' {
            $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
            $auth.Apps.value = @($auth.App)
            $auth.Updated.id = $auth.SpId
            { & $entry @params } | Should -Throw '*identity changed*'
            $global:pub.Writes.Count | Should -Be 1
        }
        It 'rejects a shared registration before changing its callbacks' {
            $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
            $auth.App.web.redirectUris += 'https://other.invalid'
            $auth.Apps.value = @($auth.App)
            { & $entry @params } | Should -Throw '*one matching value*'
            $global:pub.Writes.Count | Should -Be 0
        }
        It 'rejects incomplete discovery before creating an application' {
            $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
            $auth.Apps['@odata.nextLink'] = $auth.Next
            { & $entry @params } | Should -Throw '*Incomplete*discovery*'
            $global:pub.Writes.Count | Should -Be 0
        }
        It 'rejects a mismatched group before mutation' {
            { & $entry @params -SecurityGroup $auth.SpId } | Should -Throw '*security group*'
            $global:pub.Writes.Count | Should -Be 0
        }
        It 'refuses unexpected grants before template or Graph writes through <Publisher>' -ForEach @(
            @{Publisher='Publish-HostedSurface'}, @{Publisher='Publish-Deployment'}
        ) {
            $env:WEB_KIND='containerapp'
            $auth.PreConfig=$auth.Config
            $auth.Apps.value=@($auth.App)
            $auth.ExistingSp=@{id=$auth.SpId;appId=$auth.ClientId;appRoleAssignmentRequired=$true}
            $auth.Before=@(@{value=$auth.After[0].value;'@odata.nextLink'=$auth.Next},$auth.After[0])
            { & "$root/scripts/$Publisher.ps1" @params -SecurityGroup $auth.Group.id } | Should -Throw '*complete group assignment inventory*'
            $auth.PagesRead | Should -Be 2
            $global:pub.Writes.Count | Should -Be 0
        }
        It 'never switches off an enterprise app assignment requirement found during apply' {
            $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
            $auth.PreSp.appRoleAssignmentRequired=$true
            { & $entry @params } | Should -Throw '*widen*'
            @($global:pub.Writes | Where-Object { $_ -match 'PATCH .*servicePrincipals' }).Count | Should -Be 0
            $auth.Applied | Should -BeFalse
        }
        It 'checks the inventory of a new enterprise application before consent or policy writes' {
            $auth.Before[0]['@odata.nextLink'] = 'https://other.invalid/'
            { & $entry @params -SecurityGroup $auth.Group.id } | Should -Throw '*complete group assignment inventory*'
            ($global:pub.Writes -join ',') | Should -Be 'HTTP POST https://graph.microsoft.com/v1.0/applications,HTTP POST https://graph.microsoft.com/v1.0/servicePrincipals'
        }
        It 'admits exact existing restricted inventory before the first Graph write' {
            $auth.PreConfig=$auth.Config
            $auth.Apps.value=@($auth.App)
            $auth.Sp.appRoleAssignmentRequired=$true
            $auth.ExistingSp=$auth.Sp
            $auth.Before=$auth.After
            $result = & $entry @params -SecurityGroup $auth.Group.id
            $result.AuthAccessScope | Should -Be 'SecurityGroupRestricted'
            $firstWrite = @($global:pub.Requests | Where-Object Method -NE GET)[0]
            $inventory = @($global:pub.Requests | Where-Object { $_.Uri.StartsWith($auth.Collection) })[0]
            $global:pub.Requests.IndexOf($inventory) | Should -BeLessThan $global:pub.Requests.IndexOf($firstWrite)
        }
        It 'does not attempt a grant or PUT with an incomplete prior inventory' {
            $auth.Apps.value=@($auth.App)
            $auth.ExistingSp=@{id=$auth.SpId;appId=$auth.ClientId;appRoleAssignmentRequired=$true}
            $auth.Before[0]['@odata.nextLink'] = 'https://other.invalid/'
            { & $entry @params -SecurityGroup $auth.Group.id } | Should -Throw '*complete group assignment inventory*'
            $global:pub.Writes.Count | Should -Be 0
            $auth.Applied | Should -BeFalse
        }
    }
    It 'uses a tenant-bound Graph token for actual hosted auth mutations' {
        $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
        & "$root/scripts/Set-HostedSurfaceAuth.ps1" @target -ResourceGroupName rg -ContainerAppName ca | Out-Null
        $global:pub.Writes.Count | Should -BeGreaterThan 3
        @($global:pub.TokenRequests | Where-Object {$_ -match "--resource https://graph.microsoft.com --output json --only-show-errors --tenant $tenant"}).Count | Should -BeGreaterThan 0
    }
    It 'rejects mismatched Graph tenant metadata before hosted auth mutation' {
        $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
        $global:pub.GraphMismatch=$true
        {& "$root/scripts/Set-HostedSurfaceAuth.ps1" @target -ResourceGroupName rg -ContainerAppName ca | Out-Null} | Should -Throw '*matching the explicit Azure target*'
        $global:pub.Writes.Count | Should -Be 0
    }
    It 'stops hosted auth after the first mutation when subscription state changes' {
        $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
        $global:pub.DisableAfter=1
        {& "$root/scripts/Set-HostedSurfaceAuth.ps1" @target -ResourceGroupName rg -ContainerAppName ca | Out-Null} | Should -Throw '*Enabled*'
        $global:pub.Writes.Count | Should -Be 1
    }
    It 'keeps BuildOnly and fully specified non-hosted planning authentication-free' {
        & "$root/scripts/Publish-FunctionAppPackage.ps1" -BuildOnly | Out-Null
        & "$root/scripts/Publish-AutomationRunbook.ps1" -BuildOnly | Out-Null
        & "$root/scripts/Publish-Deployment.ps1" -ResourceGroupName rg -FunctionAppName fn -StorageAccountName reportstore -PlanOnly | Out-Null
        $global:pub.Cli.Count | Should -Be 0
        $global:pub.Reads | Should -Be 0
    }
    It 'runs the complete non-hosted orchestration for <Kind>' -ForEach @(@{Kind='functionapp'},@{Kind='automation'}) {
        $env:COMPUTE_KIND=$Kind
        $result=& "$root/scripts/Publish-Deployment.ps1" @target -ResourceGroupName rg -FunctionAppName fn -AutomationAccountName aa -StorageAccountName reportstore
        $result.TemplatePublish.PublisherContract | Should -Be 'build-layer-v1'
        $global:pub.Writes.Count | Should -BeGreaterThan 3
    }
    It 'runs Deploy publication with explicit selectors without requiring provision tooling' {
        & "$root/scripts/Deploy.ps1" @target -ResourceGroupName rg -SkipValidation -SkipProvision | Out-Null
        $global:pub.Writes.Count | Should -BeGreaterThan 3
    }
    It 'refuses a changed azd selection before <Operation>' -ForEach @(
        @{ Operation = 'preview'; Preview = $true }
        @{ Operation = 'provision'; Preview = $false }
    ) {
        $global:pub.UseNativeAzd = $true
        Set-Content "$azdFixture/values" @("AZURE_SUBSCRIPTION_ID=$subscription", "AZURE_TENANT_ID=$tenant")
        $validation = Join-Path $root 'scripts/Validate-Repository.ps1'
        @'
param([switch]$ValidateAllUpstreamContracts)
Set-Content "$env:ASTRA_AZD_FIXTURE/values" 'AZURE_SUBSCRIPTION_ID=99999999-9999-4999-8999-999999999999'
'@ | Set-Content $validation
        Set-Alias azd $nativeAzd
        try {
            { & "$root/scripts/Deploy.ps1" -PlanOnly:$Preview -SkipPublish | Out-Null } |
                Should -Throw '*selected azd environment must match*'
            (Get-Content "$azdFixture/calls") | Should -Be @('env get-values', 'env get-values --output json')
        }
        finally {
            Copy-Item "$root/scripts/Validate-Repository.maintained.ps1" $validation -Force
        }
    }
    It 'stops before provisioning on <Kind>' -ForEach @(
        @{ Kind = 'duplicate selected environment settings'; Expected = '*duplicate environment entries*' }
        @{ Kind = 'selected environment data present only on stderr'; Expected = '*empty stdout*' }
    ) {
        $global:pub.UseNativeAzd = $true
        $settings = @("AZURE_SUBSCRIPTION_ID=$subscription", "AZURE_TENANT_ID=$tenant")
        if ($Kind -eq 'duplicate selected environment settings') {
            Set-Content "$azdFixture/values" -Value ($settings + "AZURE_TENANT_ID=$tenant")
        }
        else {
            Set-Content "$azdFixture/values" -Value ''
            Set-Content "$azdFixture/stderr" -Value $settings
        }
        Set-Alias azd $nativeAzd
        { & "$root/scripts/Deploy.ps1" @target -SkipValidation -SkipPublish | Out-Null } |
            Should -Throw $Expected
        @(Get-Content "$azdFixture/calls") | Should -HaveCount 1
    }
    It 'allows the freshly matched <Operation> old control' -ForEach @(
        @{ Operation = 'preview'; Preview = $true; Call = 'provision --preview' }
        @{ Operation = 'provision'; Preview = $false; Call = 'provision' }
    ) {
        $global:pub.UseNativeAzd = $true
        Set-Content "$azdFixture/values" @("AZURE_SUBSCRIPTION_ID=$subscription", "AZURE_TENANT_ID=$tenant")
        Set-Alias azd $nativeAzd
        & "$root/scripts/Deploy.ps1" -PlanOnly:$Preview -SkipValidation -SkipPublish | Out-Null
        (Get-Content "$azdFixture/calls") | Should -Be @('env get-values', 'env get-values --output json', $Call)
    }
    It 'rejects <Selection> resource group before <Operation> with an explicit target group' -ForEach @(
        @{ Operation = 'preview'; Preview = $true; Selection = 'a different'; Group = 'other-rg' }
        @{ Operation = 'provision'; Preview = $false; Selection = 'a different'; Group = 'other-rg' }
        @{ Operation = 'preview'; Preview = $true; Selection = 'an unset'; Group = '' }
        @{ Operation = 'provision'; Preview = $false; Selection = 'an unset'; Group = '' }
    ) {
        $global:pub.UseNativeAzd = $true
        Set-Content "$azdFixture/values" @("AZURE_SUBSCRIPTION_ID=$subscription", "AZURE_TENANT_ID=$tenant", "AZURE_RESOURCE_GROUP=$Group")
        Set-Alias azd $nativeAzd
        { & "$root/scripts/Deploy.ps1" @target -ResourceGroupName 'approved-rg' -PlanOnly:$Preview -SkipValidation -SkipPublish | Out-Null } |
            Should -Throw '*selected azd resource group must match*'
        (Get-Content "$azdFixture/calls") | Should -Be @('env get-values --output json')
    }
    It 'allows the freshly matched explicit resource group before <Operation>' -ForEach @(
        @{ Operation = 'preview'; Preview = $true; Call = 'provision --preview' }
        @{ Operation = 'provision'; Preview = $false; Call = 'provision' }
    ) {
        $global:pub.UseNativeAzd = $true
        Set-Content "$azdFixture/values" @("AZURE_SUBSCRIPTION_ID=$subscription", "AZURE_TENANT_ID=$tenant", 'AZURE_RESOURCE_GROUP=APPROVED-RG')
        Set-Alias azd $nativeAzd
        & "$root/scripts/Deploy.ps1" @target -ResourceGroupName 'approved-rg' -PlanOnly:$Preview -SkipValidation -SkipPublish | Out-Null
        (Get-Content "$azdFixture/calls") | Should -Be @('env get-values --output json', $Call)
    }
    It 'publishes to the implicit resource group created by provisioning' {
        $global:pub.UseNativeAzd = $true
        $selection = @("AZURE_SUBSCRIPTION_ID=$subscription", "AZURE_TENANT_ID=$tenant")
        Set-Content "$azdFixture/values" $selection
        Set-Content "$azdFixture/after-provision" ($selection + 'AZURE_RESOURCE_GROUP=rg')
        Set-Alias azd $nativeAzd
        $result = & "$root/scripts/Deploy.ps1" @target -SkipValidation
        $result.ResourceGroupName | Should -BeExactly 'rg'
        @($global:pub.Writes -match "^deployment group create --subscription $subscription --resource-group rg --name onedeploy-fn-1 ").Count | Should -Be 1
    }
    It 'rejects a changed azd target after provisioning before publication' {
        $global:pub.UseNativeAzd = $true
        Set-Content "$azdFixture/values" @("AZURE_SUBSCRIPTION_ID=$subscription", "AZURE_TENANT_ID=$tenant")
        Set-Content "$azdFixture/after-provision" @('AZURE_SUBSCRIPTION_ID=99999999-9999-4999-8999-999999999999', "AZURE_TENANT_ID=$tenant", 'AZURE_RESOURCE_GROUP=rg')
        Set-Alias azd $nativeAzd
        { & "$root/scripts/Deploy.ps1" @target -SkipValidation | Out-Null } |
            Should -Throw '*selected azd environment must match*'
        $global:pub.Writes | Should -BeNullOrEmpty
    }
    It 'rejects <Fault> with <Selection> smoke resources before any smoke dispatch' -ForEach @(
        foreach ($selection in @('explicit', 'discovered')) {
            foreach ($fault in @('storage ID', 'storage endpoint', 'app ID', 'app endpoint', 'app name', 'app port')) {
                @{ Fault = $fault; Selection = $selection }
            }
        }
    ) {
        $env:WEB_KIND = 'containerapp'
        switch ($Fault) {
            'storage ID' { $global:pub.ResourceMismatch = $true; $global:pub.ResourceMismatchType = 'Microsoft.Storage/storageAccounts' }
            'storage endpoint' { $global:pub.BlobEndpoint = 'https://other.blob.core.windows.net/' }
            'app ID' { $global:pub.ResourceMismatch = $true; $global:pub.ResourceMismatchType = 'Microsoft.App/containerApps' }
            'app endpoint' { $global:pub.Fqdn = 'ca.fixture.azurecontainerapps.io.example.test' }
            'app name' { $global:pub.Fqdn = 'other.fixture.westus.azurecontainerapps.io' }
            'app port' { $global:pub.Fqdn = 'ca.fixture.westus.azurecontainerapps.io:444' }
        }
        $expected = if ($Fault.EndsWith('ID')) { '*resource binding*' } else { '*endpoint*' }
        $names = if ($Selection -eq 'explicit') { @{StorageAccountName='reportstore'; ContainerAppName='ca'} } else { @{} }
        { & "$root/scripts/Test-LiveDeployment.ps1" @target @names -ResourceGroupName rg -AccessToken 'inert-caller-marker' @approvedTarget -ExpectedHostedReportSha256 ('a'*64) -MaxAttempts 1 | Out-Null } |
            Should -Throw $expected
        $global:pub.BlobReads | Should -Be 0
        $global:pub.Writes.Count | Should -Be 0
    }
    It 'does not qualify a public page or redirect as explicit anonymous denial' {
        $path=Join-Path $root 'scripts/Test-LiveDeployment.ps1'
        $ast=[Management.Automation.Language.Parser]::ParseFile($path,[ref]$null,[ref]$null)
        $definition=$ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Test-SmokeAnonymousResponse'}, $false)
        . ([scriptblock]::Create($definition.Extent.Text))
        foreach ($status in 200,302) {
            (Test-SmokeAnonymousResponse $status) | Should -BeFalse
            { Test-SmokeAnonymousResponse $status -RequireDenial } | Should -Throw '*did not explicitly deny*'
        }
        foreach ($status in 401,403) {
            (Test-SmokeAnonymousResponse $status -RequireDenial) | Should -BeTrue
        }
    }
    It 'enforces the live smoke boundary for <Case> with the workflow and Deploy entrypoint' -ForEach @(
        @{ Case='managed hosted anonymous 200'; Web='containerapp'; Skip='false'; Status=200; Location=$null; Throws=$true; Strict=$true }
        @{ Case='managed hosted anonymous challenge'; Web='containerapp'; Skip='false'; Status=401; Location=$null; Throws=$false; Strict=$true }
        @{ Case='managed hosted exact login redirect'; Web='containerapp'; Skip='false'; Status=302; Location='/.auth/login/aad?post_login_redirect_uri=%2F'; Throws=$false; Strict=$true }
        @{ Case='managed hosted cross-origin redirect'; Web='containerapp'; Skip='false'; Status=302; Location='https://other.example.test/.auth/login/aad'; Throws=$true; Strict=$true }
        @{ Case='managed hosted unrelated same-origin redirect'; Web='containerapp'; Skip='false'; Status=302; Location='/elsewhere'; Throws=$true; Strict=$true }
        @{ Case='managed hosted lookalike login path'; Web='containerapp'; Skip='false'; Status=302; Location='/.auth/login/aad-extra'; Throws=$true; Strict=$true }
        @{ Case='externally managed hosted reachability'; Web='containerapp'; Skip='true'; Status=200; Location=$null; Throws=$false; Strict=$false }
        @{ Case='non-hosted smoke'; Web='none'; Skip='false'; Status=200; Location=$null; Throws=$false; Strict=$false }
    ) {
        $env:WEB_KIND=$Web
        $env:SKIP_HOSTED_AUTH_SETUP=$Skip
        $global:pub.SmokeStatus=$Status
        $global:pub.SmokeLocation=$Location
        $smokePath=Join-Path $root 'scripts/Test-LiveDeployment.ps1'
        $original=Get-Content -LiteralPath $smokePath -Raw
        $ast=[Management.Automation.Language.Parser]::ParseInput($original,[ref]$null,[ref]$null)
        $functions=$ast.FindAll({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -in @('Test-SmokeAnonymousResponse','Test-SmokeManagedLoginRedirect')}, $false)
        $fake=@'
param($SubscriptionId,$TenantId,$ResourceGroupName,$AccessToken,[switch]$RequireAnonymousDenial,[switch]$AllowManagedLoginRedirect)
$global:pub.StrictSmoke = [bool]$RequireAnonymousDenial
$global:pub.RedirectSmoke = [bool]$AllowManagedLoginRedirect
'@
        $probe=@'
$matched = $AllowManagedLoginRedirect -and (Test-SmokeManagedLoginRedirect -StatusCode $global:pub.SmokeStatus -Endpoint 'https://ca.fixture.westus.azurecontainerapps.io/' -Location $global:pub.SmokeLocation)
Test-SmokeAnonymousResponse -StatusCode $global:pub.SmokeStatus -RequireDenial:$RequireAnonymousDenial -ManagedLoginRedirect:$matched
'@
        $command=$smokeDeployCommand.Replace('.\scripts\Deploy.ps1', ('& "' + (Join-Path $root 'scripts/Deploy.ps1') + '"')).
            Replace('$env:AZURE_SUBSCRIPTION_ID', "'$subscription'").Replace('$env:AZURE_TENANT_ID', "'$tenant'").
            Replace('$env:AZURE_RESOURCE_GROUP', "'rg'")
        Set-Content -LiteralPath $smokePath -Value (($fake, ($functions.Extent.Text -join "`n"), $probe) -join "`n")
        try {
            $invoke=[scriptblock]::Create("$command -SkipProvision -SkipPublish -SkipValidation")
            if ($Throws) { { & $invoke } | Should -Throw '*did not explicitly deny*' }
            else { & $invoke | Out-Null }
            $global:pub.StrictSmoke | Should -Be $Strict
            $global:pub.RedirectSmoke | Should -Be $Strict
            $global:pub.Writes | Should -BeNullOrEmpty

            if ($Web -eq 'containerapp' -and $Status -eq 200) {
                & "$root/scripts/Deploy.ps1" @target -ResourceGroupName rg -RunSmokeTest -SkipProvision -SkipPublish -SkipValidation | Out-Null
                $global:pub.StrictSmoke | Should -BeFalse
            }
        } finally {
            Set-Content -LiteralPath $smokePath -Value $original -NoNewline
        }
    }
    It 'keeps the verified self-contained smoke route working in inert stubs' {
        $global:pub.AllowBlobRead = $true
        $result = & "$root/scripts/Test-LiveDeployment.ps1" @target -ResourceGroupName rg -MaxAttempts 1
        $result.StorageAccountName | Should -Be 'reportstore'
        $result.TenantId | Should -BeExactly $tenant
        $result.SubscriptionId | Should -BeExactly $subscription
        $result.StorageAccountResourceId | Should -BeExactly "/subscriptions/$subscription/resourceGroups/rg/providers/Microsoft.Storage/storageAccounts/reportstore"
        $global:pub.BlobReads | Should -Be 1
        $global:pub.Writes.Count | Should -Be 0
    }
    It 'keeps raw azd Automation, web, package and auth choices when applying defaults' {
        $global:pub.UseNativeAzd = $true
        $env:COMPUTE_KIND = $env:WEB_KIND = $env:DASHBOARD_PACKAGE_MODE = $null
        Set-Content "$azdFixture/values" @('COMPUTE_KIND=automation','WEB_KIND=none','DASHBOARD_PACKAGE_MODE=selfcontained','SKIP_HOSTED_AUTH_SETUP=true')
        $result = & "$root/scripts/Validate-Environment.ps1" -ApplyDefaults -PersistAzdEnv | Select-Object -Last 1
        $result.ComputeKind | Should -Be 'automation'
        $result.WebKind | Should -Be 'none'
        $result.RequestedPackageMode | Should -Be 'selfcontained'
        $result.SkipHostedAuthSetup | Should -BeTrue
        (Get-Content "$azdFixture/calls") -join ' ' | Should -Not -Match 'env set (COMPUTE_KIND|WEB_KIND|DASHBOARD_PACKAGE_MODE|SKIP_HOSTED_AUTH_SETUP)'
        $plan = & "$root/scripts/Publish-Deployment.ps1" -ResourceGroupName rg -AutomationAccountName aa -StorageAccountName reportstore -PlanOnly
        $plan.ComputeKind | Should -Be 'automation'
        $global:pub.Writes.Count | Should -Be 0
    }
    It 'selects the configured hosted dual package and skips managed auth from raw azd values' {
        $global:pub.UseNativeAzd = $true
        $env:COMPUTE_KIND = $env:WEB_KIND = $env:DASHBOARD_PACKAGE_MODE = $null
        Set-Content "$azdFixture/values" @('COMPUTE_KIND=functionapp','WEB_KIND=containerapp','DASHBOARD_PACKAGE_MODE=dual','SKIP_HOSTED_AUTH_SETUP=true')
        $plan = & "$root/scripts/Publish-Deployment.ps1" @target -ResourceGroupName rg -FunctionAppName fn -ContainerAppName ca -StorageAccountName reportstore -PlanOnly
        $plan.ComputeKind | Should -Be 'functionapp'
        $plan.WebKind | Should -Be 'containerapp'
        $plan.EffectivePackageMode | Should -Be 'dual'
        $plan.SkipAuthSetup | Should -BeTrue
        $global:pub.Writes.Count | Should -Be 0
    }
    It 'rejects the <Helper> template helper before any publication' -ForEach @(
        @{ Helper = 'missing'; Expected = '*template-state helper is missing*' }
        @{ Helper = 'incomplete'; Expected = "*must define 'Get-DashboardTemplatePublishState'*" }
    ) {
        $isolated = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        New-Item $isolated -ItemType Directory | Out-Null
        Copy-Item "$root/scripts", "$root/contracts", "$root/vendor" -Destination $isolated -Recurse
        $source = & "$isolated/scripts/Resolve-UpstreamRepo.ps1"
        # Keep the real extracted archive fixture without re-extracting the file being tested.
        @"
param([string]`$RepositoryUrl, [string]`$Ref, [string]`$RepositoryPath)
[pscustomobject]@{ ResolvedPath = '$($source.ResolvedPath)'; Commit = '$($source.Commit)' }
"@ | Set-Content "$isolated/scripts/Resolve-UpstreamRepo.ps1"
        $helperPath = Join-Path $source.ResolvedPath 'build/private/DashboardTemplatePublishTools.ps1'
        if ($Helper -eq 'missing') {
            Remove-Item -LiteralPath $helperPath
        }
        else {
            Set-Content $helperPath 'function Resolve-DashboardTemplatesPath { throw "Incomplete helper should never run." }'
        }
        { & "$isolated/scripts/Publish-TemplateAssets.ps1" @target -ResourceGroupName rg -StorageAccountName reportstore | Out-Null } |
            Should -Throw $Expected
        $global:pub.Writes.Count | Should -Be 0
    }
    It 'preserves explicit, process-resolved, azd-resolved and process-raw precedence' {
        $global:pub.UseNativeAzd = $true
        Set-Content "$azdFixture/values" @('COMPUTE_KIND=automation','computeKindResolved=automation','webKindResolved=containerapp','DASHBOARD_PACKAGE_MODE=dual')
        $env:computeKindResolved = 'functionapp'
        $env:DASHBOARD_PACKAGE_MODE = 'selfcontained'
        $mode = & "$root/scripts/Get-DeploymentMode.ps1" -ComputeKind automation
        $mode.ComputeKind | Should -Be 'automation'
        $mode.WebKind | Should -Be 'containerapp'
        $mode.RequestedPackageMode | Should -Be 'selfcontained'
        $result = & "$root/scripts/Validate-Environment.ps1" -ApplyDefaults | Select-Object -Last 1
        $result.ComputeKind | Should -Be 'functionapp'
        $result.WebKind | Should -Be 'containerapp'
    }
    It 'requires a successful native read before any persistent default write even with a prior cache' {
        $global:pub.UseNativeAzd = $true
        $env:COMPUTE_KIND = $null
        . "$root/scripts/Common-AzurePublish.ps1"
        Set-Content "$azdFixture/values" 'COMPUTE_KIND=automation'
        (Get-AzdEnvironmentValues -Refresh)['COMPUTE_KIND'] | Should -Be 'automation'
        Set-Content "$azdFixture/failure" 'env get-values'
        { & "$root/scripts/Validate-Environment.ps1" -ApplyDefaults -PersistAzdEnv | Out-Null } |
            Should -Throw '*azd env get-values failed with exit code 29*'
        $env:COMPUTE_KIND | Should -BeNullOrEmpty
        (Get-Content "$azdFixture/calls") | Should -Be @('env get-values', 'env get-values --output json')
    }

    It 'rejects <Kind> azd readback without any persistent default write' -ForEach @(
        @{ Kind = 'empty stdout'; Value = ''; Expected = '*empty stdout*' }
        @{ Kind = 'malformed JSON'; Value = '{"COMPUTE_KIND":'; Expected = '*malformed JSON*' }
        @{ Kind = 'wrong JSON shape'; Value = '[]'; Expected = '*malformed key=value*' }
        @{ Kind = 'mixed key=value and diagnostics'; Value = @('COMPUTE_KIND=automation', 'unexpected diagnostic'); Expected = '*malformed key=value*' }
    ) {
        $global:pub.UseNativeAzd = $true
        $env:COMPUTE_KIND = $null
        Set-Content "$azdFixture/values" -Value $Value
        { & "$root/scripts/Validate-Environment.ps1" -ApplyDefaults -PersistAzdEnv | Out-Null } | Should -Throw $Expected
        $env:COMPUTE_KIND | Should -BeNullOrEmpty
        @(Get-Content "$azdFixture/calls") | Should -Be @('env get-values --output json')
    }

    It 'rejects <Kind> before any persistent default write' -ForEach @(
        @{ Kind = 'duplicate literal JSON names'; Value = '{"COMPUTE_KIND":"functionapp","COMPUTE_KIND":"automation"}' }
        @{ Kind = 'duplicate escaped JSON names'; Value = '{"COMPUTE_KIND":"functionapp","COMPUTE_\u004bIND":"automation"}' }
        @{ Kind = 'duplicate case variant JSON names'; Value = '{"COMPUTE_KIND":"functionapp","compute_kind":"automation"}' }
    ) {
        $global:pub.UseNativeAzd = $true
        $env:COMPUTE_KIND = $null
        Set-Content "$azdFixture/values" -Value $Value
        { & "$root/scripts/Validate-Environment.ps1" -ApplyDefaults -PersistAzdEnv | Out-Null } |
            Should -Throw '*invalid environment entries*'
        $env:COMPUTE_KIND | Should -BeNullOrEmpty
        @(Get-Content "$azdFixture/calls") | Should -Be @('env get-values --output json')
    }

    It 'preserves ISO-formatted JSON strings as environment text' {
        $global:pub.UseNativeAzd = $true
        $timestamp = '2026-12-15T10:30:00Z'
        Set-Content "$azdFixture/values" -Value ('{"PROOF_TIMESTAMP":"' + $timestamp + '"}')
        . "$root/scripts/Common-AzurePublish.ps1"
        (Get-AzdEnvironmentValues -RequireSuccessfulRead)['PROOF_TIMESTAMP'] | Should -BeExactly $timestamp
        @(Get-Content "$azdFixture/calls") | Should -Be @('env get-values --output json')
    }

    It 'rejects structured stderr alone without writing any defaults' {
        $global:pub.UseNativeAzd = $true
        $env:COMPUTE_KIND = $null
        Set-Content "$azdFixture/values" -Value ''
        Set-Content "$azdFixture/stderr" -Value '{}'
        { & "$root/scripts/Validate-Environment.ps1" -ApplyDefaults -PersistAzdEnv | Out-Null } |
            Should -Throw '*empty stdout*'
        $env:COMPUTE_KIND | Should -BeNullOrEmpty
        @(Get-Content "$azdFixture/calls") | Should -Be @('env get-values --output json')
    }

    It 'keeps configured azd stdout when the CLI also emits stderr diagnostics' {
        $global:pub.UseNativeAzd = $true
        $env:COMPUTE_KIND = $null
        Set-Content "$azdFixture/values" -Value '{"COMPUTE_KIND":"automation","WEB_KIND":"none","DASHBOARD_PACKAGE_MODE":"selfcontained"}'
        Set-Content "$azdFixture/stderr" -Value 'fixture diagnostic'
        $result = & "$root/scripts/Validate-Environment.ps1" -ApplyDefaults -PersistAzdEnv | Select-Object -Last 1
        $result.ComputeKind | Should -Be 'automation'
        (Get-Content "$azdFixture/calls") -join ' ' | Should -Not -Match 'env set COMPUTE_KIND'
    }

    It 'persists defaults after a successful empty JSON object readback' {
        $global:pub.UseNativeAzd = $true
        $env:COMPUTE_KIND = $null
        Set-Content "$azdFixture/values" '{}'
        $result = & "$root/scripts/Validate-Environment.ps1" -ApplyDefaults -PersistAzdEnv | Select-Object -Last 1
        $result.ComputeKind | Should -Be 'functionapp'
        (Get-Content "$azdFixture/calls")[0..1] | Should -Be @('env get-values --output json', 'env set COMPUTE_KIND functionapp')
    }

    It 'allows nonpersistent offline defaults without azd' {
        $env:COMPUTE_KIND = $null
        $result = & "$root/scripts/Validate-Environment.ps1" -ApplyDefaults | Select-Object -Last 1
        $result.ComputeKind | Should -Be 'functionapp'
        Test-Path "$azdFixture/calls" | Should -BeFalse
    }

    It 'stops default persistence at a real nonzero azd exit without changing the process selection' {
        $global:pub.UseNativeAzd = $true
        $env:COMPUTE_KIND = $null
        Set-Content "$azdFixture/failure" 'env set COMPUTE_KIND'
        { & "$root/scripts/Validate-Environment.ps1" -ApplyDefaults -PersistAzdEnv | Out-Null } |
            Should -Throw "*Unable to persist azd environment default 'COMPUTE_KIND'*"
        $env:COMPUTE_KIND | Should -BeNullOrEmpty
        (Get-Content "$azdFixture/calls") | Should -Be @('env get-values --output json','env set COMPUTE_KIND functionapp')
    }
    It 'stops smoke on a real az native exit during <Command>' -ForEach @(
        @{ Command = 'account show'; ErrorPattern = '*Enabled*'; Stage = 'account show' }
        @{ Command = 'resource show'; ErrorPattern = '*exit*'; Stage = 'resource show' }
    ) {
        $global:pub.NativeAzFailure = $Stage
        Set-Content "$azdFixture/failure" $Stage
        { & "$root/scripts/Test-LiveDeployment.ps1" @target -ResourceGroupName rg -StorageAccountName reportstore -MaxAttempts 1 | Out-Null } |
            Should -Throw $ErrorPattern
        $global:pub.BlobReads | Should -Be 0
        $global:pub.Writes.Count | Should -Be 0
    }
    It 'stops the actual smoke configure sequence on a native failure at <Failure>' -ForEach @(
        @{ Failure = 'auth login'; Existing = $false; Count = 1 }
        @{ Failure = 'env new'; Existing = $false; Count = 2 }
        @{ Failure = 'env select'; Existing = $true; Count = 2 }
        @{ Failure = 'env set AZURE_SUBSCRIPTION_ID'; Existing = $false; Count = 3 }
        @{ Failure = 'env set AZURE_TENANT_ID'; Existing = $false; Count = 4 }
        @{ Failure = 'env set AZURE_LOCATION'; Existing = $false; Count = 5 }
        @{ Failure = 'env set AZURE_RESOURCE_GROUP'; Existing = $false; Count = 6 }
    ) {
        Set-Content "$azdFixture/failure" $Failure
        $workflowRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        New-Item $workflowRoot -ItemType Directory | Out-Null
        if ($Existing) {
            New-Item "$workflowRoot/.azure/smoke" -ItemType Directory -Force | Out-Null
            New-Item "$workflowRoot/.azure/smoke/.env" -ItemType File | Out-Null
        }
        Set-Alias azd $nativeAzd
        Push-Location $workflowRoot
        try {
            { & $smokeConfigure } | Should -Throw
        }
        finally {
            Pop-Location
        }
        $calls = @(Get-Content "$azdFixture/calls")
        $calls.Count | Should -Be $Count
        $calls[-1] | Should -BeLike "$Failure*"
    }
    It 'selects an existing smoke environment and writes both selectors on success' {
        $workflowRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        New-Item "$workflowRoot/.azure/smoke" -ItemType Directory -Force | Out-Null
        New-Item "$workflowRoot/.azure/smoke/.env" -ItemType File | Out-Null
        Set-Alias azd $nativeAzd
        Push-Location $workflowRoot
        try {
            & $smokeConfigure
        }
        finally {
            Pop-Location
        }
        $calls = @(Get-Content "$azdFixture/calls")
        $calls.Count | Should -Be 6
        $calls[1..3] | Should -Be @('env select smoke', 'env set AZURE_SUBSCRIPTION_ID fixture-value', 'env set AZURE_TENANT_ID fixture-value')
    }
    It 'keys caches by resource subscription and tenant and revalidates each cache hit' {
        . "$root/scripts/Common-AzurePublish.ps1"
        Initialize-PublishTarget @target
        $uri="https://management.azure.com/subscriptions/$subscription/resourceGroups/rg"
        Get-AzAccessToken -Url $uri | Out-Null
        $first=$global:pub.TokenRequests.Count
        Get-AzAccessToken -Url $uri | Out-Null
        $global:pub.TokenRequests.Count | Should -Be ($first+1) # fresh guard token only
        $global:pub.Subscription='44444444-4444-4444-8444-444444444444'
        $global:pub.ArmSubscription=$global:pub.Subscription
        Initialize-PublishTarget -SubscriptionId $global:pub.Subscription -TenantId $tenant
        $before=$global:pub.TokenRequests.Count
        Get-AzAccessToken -Url "https://management.azure.com/subscriptions/$($global:pub.Subscription)/resourceGroups/rg" | Out-Null
        $global:pub.TokenRequests.Count | Should -Be ($before+2)
        $global:pub.State='Disabled'
        {Get-AzAccessToken -Url "https://management.azure.com/subscriptions/$($global:pub.Subscription)/resourceGroups/rg"} | Should -Throw '*Enabled*'
    }
    Context 'Hosted report evidence' -Tag HostedReport {
        BeforeAll {
            function Compress-Example([string]$Json) {
                $buffer = [IO.MemoryStream]::new()
                $gzip = [IO.Compression.GZipStream]::new($buffer, [IO.Compression.CompressionMode]::Compress)
                $gzip.Write([Text.Encoding]::UTF8.GetBytes($Json))
                $gzip.Dispose()
                return ,$buffer.ToArray()
            }
            function Get-ExampleHash([byte[]]$Bytes) {
                [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($Bytes))
            }

            $script:origin = 'https://ca.fixture.westus.azurecontainerapps.io'
            $script:approved = Join-Path $TestDrive 'approved'
            $script:dashboard = 'VulnerabilityDashboard.Hosted.html'
            $script:assets = 'VulnerabilityDashboard.Hosted.assets'
            $script:payload = '{"vulnsFormat":"columns-v1","vulns":{"d":[0,0],"c":[0,1],"s":[0,0],"v":[0,0],"f":[0,0],"l":[0,0],"ua":[0,0],"u":[0,0],"dp":[[],[]],"rp":[[],[]]},"lookups":{"devices":[{"id":"synthetic-device"}],"cves":["a","b"]}}'
            $bytes = Compress-Example $payload
            $script:hash = Get-ExampleHash $bytes
            $script:summary = '{"version":1,"meta":{"payloadSha256":"HASH","vulnCount":2,"deviceCount":1,"cveCount":2},"filterCatalog":{"devices":[{}]}}'.Replace('HASH',$hash)
            $script:sidecar = '{"Version":"dashboard-validation-sidecar-v1","DashboardPayloadMatchesNormalizedPayload":true,"PayloadSha256":"HASH","DashboardPayloadSha256":"HASH","PayloadRowCount":2,"DashboardPayloadRowCount":2,"DeviceCount":1,"CveCount":2}'.Replace('HASH',$hash)
            $html = @'
<main id="dashboardMain"></main>
<link rel="stylesheet" href="VulnerabilityDashboard.Hosted.assets/runtime/dashboard.css">
<script src="VulnerabilityDashboard.Hosted.assets/runtime/pako.js"></script>
<script id="dashboardConfig" type="application/json">
{"deliveryMode":"split-assets","hostedAssetLayout":"grouped-v1","payloadSummaryUrl":"VulnerabilityDashboard.Hosted.assets/data/summary.json","payloadUrl":"VulnerabilityDashboard.Hosted.assets/data/payload.json.gz","chartJsUrl":"VulnerabilityDashboard.Hosted.assets/vendor/chart.js"}
</script>
<script src="VulnerabilityDashboard.Hosted.assets/runtime/dashboard.js"></script>
'@
            $script:example = @{ '/' = [Text.Encoding]::UTF8.GetBytes($html) }
            foreach ($file in 'runtime/dashboard.css','runtime/dashboard.js','runtime/pako.js','vendor/chart.js','data/summary.json','data/payload.json.gz') {
                $relative = "$assets/$file"
                $content = if ($file -eq 'data/summary.json') { $summary } else { 'synthetic' }
                $example["/$relative"] = [Text.Encoding]::UTF8.GetBytes($content)
                New-Item -ItemType Directory -Force (Split-Path "$approved/$relative") | Out-Null
            }
            $example["/$assets/data/payload.json.gz"] = $bytes
            foreach ($route in $example.Keys) {
                $file = if ($route -eq '/') { $dashboard } else { $route.TrimStart('/') }
                [IO.File]::WriteAllBytes("$approved/$file", $example[$route])
            }
            [IO.File]::WriteAllText("$approved/$dashboard.validation.json", $sidecar)
            $script:expected = @{}
            foreach ($kind in 'functionapp','automation') {
                $expected[$kind] = & "$root/scripts/Get-HostedReportFingerprint.ps1" -Directory $approved -Origin $origin -ComputeKind $kind
            }

            # Replace only the HTTP send in a private test copy. Existing publisher fixtures handle ARM and blob HEAD.
            $source = Get-Content "$root/scripts/Test-LiveDeployment.ps1" -Raw
            $send = '$response = $client.SendAsync($request, [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $deadline.Token).GetAwaiter().GetResult()'
            $source.Split($send).Count | Should -Be 2
            $fake = @'
$probe = $global:pub.Probe
$probe.Calls.Add($request.RequestUri.AbsoluteUri)
$request.Method.Method | Should -BeExactly 'GET'
$handler.AllowAutoRedirect | Should -BeFalse
$handler.UseCookies | Should -BeFalse
$deadline.Token.CanBeCanceled | Should -BeTrue
[string]$request.Headers.Authorization | Should -BeExactly $probe.Header
if ($probe.Timeout) { $deadline.Cancel(); throw 'synthetic-device' }
$status = if ($probe.Overrides.ContainsKey($route)) { $probe.Overrides[$route] }
    elseif ($path) { $probe.AssetStatus } else { $probe.Status }
if ($probe.ChangeAfter -eq $probe.Calls.Count) {
    if ($probe.ChangeId) {
        $global:pub.ResourceMismatch = $true
        $global:pub.ResourceMismatchType = 'Microsoft.App/containerApps'
    } else { $global:pub.Fqdn = 'ca.changed.westus.azurecontainerapps.io' }
}
$response = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]$status)
$response.Content = [Net.Http.ByteArrayContent]::new($probe.Files[$route])
if ($probe.Location) { $response.Headers.Location = [uri]$probe.Location }
'@
            $script:smoke = "$root/scripts/Test-FixtureSmoke.ps1"
            Set-Content $smoke $source.Replace($send, $fake) -NoNewline
        }

        BeforeEach {
            $env:WEB_KIND = 'containerapp'
            $global:pub.AllowBlobRead = $true
            $global:pub.Probe = @{
                Calls = [Collections.Generic.List[string]]::new()
                Files = $example.Clone()
                Header = 'Bearer synthetic-marker'
                Status = 200
                AssetStatus = 200
                Overrides = @{}
                ChangeAfter = -1
                ChangeId = $false
                Timeout = $false
                Location = $null
            }
            $script:options = @{ ResourceGroupName='rg'; StorageAccountName='reportstore'; ContainerAppName='ca'; MaxAttempts=1; DelaySeconds=0 }
        }

        Context 'Deploy smoke preflight' -Tag DeploySmokePreflight {
            BeforeEach {
                $global:pub.UseNativeAzd = $true
                $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
                $global:pub.PublishCalls = 0
                $global:pub.ValidationCalls = 0
                Set-Content "$azdFixture/values" @("AZURE_SUBSCRIPTION_ID=$subscription", "AZURE_TENANT_ID=$tenant", 'AZURE_RESOURCE_GROUP=rg')
                foreach ($name in 'Validate-Repository','Publish-Deployment','Test-LiveDeployment') {
                    Copy-Item "$root/scripts/$name.ps1" "$root/scripts/$name.preflight" -Force
                }
                # Leave all Deploy stages enabled. Record entry into validation and publication.
                Set-Content "$root/scripts/Validate-Repository.ps1" '$global:pub.ValidationCalls++'
                Set-Content "$root/scripts/Publish-Deployment.ps1" '$global:pub.PublishCalls++'
                Copy-Item $smoke "$root/scripts/Test-LiveDeployment.ps1" -Force
            }
            AfterEach {
                foreach ($name in 'Validate-Repository','Publish-Deployment','Test-LiveDeployment') {
                    Move-Item "$root/scripts/$name.preflight" "$root/scripts/$name.ps1" -Force
                }
            }

            It 'wires both audience inputs to the workflow check and deployment with no fallback' {
                foreach ($step in 'Validate managed viewer selection','Deploy and smoke test') {
                    $body=[regex]::Match($workflowText, "(?ms)^      - name: $step.*?(?=^      - |\z)").Value
                    $body | Should -Match ([regex]::Escape('HOSTED_AUTH_SECURITY_GROUP: ${{ secrets.HOSTED_AUTH_SECURITY_GROUP }}'))
                    $body | Should -Match ([regex]::Escape('HOSTED_AUTH_ALLOW_TENANT_WIDE: ${{ vars.HOSTED_AUTH_ALLOW_TENANT_WIDE }}'))
                }
                $env:HOSTED_AUTH_ALLOW_TENANT_WIDE=$null
                Push-Location $root
                try { { & $workflowAudience } | Should -Throw '*Select a managed viewer group*' } finally { Pop-Location }
                $global:pub.Writes.Count | Should -Be 0
            }
            It 'stops <Case> before provision, publish or any writes' -ForEach @(
                @{Case='workflow default'}, @{Case='plain'}, @{Case='provision only'}, @{Case='skip provision'},
                @{Case='stale output'}, @{Case='conflict'}, @{Case='invalid approval'}, @{Case='automation'}
            ) {
                Set-Alias azd $nativeAzd
                $env:HOSTED_AUTH_ALLOW_TENANT_WIDE=$null
                $env:WEB_KIND=$null
                $flags=@{ResourceGroupName='rg'}
                $failure='*Select a managed viewer group*'
                switch ($Case) {
                    'provision only' { $flags.SkipPublish=$true }
                    'skip provision' { $flags.SkipProvision=$true }
                    'stale output' { Add-Content "$azdFixture/values" 'webKindResolved=none' }
                    'automation' { $env:COMPUTE_KIND='automation'; $env:DASHBOARD_PACKAGE_MODE='dual' }
                    'conflict' {
                        $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='true'
                        Add-Content "$azdFixture/values" 'HOSTED_AUTH_SECURITY_GROUP=Fixture Viewers'
                        $failure='*Ambiguous managed viewer policy*'
                    }
                    'invalid approval' {
                        $env:HOSTED_AUTH_ALLOW_TENANT_WIDE='yes'
                        $failure='*Ambiguous managed viewer policy*'
                    }
                }
                if ($Case -eq 'workflow default') {
                    { & $workflowDeploy } | Should -Throw $failure
                } else {
                    { & "$root/scripts/Deploy.ps1" @target @flags } | Should -Throw $failure
                }
                @(Get-Content "$azdFixture/calls" | Where-Object { $_ -notlike 'env get-values*' }).Count | Should -Be 0
                $global:pub.PublishCalls | Should -Be 0
                $global:pub.Probe.Calls.Count | Should -Be 0
                $global:pub.Writes.Count | Should -Be 0
            }
            It 'checks managed audience before <Hook> persists defaults' -ForEach @(
                @{Hook='preprovision'}, @{Hook='predeploy'}
            ) {
                $env:HOSTED_AUTH_ALLOW_TENANT_WIDE=$null
                if ($Hook -eq 'preprovision') { Add-Content "$azdFixture/values" 'webKindResolved=none' }
                { & "$root/scripts/Validate-Environment.ps1" -ApplyDefaults -PersistAzdEnv -CommandName $Hook } |
                    Should -Throw '*Select a managed viewer group*'
                @(Get-Content "$azdFixture/calls" | Where-Object { $_ -notlike 'env get-values*' }).Count | Should -Be 0
                $global:pub.Writes.Count | Should -Be 0
                $global:pub.Cli.Count | Should -Be 0
            }
            It 'allows a hosted <Hook> with <Choice> and no other audience input' -ForEach @(
                @{Hook='preprovision';Choice='group'}, @{Hook='preprovision';Choice='external'},
                @{Hook='predeploy';Choice='tenant'}, @{Hook='predeploy';Choice='external'}
            ) {
                $env:HOSTED_AUTH_ALLOW_TENANT_WIDE=$null
                $choiceSetting = switch ($Choice) {
                    group { 'HOSTED_AUTH_SECURITY_GROUP=Fixture Viewers' }
                    external { 'SKIP_HOSTED_AUTH_SETUP=true' }
                    tenant { 'HOSTED_AUTH_ALLOW_TENANT_WIDE=true' }
                }
                Add-Content "$azdFixture/values" @($choiceSetting, "DEPLOYER_PRINCIPAL_ID=$subscription")
                $result=& "$root/scripts/Validate-Environment.ps1" -CommandName $Hook | Select-Object -Last 1
                $result.SkipHostedAuthSetup | Should -Be ($Choice -eq 'external')
                $global:pub.Writes.Count | Should -Be 0
            }
            It 'stops an audience change at <Stage> without the next action' -ForEach @(
                @{Stage='provision'}, @{Stage='publish'}
            ) {
                Set-Alias azd $nativeAzd
                $env:HOSTED_AUTH_ALLOW_TENANT_WIDE=$null
                $scope=Get-Content "$azdFixture/values"
                Add-Content "$azdFixture/values" 'HOSTED_AUTH_SECURITY_GROUP=Fixture Viewers'
                Set-Content "$azdFixture/after-provision" ($scope + 'HOSTED_AUTH_ALLOW_TENANT_WIDE=true')
                if ($Stage -eq 'provision') {
                    Add-Content "$root/scripts/Validate-Repository.ps1" 'Copy-Item "$env:ASTRA_AZD_FIXTURE/after-provision" "$env:ASTRA_AZD_FIXTURE/values" -Force'
                }
                { & "$root/scripts/Deploy.ps1" @target -ResourceGroupName rg } | Should -Throw '*policy changed*'
                @(Get-Content "$azdFixture/calls" | Where-Object { $_ -eq 'provision' }).Count | Should -Be ([int]($Stage -eq 'publish'))
                $global:pub.PublishCalls | Should -Be 0
                $global:pub.Writes.Count | Should -Be 0
            }
            It 'runs the actual workflow command through managed <Scope> publication' -ForEach @(
                @{Scope='TenantWide'}, @{Scope='SecurityGroupRestricted'}
            ) {
                Set-Alias azd $nativeAzd
                $env:WEB_KIND=$null
                if ($Scope -eq 'SecurityGroupRestricted') {
                    $env:HOSTED_AUTH_ALLOW_TENANT_WIDE=$null
                    $env:HOSTED_AUTH_SECURITY_GROUP=$global:pub.Auth.Group.id
                    $global:pub.Auth.Sp.appRoleAssignmentRequired=$true
                }
                $global:pub.Probe.Header=''
                $global:pub.Probe.Status=401
                Copy-Item "$root/scripts/Publish-Deployment.preflight" "$root/scripts/Publish-Deployment.ps1" -Force
                $publisher="$root/scripts/Publish-HostedSurface.ps1"
                $original=Get-Content $publisher -Raw
                $send='$response = $client.Send($request)'
                $original.Split($send).Count | Should -Be 2
                try {
                    Set-Content $publisher $original.Replace($send,'$response = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::Unauthorized)') -NoNewline
                    Push-Location $root
                    try { & $workflowAudience | Should -BeNullOrEmpty } finally { Pop-Location }
                    $outputs=@(& $workflowDeploy)
                    $published=$outputs | Where-Object { $_.PSObject.Properties['HostedSurfacePublish'] }
                    $published.HostedSurfacePublish.HostedAuthAccessScope | Should -BeExactly $Scope
                    $global:pub.Auth.Applied | Should -BeTrue
                    $global:pub.Probe.Calls.Count | Should -Be 1
                    @(Get-Content "$azdFixture/calls" | Where-Object { $_ -eq 'provision' }).Count | Should -Be 1
                } finally { Set-Content $publisher $original -NoNewline }
            }
            It 'checks all seven <Kind> <Scenario> routes through Deploy' -ForEach @(
                foreach ($kind in 'functionapp','automation') {
                    foreach ($scenario in 'Anonymous','DeniedViewer') { @{Kind=$kind;Scenario=$scenario} }
                }
            ) {
                Set-Alias azd $nativeAzd
                $env:COMPUTE_KIND=$Kind
                $env:DASHBOARD_PACKAGE_MODE=if ($Kind -eq 'automation') { 'dual' } else { 'hosted' }
                $probe=$global:pub.Probe
                $probe.Status=403
                $probe.AssetStatus=403
                $flags=@{SweepHostedProtection=$true}
                if ($Scenario -eq 'Anonymous') {
                    $flags.RequireManagedHostedAuth=$true
                    $probe.Header=''
                    $probe.Location='/.auth/login/aad?private=synthetic-marker'
                    $probe.Overrides["/$assets/data/payload.json.gz"]=302
                } else {
                    $flags+=$approvedTarget
                    $flags.ExpectedHostedOrigin+='/'
                    $flags.AccessToken='synthetic-marker'
                    $flags.ViewerScenario='DeniedViewer'
                }
                $result=& "$root/scripts/Deploy.ps1" @target @flags -ResourceGroupName rg -RunSmokeTest -SkipProvision -SkipPublish
                $obs=$result.HostedObservation
                $obs.ProtectionSweepPassed | Should -BeTrue
                $obs.ReportVerified | Should -BeFalse
                $obs.Scenario | Should -BeExactly $Scenario
                $obs.RouteChecks.Count | Should -Be 7
                $probe.Calls.Count | Should -Be 7
                foreach ($route in $example.Keys) {
                    $probe.Calls | Should -Contain "$origin$route"
                    $obs.RouteChecks.Route | Should -Contain $route
                }
                $obs.RouteChecks[-1].Reason | Should -BeExactly $(if ($Scenario -eq 'Anonymous') { 'ManagedLoginRedirect' } else { 'Forbidden' })
                $result.AnonymousLoginRedirect | Should -BeFalse
                $result.AnonymousAccessDenied | Should -Be ($Scenario -eq 'Anonymous')
                ($obs | ConvertTo-Json -Depth 5) | Should -Not -Match 'synthetic-|https://|private|subscriptions'
                $global:pub.PublishCalls | Should -Be 0
                $global:pub.Writes.Count | Should -Be 0
            }

            It 'stops <Fault> before deployment or smoke' -ForEach @(
                @{Fault='missing ID'}, @{Fault='missing origin'}, @{Fault='wrong group'}, @{Fault='wrong subscription'},
                @{Fault='sweep allowed'}, @{Fault='sweep wrong audience'}, @{Fault='sweep self-contained'},
                @{Fault='sweep non-hosted'}, @{Fault='denied with report hash'}
            ) {
                Set-Alias azd $nativeAzd
                $flags=$approvedTarget.Clone()
                $flags.AccessToken='synthetic-marker'
                $flags.ViewerScenario='DeniedViewer'
                switch ($Fault) {
                    'missing ID' { $flags.Remove('ExpectedContainerAppResourceId') }
                    'missing origin' { $flags.Remove('ExpectedHostedOrigin') }
                    'wrong group' { $flags.ExpectedContainerAppResourceId=$flags.ExpectedContainerAppResourceId.Replace('/rg/','/other/') }
                    'wrong subscription' { $flags.ExpectedContainerAppResourceId=$flags.ExpectedContainerAppResourceId.Replace($subscription,$tenant) }
                    'sweep allowed' { $flags.SweepHostedProtection=$true; $flags.ViewerScenario='AllowedViewer' }
                    'sweep wrong audience' { $flags.SweepHostedProtection=$true; $flags.ViewerScenario='WrongAudience' }
                    'sweep self-contained' { $flags=@{SweepHostedProtection=$true}; $env:DASHBOARD_PACKAGE_MODE='selfcontained' }
                    'sweep non-hosted' { $flags=@{SweepHostedProtection=$true}; $env:WEB_KIND='none' }
                    'denied with report hash' { $flags.ExpectedHostedReportSha256=$expected.functionapp.ReportSha256 }
                }
                $message=if ($Fault -like 'sweep*') { '*protection sweep*' } elseif ($Fault -eq 'denied with report hash') { '*Only an allowed viewer*' } else { '*approved*' }
                { & "$root/scripts/Deploy.ps1" @target @flags -ResourceGroupName rg -RunSmokeTest } | Should -Throw $message
                @(Get-Content "$azdFixture/calls" | Where-Object { $_ -eq 'provision' }).Count | Should -Be 0
                $global:pub.PublishCalls | Should -Be 0
                $global:pub.ValidationCalls | Should -Be 0
                $global:pub.Probe.Calls.Count | Should -Be 0
                $global:pub.Writes.Count | Should -Be 0
            }

            It 'rejects managed denial plus bearer before any action for <Kind> <Mode> skipProvision=<Skip>' -ForEach @(
                @{ Kind='functionapp'; Mode='auto'; Skip=$false; Auth='false' }
                @{ Kind='automation'; Mode='auto'; Skip=$false; Auth=$null }
                @{ Kind='automation'; Mode='dual'; Skip=$true; Auth='off' }
                @{ Kind='functionapp'; Mode='selfcontained'; Skip=$true; Auth='false' }
            ) {
                Set-Alias azd $nativeAzd
                $env:COMPUTE_KIND = $Kind
                $env:DASHBOARD_PACKAGE_MODE = $Mode
                $env:SKIP_HOSTED_AUTH_SETUP = $Auth
                $viewer = @{ AccessToken='synthetic-marker' }
                if ($Mode -ne 'selfcontained') { $viewer.ExpectedHostedReportSha256 = $expected[$Kind].ReportSha256 }
                { & "$root/scripts/Deploy.ps1" @target @viewer -ResourceGroupName rg -RunSmokeTest -RequireManagedHostedAuth -SkipProvision:$Skip } |
                    Should -Throw '*Anonymous denial cannot be tested with a bearer*'
                @(Get-Content "$azdFixture/calls" -ErrorAction SilentlyContinue | Where-Object { $_ -notlike 'env get-values*' }).Count | Should -Be 0
                $global:pub.ValidationCalls | Should -Be 0
                $global:pub.PublishCalls | Should -Be 0
                $global:pub.Cli.Count | Should -Be 0
                $global:pub.BlobReads | Should -Be 0
                $global:pub.Probe.Calls.Count | Should -Be 0
                $global:pub.Writes.Count | Should -Be 0
            }

            It 'uses fresh hosted outputs for <Kind> <Mode> <Case>' -ForEach @(
                foreach ($kind in 'functionapp','automation') {
                    foreach ($case in 'public','challenge','redirect','viewer','external viewer','incompatible') {
                        @{ Kind=$kind; Mode=$(if ($kind -eq 'automation') { 'dual' } else { 'auto' }); Case=$case }
                    }
                }
            ) {
                Set-Alias azd $nativeAzd
                $env:COMPUTE_KIND = $Kind
                $env:DASHBOARD_PACKAGE_MODE = $Mode
                $env:SKIP_HOSTED_AUTH_SETUP = [string]($Case -eq 'external viewer')
                $scope = Get-Content "$azdFixture/values"
                $package = if ($Mode -eq 'auto') { 'hosted' } else { 'dual' }
                Set-Content "$azdFixture/values" ($scope + 'webKindResolved=none' + 'dashboardPackageModeResolved=selfcontained')
                Set-Content "$azdFixture/after-provision" ($scope + "computeKindResolved=$Kind" + 'webKindResolved=containerapp' + "dashboardPackageModeResolved=$package")
                $flags = @{ RequireManagedHostedAuth=($Case -ne 'viewer') }
                $probe = $global:pub.Probe
                $viewer = $Case -in 'viewer','external viewer','incompatible'
                if ($viewer) {
                    $flags += $approvedTarget
                    $flags.AccessToken = 'synthetic-marker'
                    $flags.ExpectedHostedReportSha256 = $expected[$Kind].ReportSha256
                } else {
                    $probe.Header = ''
                    if ($Case -eq 'challenge') { $probe.Status = 401 }
                    if ($Case -eq 'redirect') { $probe.Status = 302; $probe.Location = '/.auth/login/aad' }
                }
                $run = { & "$root/scripts/Deploy.ps1" @target @flags -ResourceGroupName rg -RunSmokeTest }
                if ($Case -eq 'incompatible') {
                    $run | Should -Throw '*Anonymous denial cannot be tested with a bearer*'
                    @(Get-Content "$azdFixture/calls" | Where-Object { $_ -eq 'provision' }).Count | Should -Be 0
                    $global:pub.ValidationCalls | Should -Be 0
                    $global:pub.PublishCalls | Should -Be 0
                    $global:pub.Cli.Count | Should -Be 0
                    $probe.Calls.Count | Should -Be 0
                    return
                }
                if ($Case -eq 'public') {
                    $failure = $run | Should -Throw '*UnexpectedStatus*' -PassThru
                    $observation = $failure.Exception.Data['HostedObservation']
                    $observation.HttpStatusCode | Should -Be 200
                    $observation.Reason | Should -BeExactly 'UnexpectedStatus'
                } else {
                    $observation = (& $run).HostedObservation
                    $reason = if ($viewer) { 'ReportMatched' } elseif ($Case -eq 'redirect') { 'ManagedLoginRedirect' } else { 'AnonymousDenied' }
                    $observation.Reason | Should -BeExactly $reason
                }
                $observation.ComputeKind | Should -BeExactly $Kind
                $observation.ReportVerified | Should -Be $viewer
                $probe.Calls.Count | Should -Be $(if ($viewer) { 7 } else { 1 })
                $global:pub.PublishCalls | Should -Be 1
                @(Get-Content "$azdFixture/calls" | Where-Object { $_ -eq 'provision' }).Count | Should -Be 1
            }

            It 'stops before <Stage> when <Setting> changes' -ForEach @(
                foreach ($stage in 'publish','smoke') {
                    foreach ($setting in 'webKindResolved=none','computeKindResolved=automation','dashboardPackageModeResolved=selfcontained','SKIP_HOSTED_AUTH_SETUP=true') {
                        @{ Stage=$stage; Setting=$setting }
                    }
                }
            ) {
                Set-Alias azd $nativeAzd
                $scope = Get-Content "$azdFixture/values"
                $global:pub.Probe.Header = ''
                $global:pub.Probe.Status = 401
                if ($Stage -eq 'publish') {
                    Set-Content "$azdFixture/after-provision" ($scope + $Setting)
                } else {
                    Set-Content "$azdFixture/after-publish" ($scope + $Setting)
                    Add-Content "$root/scripts/Publish-Deployment.ps1" 'Copy-Item "$env:ASTRA_AZD_FIXTURE/after-publish" "$env:ASTRA_AZD_FIXTURE/values" -Force'
                }
                { & "$root/scripts/Deploy.ps1" @target -ResourceGroupName rg -RunSmokeTest -RequireManagedHostedAuth } |
                    Should -Throw '*smoke policy*'
                $global:pub.PublishCalls | Should -Be $(if ($Stage -eq 'publish') { 0 } else { 1 })
                $global:pub.BlobReads | Should -Be 0
                $global:pub.Probe.Calls.Count | Should -Be 0
            }

            It 'uses raw azd inputs when changing from hosted to non-hosted' {
                Set-Alias azd $nativeAzd
                $env:WEB_KIND = $null
                $scope = (Get-Content "$azdFixture/values") + 'WEB_KIND=none'
                Set-Content "$azdFixture/values" ($scope + 'webKindResolved=containerapp' + 'dashboardPackageModeResolved=hosted')
                Set-Content "$azdFixture/after-provision" ($scope + 'webKindResolved=none' + 'dashboardPackageModeResolved=selfcontained')
                $result = & "$root/scripts/Deploy.ps1" @target -ResourceGroupName rg -RunSmokeTest -RequireManagedHostedAuth
                $result.DashboardBlobName | Should -BeExactly 'VulnerabilityDashboard.html'
                $global:pub.PublishCalls | Should -Be 1
                $global:pub.Probe.Calls.Count | Should -Be 0
            }

            It 'rejects a stale process override of the applied <Setting>' -ForEach @(
                @{ Setting='webKindResolved'; ProcessValue='containerapp'; Applied='none' }
                @{ Setting='SKIP_HOSTED_AUTH_SETUP'; ProcessValue='true'; Applied='false' }
            ) {
                Set-Alias azd $nativeAzd
                [Environment]::SetEnvironmentVariable($Setting, $ProcessValue)
                $scope = Get-Content "$azdFixture/values"
                Set-Content "$azdFixture/after-provision" ($scope + "$Setting=$Applied")
                { & "$root/scripts/Deploy.ps1" @target -ResourceGroupName rg -RunSmokeTest -RequireManagedHostedAuth } |
                    Should -Throw '*Conflicting process and azd*'
                $global:pub.PublishCalls | Should -Be 0
                $global:pub.Probe.Calls.Count | Should -Be 0
            }

            It 'fails on unreadable post-provision output before publishing' {
                Set-Alias azd $nativeAzd
                Set-Content "$azdFixture/after-provision" '{invalid'
                { & "$root/scripts/Deploy.ps1" @target -ResourceGroupName rg -RunSmokeTest -RequireManagedHostedAuth } |
                    Should -Throw '*malformed JSON*'
                $global:pub.PublishCalls | Should -Be 0
                $global:pub.Probe.Calls.Count | Should -Be 0
            }

            It 'uses current resolved hosted policy when provisioning is skipped' {
                Set-Alias azd $nativeAzd
                $env:WEB_KIND = 'none'
                Add-Content "$azdFixture/values" @('webKindResolved=containerapp','dashboardPackageModeResolved=hosted')
                $global:pub.Probe.Header = ''
                { & "$root/scripts/Deploy.ps1" @target -ResourceGroupName rg -RunSmokeTest -RequireManagedHostedAuth -SkipProvision } |
                    Should -Throw '*UnexpectedStatus*'
                $global:pub.PublishCalls | Should -Be 1
                $global:pub.Probe.Calls.Count | Should -Be 1
            }

            It 'preserves <Case> through normal Deploy' -ForEach @(
                @{ Case='managed anonymous'; Managed=$true; External=$false; Viewer=$false }
                @{ Case='separate viewer'; Managed=$false; External=$false; Viewer=$true }
                @{ Case='externally managed viewer'; Managed=$true; External=$true; Viewer=$true }
            ) {
                Set-Alias azd $nativeAzd
                if ($External) { $env:HOSTED_AUTH_ALLOW_TENANT_WIDE=$null }
                $env:SKIP_HOSTED_AUTH_SETUP = [string]$External
                $flags = @{ RequireManagedHostedAuth=$Managed }
                if ($Viewer) {
                    $flags += $approvedTarget
                    $flags.AccessToken = 'synthetic-marker'
                    $flags.ExpectedHostedReportSha256 = $expected.functionapp.ReportSha256
                } else {
                    $global:pub.Probe.Header = ''
                    $global:pub.Probe.Status = 401
                }
                $result = & "$root/scripts/Deploy.ps1" @target @flags -ResourceGroupName rg -RunSmokeTest
                @(Get-Content "$azdFixture/calls" | Where-Object { $_ -eq 'provision' }).Count | Should -Be 1
                $global:pub.ValidationCalls | Should -Be 1
                $global:pub.PublishCalls | Should -Be 1
                $result.HostedObservation.ReportVerified | Should -Be $Viewer
                $result.AnonymousAccessDenied | Should -Be (-not $Viewer)
                $result.HostedObservation.Reason | Should -BeExactly $(if ($Viewer) { 'ReportMatched' } else { 'AnonymousDenied' })
            }
        }

        It 'sends nothing for <ViewerKind> with <Fault> even when discovery is stable' -ForEach @(
            foreach ($viewerKind in 'AllowedViewer','DeniedViewer','WrongAudience','SelfContained') {
                foreach ($fault in 'missing origin','missing ID','unapproved ingress','different app','different group','different subscription','wrong discovered ID') {
                    @{ViewerKind=$viewerKind; Fault=$fault}
                }
            }
        ) {
            $argsForViewer = $approvedTarget.Clone()
            if ($ViewerKind -eq 'SelfContained') { $env:DASHBOARD_PACKAGE_MODE='selfcontained' }
            else { $argsForViewer.ViewerScenario=$ViewerKind }
            if ($ViewerKind -eq 'AllowedViewer') { $argsForViewer.ExpectedHostedReportSha256=$expected.functionapp.ReportSha256 }
            $id = $argsForViewer.ExpectedContainerAppResourceId
            $message = '*approved*'
            switch ($Fault) {
                'missing origin' { $argsForViewer.Remove('ExpectedHostedOrigin') }
                'missing ID' { $argsForViewer.Remove('ExpectedContainerAppResourceId') }
                'unapproved ingress' { $global:pub.Fqdn='ca.other.westus.azurecontainerapps.io' }
                'different app' {
                    $argsForViewer.ExpectedHostedOrigin='https://other.fixture.westus.azurecontainerapps.io'
                    $argsForViewer.ExpectedContainerAppResourceId=$id.Replace('/ca','/other')
                }
                'different group' { $argsForViewer.ExpectedContainerAppResourceId=$id.Replace('/rg/','/other/') }
                'different subscription' { $argsForViewer.ExpectedContainerAppResourceId=$id.Replace($subscription,$tenant) }
                'wrong discovered ID' {
                    $global:pub.ResourceMismatch=$true
                    $global:pub.ResourceMismatchType='Microsoft.App/containerApps'
                    $message='*resource binding*'
                }
            }
            $options.Remove('ContainerAppName')
            { & $smoke @target @options @argsForViewer -AccessToken synthetic-marker } | Should -Throw $message
            $global:pub.Probe.Calls.Count | Should -Be 0
            $global:pub.BlobReads | Should -Be 0
            $global:pub.Writes.Count | Should -Be 0
        }

        It 'rejects noncanonical <Part> <Suffix> without a request' -ForEach @(
            foreach ($suffix in ':443','/extra','?query','#fragment','//','@other.fixture.azurecontainerapps.io',"/../") {
                @{Part='origin';Suffix=$suffix}
            }
            foreach ($suffix in '/','/authConfigs/current','?query','#fragment','/../ca') {
                @{Part='id';Suffix=$suffix}
            }
        ) {
            $pins=$approvedTarget.Clone()
            if ($Part -eq 'origin') { $pins.ExpectedHostedOrigin+=$Suffix }
            else { $pins.ExpectedContainerAppResourceId+=$Suffix }
            { & $smoke @target @options @pins -AccessToken synthetic-marker -ViewerScenario DeniedViewer } | Should -Throw '*approved*'
            $global:pub.Probe.Calls.Count | Should -Be 0
            $global:pub.BlobReads | Should -Be 0
        }

        It 'stops a changed <Part> after blob reads before the first viewer GET' -ForEach @(
            @{ Part='origin'; Message='*approved origin*' }
            @{ Part='ID'; Message='*resource binding*' }
        ) {
            $global:pub.ChangeBeforeRoot=$Part
            { & $smoke @target @options @approvedTarget -AccessToken synthetic-marker -ViewerScenario DeniedViewer -SweepHostedProtection } |
                Should -Throw $Message
            $global:pub.BlobReads | Should -Be 7
            $global:pub.Probe.Calls.Count | Should -Be 0
            $global:pub.Writes.Count | Should -Be 0
        }

        It 'rejects a sweep without a smoke stage for PlanOnly=<Preview>' -ForEach @(
            @{Preview=$true}, @{Preview=$false}
        ) {
            { & "$root/scripts/Deploy.ps1" @target -SweepHostedProtection -PlanOnly:$Preview -RunSmokeTest:$Preview } |
                Should -Throw '*require -RunSmokeTest*'
            $global:pub.Cli.Count | Should -Be 0
            $global:pub.Writes.Count | Should -Be 0
            $global:pub.Probe.Calls.Count | Should -Be 0
        }

        It 'checks the fresh target before every <Scenario> asset when ChangeId=<ChangeId>' -ForEach @(
            foreach ($viewerKind in 'AllowedViewer','DeniedViewer','Anonymous') {
                foreach ($change in $true,$false) { @{Scenario=$viewerKind;ChangeId=$change} }
            }
        ) {
            $probe=$global:pub.Probe
            $probe.ChangeAfter=6
            $probe.ChangeId=$ChangeId
            if ($Scenario -eq 'Anonymous') { $probe.Header='' }
            else {
                $options += $approvedTarget
                $options.AccessToken='synthetic-marker'
                $options.ViewerScenario=$Scenario
            }
            if ($Scenario -eq 'AllowedViewer') { $options.ExpectedHostedReportSha256=$expected.functionapp.ReportSha256 }
            else { $probe.Status=403; $probe.AssetStatus=403; $options.SweepHostedProtection=$true }
            $failure = { & $smoke @target @options } | Should -Throw '*TargetChanged*' -PassThru
            $probe.Calls.Count | Should -Be 6
            $failure.Exception.Data['HostedObservation'].ReportVerified | Should -BeFalse
            ($failure.Exception.Data['HostedObservation'] | ConvertTo-Json -Depth 5) | Should -Not -Match 'synthetic-|https://|subscriptions'
        }

        It 'fails the <Scenario> sweep when only <File> is public behind a denied root' -ForEach @(
            foreach ($viewerKind in 'Anonymous','DeniedViewer') {
                foreach ($file in 'runtime/dashboard.css','runtime/dashboard.js','runtime/pako.js','vendor/chart.js','data/summary.json','data/payload.json.gz') {
                    @{Scenario=$viewerKind;File=$file}
                }
            }
        ) {
            $probe=$global:pub.Probe
            $probe.Status=403
            $probe.AssetStatus=403
            $probe.Overrides["/$assets/$File"]=200
            if ($Scenario -eq 'Anonymous') { $probe.Header='' }
            else {
                $options += $approvedTarget
                $options.AccessToken='synthetic-marker'
                $options.ViewerScenario='DeniedViewer'
            }
            $failure = { & $smoke @target @options -SweepHostedProtection } | Should -Throw '*UnexpectedStatus*' -PassThru
            $obs=$failure.Exception.Data['HostedObservation']
            $obs.HttpStatusCode | Should -Be 403
            $obs.AssetPath | Should -BeExactly $File
            $obs.AssetStatusCode | Should -Be 200
            $obs.ProtectionSweepPassed | Should -BeFalse
            $obs.ReportVerified | Should -BeFalse
            $probe.Calls[-1] | Should -BeExactly "$origin/$assets/$File"
            $probe.Calls.Count | Should -Be ($obs.RouteChecks.Count+1)
            $global:pub.Writes.Count | Should -Be 0
        }

        It 'requires strict status on each sweep route for <Case>' -ForEach @(
            @{Case='public root'; RootStatus=200; Asset=403}
            @{Case='denied viewer unauthorized'; RootStatus=403; Asset=401}
            @{Case='denied viewer redirect'; RootStatus=403; Asset=302}
            @{Case='off-origin redirect'; RootStatus=401; Asset=302}
            @{Case='wrong path'; RootStatus=403; Asset=302}
            @{Case='redirect not enabled'; RootStatus=403; Asset=302}
        ) {
            $probe=$global:pub.Probe
            $probe.Status=$RootStatus
            $probe.AssetStatus=$Asset
            $probe.Location='/.auth/login/aad'
            if ($Case -like 'denied viewer*') {
                $options += $approvedTarget
                $options.AccessToken='synthetic-marker'
                $options.ViewerScenario='DeniedViewer'
            } else { $probe.Header='' }
            if ($Case -eq 'off-origin redirect') { $probe.Location='https://other.invalid/.auth/login/aad' }
            if ($Case -eq 'wrong path') { $probe.Location='/.auth/login/other' }
            $options.AllowManagedLoginRedirect=($Case -ne 'redirect not enabled')
            { & $smoke @target @options -SweepHostedProtection } | Should -Throw '*UnexpectedStatus*'
            $probe.Calls.Count | Should -Be $(if ($RootStatus -eq 200) { 1 } else { 2 })
        }

        It 'retains self-contained hosted reachability with both approvals' {
            $env:DASHBOARD_PACKAGE_MODE='selfcontained'
            $result=& $smoke @target @options @approvedTarget -AccessToken synthetic-marker
            $result.HostedObservation.Reason | Should -BeExactly 'ReachabilityOnly'
            $result.HostedObservation.ReportVerified | Should -BeFalse
            $global:pub.Probe.Calls.Count | Should -Be 1
        }

        It 'rejects missing approval before deployment' {
            { & "$root/scripts/Deploy.ps1" @target -RunSmokeTest -AccessToken synthetic-marker } |
                Should -Throw '*independently approved*'
            $global:pub.Writes.Count | Should -Be 0
        }

        It 'rejects an inconsistent independent sidecar for <Field>' -ForEach @(
            @{ Field='PayloadSha256'; Value=('0'*64) }
            @{ Field='DashboardPayloadMatchesNormalizedPayload'; Value=$false }
            @{ Field='DeviceCount'; Value=2 }
            @{ Field='DashboardPayloadRowCount'; Value=3 }
            @{ Field='CveCount'; Value='2' }
        ) {
            $sidecarFile = "$approved/$dashboard.validation.json"
            $changed = $sidecar | ConvertFrom-Json -AsHashtable
            $changed[$Field] = $Value
            try {
                [IO.File]::WriteAllText($sidecarFile, ($changed | ConvertTo-Json))
                { & "$root/scripts/Get-HostedReportFingerprint.ps1" -Directory $approved -Origin $origin -ComputeKind functionapp } |
                    Should -Throw '*normalized validation sidecar*'
            } finally {
                [IO.File]::WriteAllText($sidecarFile, $sidecar)
            }
        }

        It 'bounds stream reads without a declared length and honors cancellation' {
            $stream = [IO.MemoryStream]::new([byte[]]::new(16385))
            $cancel = [Threading.CancellationTokenSource]::new()
            try {
                { [AzdValidation.HostedReport]::Read($stream,16384,$cancel.Token) } | Should -Throw
                $stream.Position = 0
                $cancel.Cancel()
                { [AzdValidation.HostedReport]::Read($stream,16385,$cancel.Token) } | Should -Throw
                $stream.Position | Should -Be 0
            } finally {
                $stream.Dispose()
                $cancel.Dispose()
            }
        }

        It 'caps inflated payloads independently of the compressed size' {
            $buffer = [IO.MemoryStream]::new()
            $gzip = [IO.Compression.GZipStream]::new($buffer,[IO.Compression.CompressionMode]::Compress)
            $block = [byte[]]::new(1MB)
            try {
                foreach ($i in 1..33) { $gzip.Write($block) }
            } finally { $gzip.Dispose() }
            $inputStream = [IO.MemoryStream]::new($buffer.ToArray())
            $buffer.Dispose()
            $inputStream.Length | Should -BeLessThan 8MB
            $decoder = [IO.Compression.GZipStream]::new($inputStream,[IO.Compression.CompressionMode]::Decompress)
            try {
                { [AzdValidation.HostedReport]::Read($decoder,32MB,[Threading.CancellationToken]::None) } | Should -Throw
            } finally { $decoder.Dispose() }
        }

        It 'keeps viewer observations separate from managed anonymous checks' {
            { & $smoke @target @options -RequireAnonymousDenial -AccessToken synthetic-marker -ViewerScenario DeniedViewer } |
                Should -Throw '*cannot be tested with a bearer*'
            { & $smoke @target @options -ViewerScenario WrongAudience } | Should -Throw '*explicit bearer*'
            $global:pub.Probe.Calls.Count | Should -Be 0
            $global:pub.BlobReads | Should -Be 0
        }

        It 'checks <Kind> served content for <Case>' -ForEach @(
            foreach ($kind in 'functionapp','automation') {
                foreach ($case in 'match','empty','unrelated','stale marker','placeholder','same counts different payload','stale summary','runtime drift','asset redirect','oversize','timeout','bad gzip','duplicate property','bad index','wrong column length','bad counts','bad hash','wrong lane','wrong origin','missing approval','allowed forbidden') {
                    @{ Kind=$kind; Case=$case }
                }
            }
        ) {
            $env:COMPUTE_KIND = $Kind
            $probe = $global:pub.Probe
            $files = $probe.Files
            $approval = $expected[$Kind].ReportSha256
            $reason = 'InvalidReport'
            switch ($Case) {
                'empty' { $files['/'] = [byte[]]::new(0); $reason = 'InvalidBody' }
                'unrelated' { $files['/'] = 'unrelated page' }
                'stale marker' { $files['/'] = 'Prior run fixture' }
                'placeholder' { $files['/'] = 'The dashboard has not been generated yet' }
                'same counts different payload' {
                    $changed = Compress-Example $payload.Replace('synthetic-device','other-device')
                    $files["/$assets/data/payload.json.gz"] = $changed
                    $files["/$assets/data/summary.json"] = $summary.Replace($hash,(Get-ExampleHash $changed))
                    $reason = 'ReportMismatch'
                }
                'stale summary' { $files["/$assets/data/summary.json"] = $summary + ' '; $reason = 'ReportMismatch' }
                'runtime drift' { $files["/$assets/runtime/dashboard.js"] = 'changed'; $reason = 'ReportMismatch' }
                'asset redirect' { $probe.AssetStatus = 302; $probe.Location='https://other.invalid/private'; $reason='UnexpectedStatus' }
                'oversize' { $files['/'] = [byte[]]::new(1MB+1); $reason='InvalidBody' }
                'timeout' { $probe.Timeout=$true; $reason='Timeout' }
                'bad gzip' { $files["/$assets/data/payload.json.gz"] = 'invalid gzip' }
                { $_ -in 'duplicate property','bad index','wrong column length' } {
                    $invalid = switch ($Case) {
                        'duplicate property' { $payload.Replace('"c":[0,1]', '"c":[0,1],"c":[0,1]') }
                        'bad index' { $payload.Replace('"c":[0,1]', '"c":[0,2]') }
                        'wrong column length' { $payload.Replace('"c":[0,1]', '"c":[0]') }
                    }
                    $changed = Compress-Example $invalid
                    $files["/$assets/data/payload.json.gz"] = $changed
                    $files["/$assets/data/summary.json"] = $summary.Replace($hash,(Get-ExampleHash $changed))
                }
                'bad counts' { $files["/$assets/data/summary.json"] = $summary.Replace('"cveCount":2','"cveCount":1') }
                'bad hash' { $files["/$assets/data/summary.json"] = $summary.Replace($hash,('0'*64)) }
                'wrong lane' { $approval = $expected[(@('automation','functionapp') -ne $Kind)[0]].ReportSha256; $reason='ReportMismatch' }
                'wrong origin' {
                    $approval = (& "$root/scripts/Get-HostedReportFingerprint.ps1" -Directory $approved -Origin 'https://other.fixture.azurecontainerapps.io' -ComputeKind $Kind).ReportSha256
                    $reason = 'ReportMismatch'
                }
                'missing approval' { $approval = '' }
                'allowed forbidden' { $probe.Status = 403; $reason='UnexpectedStatus' }
            }
            foreach ($key in @($files.Keys)) {
                if ($files[$key] -is [string]) { $files[$key] = [Text.Encoding]::UTF8.GetBytes($files[$key]) }
            }
            $run = { & $smoke @target @options @approvedTarget -AccessToken synthetic-marker -ExpectedHostedReportSha256 $approval }
            if ($Case -eq 'match') {
                $result = & $run
                $observed = $result.HostedObservation
                $observed.ReportVerified | Should -BeTrue
                $observed.RequiredAssetsVerified | Should -Be 6
                $observed.Reason | Should -BeExactly 'ReportMatched'
                $observed.Report.ReportSha256 | Should -BeExactly $approval
                $observed.Report.PayloadSha256 | Should -BeExactly $hash
                $observed.Report.RowCount | Should -Be 2
                $observed.Report.DeviceCount | Should -Be 1
                $observed.Report.CveCount | Should -Be 2
                $probe.Calls.Count | Should -Be 7
                foreach ($route in $example.Keys) { $probe.Calls | Should -Contain "$origin$route" }
            } elseif ($Case -eq 'missing approval') {
                $run | Should -Throw '*independently approved*'
                $probe.Calls.Count | Should -Be 0
                $global:pub.BlobReads | Should -Be 0
                return
            } else {
                $failure = $run | Should -Throw '*Hosted check failed*' -PassThru
                $observed = $failure.Exception.Data['HostedObservation']
                $observed.ReportVerified | Should -BeFalse
                $observed.Reason | Should -BeExactly $reason
                if ($Case -eq 'asset redirect') {
                    $observed.AssetStatusCode | Should -Be 302
                    $probe.Calls.Count | Should -Be 2
                }
            }
            $observed.ComputeKind | Should -BeExactly $Kind
            $observed.Scenario | Should -BeExactly 'AllowedViewer'
            ($observed | ConvertTo-Json -Depth 5) | Should -Not -Match 'synthetic-|other.invalid|https://'
            $global:pub.BlobReads | Should -Be 7
            $global:pub.Writes.Count | Should -Be 0
        }

        It 'separates <Kind> <Scenario> status <Status>' -ForEach @(
            foreach ($kind in 'functionapp','automation') {
                foreach ($scenario in 'Anonymous','DeniedViewer','WrongAudience') {
                    foreach ($status in 200,302,401,403) {
                        @{ Kind=$kind; Scenario=$scenario; Status=$status }
                    }
                }
            }
        ) {
            $env:COMPUTE_KIND = $Kind
            $probe = $global:pub.Probe
            $probe.Status = $Status
            $probe.Location = '/.auth/login/aad?private=synthetic-marker'
            if ($Scenario -eq 'Anonymous') {
                $probe.Header = ''
                $options.RequireAnonymousDenial = $true
                $options.AllowManagedLoginRedirect = $true
                $success = $Status -in 302,401,403
            } else {
                $options += $approvedTarget
                $options.AccessToken = 'synthetic-marker'
                $options.ViewerScenario = $Scenario
                $success = ($Scenario -eq 'DeniedViewer' -and $Status -eq 403) -or ($Scenario -eq 'WrongAudience' -and $Status -eq 401)
            }
            $run = { & $smoke @target @options }
            if ($success) {
                $observed = (& $run).HostedObservation
                $expectedReason = if ($Status -eq 302) { 'ManagedLoginRedirect' }
                    elseif ($Scenario -eq 'Anonymous') { 'AnonymousDenied' }
                    elseif ($Status -eq 401) { 'Unauthorized' } else { 'Forbidden' }
                $observed.Reason | Should -BeExactly $expectedReason
            } else {
                $failure = $run | Should -Throw '*Hosted check failed*' -PassThru
                $observed = $failure.Exception.Data['HostedObservation']
                $observed.Reason | Should -BeExactly 'UnexpectedStatus'
            }
            $observed.Scenario | Should -BeExactly $Scenario
            $observed.HttpStatusCode | Should -Be $Status
            $observed.ReportVerified | Should -BeFalse
            ($observed | ConvertTo-Json) | Should -Not -Match 'synthetic-|https://|private'
            $probe.Calls.Count | Should -Be 1
            $global:pub.Writes.Count | Should -Be 0
        }
    }
}
