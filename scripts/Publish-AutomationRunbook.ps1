#Requires -Version 7.6

[CmdletBinding()]
param(
    [string]$SubscriptionId,
    [string]$TenantId,
    [string]$ResourceGroupName,
    [string]$AutomationAccountName,
    [string]$StorageAccountName,
    [string]$RepositoryPath = $env:DEFENDER_REPORTING_PATH,
    [string]$RepositoryUrl = $env:DEFENDER_REPORTING_REPO,
    [string]$Ref = $env:DEFENDER_REPORTING_REF,
    [switch]$BuildOnly,
    [switch]$ManualOnly,
    [switch]$SkipTemplatePublish
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'Common-AzurePublish.ps1')
Import-Module (Join-Path $PSScriptRoot 'AutomationRuntimeContract.psm1') -Force
$runtimeContract=Get-AutomationRuntimeContract

$runtimeEnvironmentApiVersion = '2024-10-23'
$automationAccountApiVersion = '2023-11-01'
$runtimeEnvironmentName = $runtimeContract.Spec.runtimeEnvironmentName
$runbookName = 'Invoke-DashboardPipeline'
$dailyScheduleName = 'DashboardPipeline-Daily'
$legacyWeeklyScheduleName = 'DashboardPipeline-Every7Days'

function Assert-AutomationRunbookParameterContract {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.Language.ScriptBlockAst]$RunbookAst,
        [Parameter(Mandatory)]
        [string]$UpstreamCommit,
        [Parameter(Mandatory)]
        [string]$RunbookSha256,
        [switch]$BuildOnly
    )

    # v2026.12.13 was qualified offline with its two new defaults enabled.
    # It is not approved for publication; unknown commits still use the pinned contract.
    $buildOnlyCandidate = Get-BuildOnlyAutomationCandidate
    $reviewedCandidate = $UpstreamCommit -ceq $buildOnlyCandidate.Commit
    if ($reviewedCandidate) {
        if ($RunbookSha256 -cne $buildOnlyCandidate.RunbookSha256) {
            throw "Generated runbook does not match the reviewed $($buildOnlyCandidate.Ref) artifact SHA-256."
        }
        if (-not $BuildOnly) {
            throw "The reviewed $($buildOnlyCandidate.Ref) Automation contract is build-only pending native schedule qualification."
        }
    }

    $types = [ordered]@{
        StorageAccountName = [string]
        DashboardDeliveryMode = [string]
        IncludeAdvancedHunting = [bool]
        UseExistingExportsOnly = [bool]
        UseDirectMergeDeviceLookup = [bool]
        UseBoundedPublicationMetadataReader = [bool]
        Export = [string]
    }
    $booleanDefaults = @{
        IncludeAdvancedHunting = 'true'
        UseExistingExportsOnly = 'false'
        UseDirectMergeDeviceLookup = 'false'
        UseBoundedPublicationMetadataReader = if ($reviewedCandidate) { 'true' } else { 'false' }
    }
    $allowedValues = @{
        DashboardDeliveryMode = @('SelfContained', 'Hosted', 'Dual')
        Export = if ($reviewedCandidate) { @('BlobStorage') } else { @('BlobStorage', 'SharePoint', 'StaticWebApp') }
    }
    if ($reviewedCandidate) {
        $types.UseCompiledNormalization = [bool]
        $booleanDefaults.UseCompiledNormalization = 'true'
    }

    if ($null -eq $RunbookAst.ParamBlock) { throw 'Generated runbook is missing its parameter block.' }
    if ($null -ne $RunbookAst.DynamicParamBlock) { throw 'Generated runbook declares unexpected dynamic parameters.' }
    $actualParameters = @($RunbookAst.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
    if (($types.Count -ne $actualParameters.Count) -or
        @(Compare-Object -ReferenceObject @($types.Keys) -DifferenceObject $actualParameters -CaseSensitive).Count -gt 0) {
        throw "Generated runbook parameter contract mismatch. Expected: $($types.Keys -join ', '). Actual: $($actualParameters -join ', ')."
    }
    foreach ($parameter in $RunbookAst.ParamBlock.Parameters) {
        $name = $parameter.Name.VariablePath.UserPath
        $attributes = @($parameter.Attributes | Where-Object { $_ -is [System.Management.Automation.Language.AttributeAst] })
        $typeConstraints = @($parameter.Attributes | Where-Object { $_ -is [System.Management.Automation.Language.TypeConstraintAst] })
        if ($typeConstraints.Count -ne 1 -or $parameter.StaticType -ne $types[$name] -or @($attributes | Where-Object { $_.TypeName.Name -notin @('Parameter', 'ValidateSet') }).Count -gt 0) {
            throw "Generated runbook parameter '$name' has an unexpected type or attribute."
        }

        $binding = @($attributes | Where-Object { $_.TypeName.Name -eq 'Parameter' })
        if ($binding.Count -gt 1 -or ($binding.Count -eq 1 -and (
                $binding[0].PositionalArguments.Count -ne 0 -or
                @($binding[0].NamedArguments | Where-Object {
                    $_.ArgumentName -ne 'Mandatory' -or
                    $_.Argument -isnot [System.Management.Automation.Language.VariableExpressionAst] -or
                    $_.Argument.VariablePath.UserPath -ne 'false'
                }).Count -gt 0))) {
            throw "Generated runbook parameter '$name' has unexpected binding requirements."
        }

        if ($booleanDefaults.ContainsKey($name)) {
            if ($parameter.DefaultValue -isnot [System.Management.Automation.Language.VariableExpressionAst] -or
                $parameter.DefaultValue.VariablePath.UserPath -ne $booleanDefaults[$name]) {
                throw "Generated runbook parameter '$name' has an unexpected Boolean default."
            }
        }
        elseif ($name -eq 'Export') {
            if ($parameter.DefaultValue -isnot [System.Management.Automation.Language.StringConstantExpressionAst] -or
                $parameter.DefaultValue.Value -cne 'BlobStorage') {
                throw "Generated runbook parameter 'Export' has an unexpected default."
            }
        }
        elseif ($null -ne $parameter.DefaultValue) {
            throw "Generated runbook parameter '$name' has an unexpected default."
        }

        $sets = @($attributes | Where-Object { $_.TypeName.Name -eq 'ValidateSet' })
        if ($allowedValues.ContainsKey($name)) {
            if ($sets.Count -ne 1 -or $sets[0].NamedArguments.Count -ne 0 -or
                @($sets[0].PositionalArguments | Where-Object { $_ -isnot [System.Management.Automation.Language.StringConstantExpressionAst] }).Count -gt 0 -or
                @(Compare-Object -ReferenceObject @($allowedValues[$name]) -DifferenceObject @($sets[0].PositionalArguments.Value) -CaseSensitive).Count -gt 0) {
                throw "Generated runbook parameter '$name' has an unexpected allowed value set."
            }
        }
        elseif ($sets.Count -ne 0) {
            throw "Generated runbook parameter '$name' has an unexpected allowed value set."
        }
    }
    return $actualParameters
}

function Get-ErrorMessageText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Management.Automation.ErrorRecord]$ErrorRecord
    )

    return ($ErrorRecord | Out-String).Trim()
}

function Test-IsArmNotFoundError {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Management.Automation.ErrorRecord]$ErrorRecord
    )

    $text = Get-ErrorMessageText -ErrorRecord $ErrorRecord
    return ($text -match '(?i)\b(HTTP\s*404|StatusCode\s*:?\s*404|ResourceGroupNotFound|ResourceNotFound|NotFound|could not be found|was not found)\b')
}

function Invoke-ArmApi {
    [CmdletBinding(DefaultParameterSetName='Json')]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,
        [Parameter(Mandatory = $true)]
        [ValidateSet('GET', 'PUT', 'POST', 'DELETE')]
        [string]$Method,
        [Parameter(ParameterSetName='Json')]
        [string]$Payload,
        [Parameter(Mandatory,ParameterSetName='Bytes')]
        [byte[]]$PayloadBytes,
        [string]$ContentType = 'application/json'
    )

    $requestUri = if ($Path.StartsWith('https://', [System.StringComparison]::OrdinalIgnoreCase)) {
        $Path
    }
    else {
        "https://management.azure.com$Path"
    }

    $headers = @{
        Authorization = "Bearer $(Get-AzAccessToken -Url $requestUri)"
    }

    Assert-PublishTarget
    if ($Method -eq 'GET' -or $Method -eq 'DELETE') {
        return Invoke-RestMethod -MaximumRedirection 0 -TimeoutSec 120 -Uri $requestUri -Method $Method -Headers $headers
    }

    if (-not [string]::IsNullOrWhiteSpace($ContentType)) {
        $headers['Content-Type'] = $ContentType
    }

    if ($PSBoundParameters.ContainsKey('PayloadBytes')) {
        return Invoke-RestMethod -MaximumRedirection 0 -TimeoutSec 120 -Uri $requestUri -Method $Method -Headers $headers -Body $PayloadBytes
    }
    if ($PSBoundParameters.ContainsKey('Payload')) {
        return Invoke-RestMethod -MaximumRedirection 0 -TimeoutSec 120 -Uri $requestUri -Method $Method -Headers $headers -Body $Payload
    }

    return Invoke-RestMethod -MaximumRedirection 0 -TimeoutSec 120 -Uri $requestUri -Method $Method -Headers $headers
}

function Get-OptionalArmResource {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    try {
        return Invoke-ArmApi -Path $Path -Method GET
    }
    catch {
        if (Test-IsArmNotFoundError -ErrorRecord $_) {
            return $null
        }

        throw
    }
}

function Wait-WithPolling {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Description,
        [Parameter(Mandatory = $true)]
        [int]$IntervalSeconds,
        [Parameter(Mandatory = $true)]
        [int]$TimeoutSeconds,
        [Parameter(Mandatory = $true)]
        [scriptblock]$Condition
    )

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($stopwatch.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        if (& $Condition) {
            return
        }

        Start-Sleep -Seconds $IntervalSeconds
    }

    throw "Timed out while waiting for $Description."
}

function Get-DashboardDeliveryMode {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$EffectivePackageMode
    )

    switch ($EffectivePackageMode) {
        'hosted' { return 'Hosted' }
        'dual' { return 'Dual' }
        default { return 'SelfContained' }
    }
}

function Remove-AutomationJobSchedulesByScheduleName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$SubscriptionPath,
        [Parameter(Mandatory = $true)]
        [string]$ResourceGroupName,
        [Parameter(Mandatory = $true)]
        [string]$AutomationAccountName,
        [Parameter(Mandatory = $true)]
        [string]$ScheduleName
    )

    $jobSchedulesPath = "$SubscriptionPath/resourceGroups/$ResourceGroupName/providers/Microsoft.Automation/automationAccounts/$AutomationAccountName/jobSchedules?api-version=$automationAccountApiVersion"
    $jobSchedulesResponse = Invoke-ArmApi -Path $jobSchedulesPath -Method GET
    $jobSchedules = if ($null -eq $jobSchedulesResponse) {
        @()
    }
    elseif ($jobSchedulesResponse.PSObject.Properties['value']) {
        @($jobSchedulesResponse.value)
    }
    else {
        @($jobSchedulesResponse)
    }

    foreach ($jobSchedule in $jobSchedules) {
        if ($null -eq $jobSchedule) {
            continue
        }

        $jobScheduleName = ''
        if ($jobSchedule.PSObject.Properties['name']) {
            $jobScheduleName = [string]$jobSchedule.PSObject.Properties['name'].Value
        }
        if ([string]::IsNullOrWhiteSpace($jobScheduleName)) {
            $jobScheduleName = [string]$jobSchedule.properties.jobScheduleId
        }
        if ([string]::IsNullOrWhiteSpace($jobScheduleName) -and -not [string]::IsNullOrWhiteSpace([string]$jobSchedule.id)) {
            $jobScheduleName = Split-Path -Path ([string]$jobSchedule.id) -Leaf
        }

        $linkedScheduleName = ''
        if ($null -ne $jobSchedule.properties -and $null -ne $jobSchedule.properties.schedule) {
            $linkedScheduleName = [string]$jobSchedule.properties.schedule.name
        }

        if ([string]::IsNullOrWhiteSpace($jobScheduleName) -or $linkedScheduleName -ne $ScheduleName) {
            continue
        }

        $deletePath = "$SubscriptionPath/resourceGroups/$ResourceGroupName/providers/Microsoft.Automation/automationAccounts/$AutomationAccountName/jobSchedules/${jobScheduleName}?api-version=$automationAccountApiVersion"
        Invoke-ArmApi -Path $deletePath -Method DELETE | Out-Null
    }
}

$mode = & (Join-Path $PSScriptRoot 'Get-DeploymentMode.ps1')
if ($ManualOnly) { Assert-ManualAutomationMode -Mode $mode }
$dashboardDeliveryMode = Get-DashboardDeliveryMode -EffectivePackageMode $mode.EffectivePackageMode

$upstreamRepo = & (Join-Path $PSScriptRoot 'Resolve-UpstreamRepo.ps1') `
    -RepositoryUrl $RepositoryUrl `
    -Ref $Ref `
    -RepositoryPath $RepositoryPath

$buildScriptPath = Join-Path $upstreamRepo.ResolvedPath 'build\azure\Build-Runbook.ps1'
$runbookScriptPath = Join-Path $upstreamRepo.ResolvedPath 'azure\Invoke-DashboardPipeline.ps1'

if (-not (Test-Path -LiteralPath $buildScriptPath -PathType Leaf)) {
    throw "Required upstream runbook build script was not found: $buildScriptPath"
}

Write-Output ("Resolved upstream repo: {0} ({1})" -f $upstreamRepo.ResolvedPath, $upstreamRepo.Commit)
Write-Output ("Building Azure Automation runbook with upstream script: {0}" -f $buildScriptPath)

$buildOutput = @(& $buildScriptPath 2>&1)
if (-not $?) {
    throw (Get-TextFromProcessOutput -Output $buildOutput)
}
$buildOutput | Write-Output

if (-not (Test-Path -LiteralPath $runbookScriptPath -PathType Leaf)) {
    throw "Expected generated runbook artifact was not found: $runbookScriptPath"
}

$sharedHelpersFingerprintLine = $buildOutput | ForEach-Object { [string]$_ } | Where-Object { $_ -match '^Runbook shared-helper fingerprint:\s*([a-fA-F0-9]{64})$' } | Select-Object -Last 1
if ($null -eq $sharedHelpersFingerprintLine) {
    throw 'The upstream runbook build did not emit the required shared-helper fingerprint.'
}
$sharedHelpersFingerprint = [regex]::Match($sharedHelpersFingerprintLine, '([a-fA-F0-9]{64})$').Groups[1].Value.ToLowerInvariant()

# Parse, hash, and publish the same snapshot, including its original BOM.
$runbookBytes = [IO.File]::ReadAllBytes($runbookScriptPath)
$runbookSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($runbookBytes)).ToLowerInvariant()
$runbookStream = [IO.MemoryStream]::new($runbookBytes, $false)
$runbookReader = [IO.StreamReader]::new($runbookStream, [Text.UTF8Encoding]::new($false, $true), $true)
try {
    $runbookText = $runbookReader.ReadToEnd()
}
finally {
    $runbookReader.Dispose()
}
$tokens = $null
$parseErrors = $null
$runbookAst = [System.Management.Automation.Language.Parser]::ParseInput($runbookText, $runbookScriptPath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -gt 0) {
    throw "Generated runbook failed PowerShell parsing: $($parseErrors[0].Message)"
}

$actualParameters = @(Assert-AutomationRunbookParameterContract -RunbookAst $runbookAst `
    -UpstreamCommit $upstreamRepo.Commit -RunbookSha256 $runbookSha256 -BuildOnly:$BuildOnly)
$manifestDirectory = Join-Path (Split-Path -Path $PSScriptRoot -Parent) '.local\artifacts\automation-runbook'
New-Item -Path $manifestDirectory -ItemType Directory -Force | Out-Null
$manifestPath = Join-Path $manifestDirectory 'Invoke-DashboardPipeline.ps1.manifest.json'
$manifest = [ordered]@{
    schemaVersion = 1
    generatedOnUtc = [datetime]::UtcNow.ToString('o')
    repository = $upstreamRepo.RepositoryUrl
    ref = $upstreamRepo.Ref
    commit = $upstreamRepo.Commit
    runbookPath = $runbookScriptPath
    runbookSha256 = $runbookSha256
    runbookSizeBytes = $runbookBytes.LongLength
    sharedHelpersFingerprint = $sharedHelpersFingerprint
    parameters = $actualParameters
    runtimeContractSha256 = $runtimeContract.Sha256
    runtimeContract = $runtimeContract.Spec
}
$manifest | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $manifestPath -Encoding utf8
$validatedManifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json -Depth 10
Assert-ObjectFields -InputObject $validatedManifest -FieldNames @(
    'schemaVersion',
    'repository',
    'ref',
    'commit',
    'runbookPath',
    'runbookSha256',
    'runbookSizeBytes',
    'sharedHelpersFingerprint',
    'parameters'
) -Description 'Automation runbook manifest'
if ([string]$validatedManifest.runbookSha256 -ne $runbookSha256 -or [int64]$validatedManifest.runbookSizeBytes -ne $runbookBytes.LongLength) {
    throw 'Automation runbook manifest does not match the generated runbook artifact.'
}

$result = [PSCustomObject]@{
    UpstreamRepositoryPath = $upstreamRepo.ResolvedPath
    UpstreamCommit = $upstreamRepo.Commit
    RunbookScriptPath = $runbookScriptPath
    RunbookManifestPath = $manifestPath
    RunbookSha256 = $runbookSha256
    SharedHelpersFingerprint = $sharedHelpersFingerprint
    RunbookName = $runbookName
    RuntimeEnvironmentName = $runtimeEnvironmentName
    RuntimeContractSha256 = $runtimeContract.Sha256
    AzAccountsVersion = $runtimeContract.Spec.package.version
    AzAccountsPackageSha256 = $runtimeContract.Spec.package.sha256
    DashboardDeliveryMode = $dashboardDeliveryMode
    ManualOnly = [bool]$ManualOnly
}

if ($BuildOnly) {
    $result
    return
}

Initialize-PublishTarget -SubscriptionId $SubscriptionId -TenantId $TenantId
$SubscriptionId = $script:PublishTarget.SubscriptionId
$TenantId = $script:PublishTarget.TenantId

if ([string]::IsNullOrWhiteSpace($ResourceGroupName) -or [string]::IsNullOrWhiteSpace($AutomationAccountName)) {
    throw 'ResourceGroupName and AutomationAccountName are required unless -BuildOnly is specified.'
}

if (-not (Get-Command -Name 'az' -ErrorAction SilentlyContinue)) {
    throw 'Azure CLI (az) is required for Automation runbook publish.'
}

$automationAccount = Get-AzCliJson -Arguments @(
    'resource', 'show',
    '--resource-group', $ResourceGroupName,
    '--resource-type', 'Microsoft.Automation/automationAccounts',
    '--name', $AutomationAccountName,
    '--query', '{id:id,location:location}',
    '--output', 'json'
)

if ($null -eq $automationAccount -or [string]::IsNullOrWhiteSpace([string]$automationAccount.location)) {
    throw "Automation Account '$AutomationAccountName' was not found in resource group '$ResourceGroupName'."
}

Assert-PublishResourceId -Resource $automationAccount -ResourceGroupName $ResourceGroupName -ResourceType 'Microsoft.Automation/automationAccounts' -Name $AutomationAccountName

$resolvedStorageAccountName = Resolve-StorageAccountName -ResourceGroupName $ResourceGroupName -RequestedStorageAccountName $StorageAccountName

Assert-PublishStorage -StorageAccountName $resolvedStorageAccountName -ResourceGroupName $ResourceGroupName

if ($ManualOnly) {
    Assert-AutomationTriggersAbsent -ResourceGroupName $ResourceGroupName -AutomationAccountName $AutomationAccountName
}

if (-not $SkipTemplatePublish) {
    & (Join-Path $PSScriptRoot 'Publish-TemplateAssets.ps1') -SubscriptionId $SubscriptionId -TenantId $TenantId `
        -StorageAccountName $resolvedStorageAccountName `
        -ResourceGroupName $ResourceGroupName `
        -RepositoryPath $upstreamRepo.ResolvedPath | Out-Null
}

$subscriptionPath = "/subscriptions/$subscriptionId"
$automationLocation = [string]$automationAccount.location

$runtimeEnvironmentPath = "$subscriptionPath/resourceGroups/$ResourceGroupName/providers/Microsoft.Automation/automationAccounts/$AutomationAccountName/runtimeEnvironments/${runtimeEnvironmentName}?api-version=$runtimeEnvironmentApiVersion"
$runtimeEnvironmentPayload = @{
    location = $automationLocation
    properties = @{
        runtime = @{
            language = $runtimeContract.Spec.language
            version = $runtimeContract.Spec.version
        }
        defaultPackages = @{}
        description = 'PowerShell 7.6 with Az.Accounts only (no full Az module or Az CLI)'
    }
} | ConvertTo-Json -Depth 6

Invoke-ArmApi -Path $runtimeEnvironmentPath -Method PUT -Payload $runtimeEnvironmentPayload | Out-Null

$packagePath = "$subscriptionPath/resourceGroups/$ResourceGroupName/providers/Microsoft.Automation/automationAccounts/$AutomationAccountName/runtimeEnvironments/$runtimeEnvironmentName/packages/Az.Accounts?api-version=$runtimeEnvironmentApiVersion"
$packagePayload = @{
    location = $automationLocation
    properties = @{
        contentLink = (Get-AutomationPackageContentLink)
    }
} | ConvertTo-Json -Depth 5

Invoke-ArmApi -Path $packagePath -Method PUT -Payload $packagePayload | Out-Null

Wait-WithPolling -Description 'Az.Accounts package import' -IntervalSeconds 10 -TimeoutSeconds 300 -Condition {
    $packageState = Get-OptionalArmResource -Path $packagePath
    if ($null -eq $packageState -or $null -eq $packageState.properties) {
        return $false
    }

    $provisioningState = [string]$packageState.properties.provisioningState
    if($provisioningState -in @('Failed','Canceled')){throw 'Locked Az.Accounts import failed.'}
    if($provisioningState -ne 'Succeeded'){return $false}
    if($packageState.properties.version -isnot [string] -or $packageState.properties.version -cne $runtimeContract.Spec.package.version){throw 'Imported Az.Accounts version does not match the runtime contract.'}
    return $true
}

Assert-AutomationRuntimeReadback -RuntimeId ($runtimeEnvironmentPath -split '\?')[0] `
    -Runtime (Get-OptionalArmResource -Path $runtimeEnvironmentPath) `
    -Packages (Get-OptionalArmResource -Path "$subscriptionPath/resourceGroups/$ResourceGroupName/providers/Microsoft.Automation/automationAccounts/$AutomationAccountName/runtimeEnvironments/$runtimeEnvironmentName/packages?api-version=$runtimeEnvironmentApiVersion") | Out-Null

$runbookPath = "$subscriptionPath/resourceGroups/$ResourceGroupName/providers/Microsoft.Automation/automationAccounts/$AutomationAccountName/runbooks/${runbookName}?api-version=$runtimeEnvironmentApiVersion"
$runbookPayload = @{
    location = $automationLocation
    properties = @{
        runbookType = 'PowerShell'
        runtimeEnvironment = $runtimeEnvironmentName
        logProgress = $true
        logVerbose = $false
        description = 'Exports MDE vulnerability data, generates the HTML dashboard, and uploads results to blob storage.'
    }
} | ConvertTo-Json -Depth 6

Invoke-ArmApi -Path $runbookPath -Method PUT -Payload $runbookPayload | Out-Null

$draftContentUri = "https://management.azure.com$subscriptionPath/resourceGroups/$ResourceGroupName/providers/Microsoft.Automation/automationAccounts/$AutomationAccountName/runbooks/$runbookName/draft/content?api-version=$runtimeEnvironmentApiVersion"
Invoke-ArmApi -Path $draftContentUri -Method PUT -PayloadBytes $runbookBytes -ContentType 'text/powershell' | Out-Null

if ($ManualOnly) {
    Assert-AutomationTriggersAbsent -ResourceGroupName $ResourceGroupName -AutomationAccountName $AutomationAccountName
}

$publishPath = "$subscriptionPath/resourceGroups/$ResourceGroupName/providers/Microsoft.Automation/automationAccounts/$AutomationAccountName/runbooks/$runbookName/publish?api-version=$runtimeEnvironmentApiVersion"
Invoke-ArmApi -Path $publishPath -Method POST -Payload '{}' | Out-Null

$automationVariables = @(
    [PSCustomObject]@{
        Name = 'StorageAccountName'
        Value = $resolvedStorageAccountName
        Description = 'Storage account name for the dashboard pipeline'
    }
    [PSCustomObject]@{
        Name = 'DashboardDeliveryMode'
        Value = $dashboardDeliveryMode
        Description = 'Dashboard packaging mode for the pipeline (SelfContained, Hosted, or Dual)'
    }
)

foreach ($automationVariable in $automationVariables) {
    $variablePath = "$subscriptionPath/resourceGroups/$ResourceGroupName/providers/Microsoft.Automation/automationAccounts/$AutomationAccountName/variables/$($automationVariable.Name)?api-version=$automationAccountApiVersion"
    $variablePayload = @{
        properties = @{
            value = "`"$($automationVariable.Value)`""
            isEncrypted = $false
            description = $automationVariable.Description
        }
    } | ConvertTo-Json -Depth 5

    Invoke-ArmApi -Path $variablePath -Method PUT -Payload $variablePayload | Out-Null
}

if ($ManualOnly) {
    $result | Add-Member -NotePropertyName StorageAccountName -NotePropertyValue $resolvedStorageAccountName
    $result | Add-Member -NotePropertyName ScheduleName -NotePropertyValue ''
    $result
    return
}

$schedulePath = "$subscriptionPath/resourceGroups/$ResourceGroupName/providers/Microsoft.Automation/automationAccounts/$AutomationAccountName/schedules/${dailyScheduleName}?api-version=$automationAccountApiVersion"
$legacySchedulePath = "$subscriptionPath/resourceGroups/$ResourceGroupName/providers/Microsoft.Automation/automationAccounts/$AutomationAccountName/schedules/${legacyWeeklyScheduleName}?api-version=$automationAccountApiVersion"
$startTime = [DateTime]::UtcNow.Date.AddDays(1).AddHours(2).ToString('yyyy-MM-ddTHH:mm:ssZ')

$schedulePayload = @{
    properties = @{
        description = 'Runs the dashboard pipeline daily'
        startTime = $startTime
        frequency = 'Day'
        interval = 1
        isEnabled = $true
        timeZone = 'UTC'
    }
} | ConvertTo-Json -Depth 5

Remove-AutomationJobSchedulesByScheduleName -SubscriptionPath $subscriptionPath -ResourceGroupName $ResourceGroupName -AutomationAccountName $AutomationAccountName -ScheduleName $dailyScheduleName
Remove-AutomationJobSchedulesByScheduleName -SubscriptionPath $subscriptionPath -ResourceGroupName $ResourceGroupName -AutomationAccountName $AutomationAccountName -ScheduleName $legacyWeeklyScheduleName

try {
    Invoke-ArmApi -Path $legacySchedulePath -Method DELETE | Out-Null
}
catch {
    if (-not (Test-IsArmNotFoundError -ErrorRecord $_)) {
        throw
    }
}

Invoke-ArmApi -Path $schedulePath -Method PUT -Payload $schedulePayload | Out-Null

$jobScheduleId = [Guid]::NewGuid().ToString()
$jobSchedulePath = "$subscriptionPath/resourceGroups/$ResourceGroupName/providers/Microsoft.Automation/automationAccounts/$AutomationAccountName/jobSchedules/${jobScheduleId}?api-version=$automationAccountApiVersion"
$jobSchedulePayload = @{
    properties = @{
        runbook = @{ name = $runbookName }
        schedule = @{ name = $dailyScheduleName }
        parameters = @{
            StorageAccountName = $resolvedStorageAccountName
            DashboardDeliveryMode = $dashboardDeliveryMode
        }
    }
} | ConvertTo-Json -Depth 6

Invoke-ArmApi -Path $jobSchedulePath -Method PUT -Payload $jobSchedulePayload | Out-Null

$result | Add-Member -NotePropertyName StorageAccountName -NotePropertyValue $resolvedStorageAccountName
$result | Add-Member -NotePropertyName ScheduleName -NotePropertyValue $dailyScheduleName

$result
