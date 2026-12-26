#Requires -Version 7.6

Describe 'Automation runbook parameter contract' {
    BeforeAll {
        $repoRoot = Split-Path $PSScriptRoot -Parent
        . (Join-Path $repoRoot 'scripts/Common-AzurePublish.ps1')
        $publisherPath = Join-Path $repoRoot 'scripts/Publish-AutomationRunbook.ps1'
        $errors = $null
        $script:publisherAst = [System.Management.Automation.Language.Parser]::ParseFile($publisherPath, [ref]$null, [ref]$errors)
        if ($errors.Count) { throw ($errors | Out-String) }
        $definition = $script:publisherAst.Find({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Assert-AutomationRunbookParameterContract'
        }, $false)
        . ([scriptblock]::Create($definition.Extent.Text))

        function Parse-TestRunbook([string]$ScriptText) {
            $parseErrors = $null
            $result = [System.Management.Automation.Language.Parser]::ParseInput($ScriptText, [ref]$null, [ref]$parseErrors)
            if ($parseErrors.Count) { throw ($parseErrors | Out-String) }
            return $result
        }

        $script:pinned = @'
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$StorageAccountName,
    [ValidateSet('SelfContained', 'Hosted', 'Dual')]
    [string]$DashboardDeliveryMode,
    [bool]$IncludeAdvancedHunting = $true,
    [bool]$UseExistingExportsOnly = $false,
    [bool]$UseDirectMergeDeviceLookup = $false,
    [bool]$UseBoundedPublicationMetadataReader = $false,
    [ValidateSet('BlobStorage', 'SharePoint', 'StaticWebApp')]
    [string]$Export = 'BlobStorage'
)
throw 'Tests must never execute the runbook.'
'@
        $script:candidate = $script:pinned.Replace(
            '[bool]$UseBoundedPublicationMetadataReader = $false,',
            '[bool]$UseBoundedPublicationMetadataReader = $true, [bool]$UseCompiledNormalization = $true,'
        ).Replace("[ValidateSet('BlobStorage', 'SharePoint', 'StaticWebApp')]", "[ValidateSet('BlobStorage')]")
        $script:pinnedCommit = 'c4a16ef371be5813825bfd228ebc774200ccd02e'
        $script:pinnedSha = '2e16a4cad1dd63021ea9d7f6256e9c7ff95b269da20ff085ab587825d42ecf21'
        $script:candidateCommit = '177c8647e20dd9aec039dcdcf0e973a5926e015c'
        $script:candidateSha = 'f04c69c31f1bd08686b565d2dc6b8e204accac959741d5a0e8bad35a98ca0d9b'
    }

    It 'accepts the pinned scheduled contract without admitting new defaults' {
        $ast = Parse-TestRunbook $script:pinned
        $names = @(Assert-AutomationRunbookParameterContract -RunbookAst $ast -UpstreamCommit $script:pinnedCommit -RunbookSha256 $script:pinnedSha)
        $names.Count | Should -Be 7
        $names | Should -Not -Contain UseCompiledNormalization
    }

    It 'accepts the reviewed candidate contract only for offline builds' {
        $ast = Parse-TestRunbook $script:candidate
        $names = @(Assert-AutomationRunbookParameterContract -RunbookAst $ast -UpstreamCommit $script:candidateCommit -RunbookSha256 $script:candidateSha -BuildOnly)
        $names.Count | Should -Be 8
        $names | Should -Contain UseCompiledNormalization
        { Assert-AutomationRunbookParameterContract -RunbookAst $ast -UpstreamCommit $script:candidateCommit -RunbookSha256 $script:candidateSha } |
            Should -Throw '*build-only pending native schedule qualification*'
    }

    It 'accepts the latest candidate for builds while blocking publication' {
        $candidate = Get-BuildOnlyAutomationCandidate -Commit '31803d91fe13f2468a3b9a3e3c1532a5bf6a0347'
        $ast = Parse-TestRunbook $script:candidate
        $names = @(Assert-AutomationRunbookParameterContract -RunbookAst $ast -UpstreamCommit $candidate.Commit -RunbookSha256 $candidate.RunbookSha256 -BuildOnly)
        $names | Should -Contain UseCompiledNormalization
        { Assert-AutomationRunbookParameterContract -RunbookAst $ast -UpstreamCommit $candidate.Commit -RunbookSha256 $candidate.RunbookSha256 } |
            Should -Throw '*v2026.12.21*build-only pending native schedule qualification*'
    }

    It 'does not admit a different revision with the new shape' {
        $ast = Parse-TestRunbook $script:candidate
        { Assert-AutomationRunbookParameterContract -RunbookAst $ast -UpstreamCommit ('a' * 40) -RunbookSha256 $script:candidateSha -BuildOnly } |
            Should -Throw '*parameter contract mismatch*'
    }

    It 'checks the candidate artifact identity as well as its revision' {
        $ast = Parse-TestRunbook $script:candidate
        { Assert-AutomationRunbookParameterContract -RunbookAst $ast -UpstreamCommit $script:candidateCommit -RunbookSha256 ('b' * 64) -BuildOnly } |
            Should -Throw '*does not match the reviewed v2026.12.13 artifact*'
    }

    It 'rejects pinned drift in <Area> without executing defaults' -TestCases @(
        @{ Area = 'parameter presence'; Old = '[bool]$UseDirectMergeDeviceLookup = $false,'; New = ''; ExpectedError = '*parameter contract mismatch*' }
        @{ Area = 'type'; Old = '[bool]$UseDirectMergeDeviceLookup'; New = '[string]$UseDirectMergeDeviceLookup'; ExpectedError = '*unexpected type or attribute*' }
        @{ Area = 'dynamic parameters'; Old = "throw 'Tests must never execute the runbook.'"; New = 'dynamicparam { throw ''no dynamic execution allowed'' } process {}'; ExpectedError = '*unexpected dynamic parameters*' }
        @{ Area = 'mandatory binding'; Old = '[Parameter(Mandatory = $false)]'; New = '[Parameter(Mandatory = $true)]'; ExpectedError = '*unexpected binding requirements*' }
        @{ Area = 'hunting default'; Old = '$IncludeAdvancedHunting = $true'; New = '$IncludeAdvancedHunting = $false'; ExpectedError = '*unexpected Boolean default*' }
        @{ Area = 'computed default'; Old = '$UseExistingExportsOnly = $false'; New = '$UseExistingExportsOnly = $(throw ''no evaluation allowed'')'; ExpectedError = '*unexpected Boolean default*' }
        @{ Area = 'Export default'; Old = '$Export = ''BlobStorage'''; New = '$Export = ''StaticWebApp'''; ExpectedError = '*unexpected default*' }
        @{ Area = 'Export set'; Old = "'BlobStorage', 'SharePoint', 'StaticWebApp'"; New = "'BlobStorage', 'SharePoint'"; ExpectedError = '*unexpected allowed value set*' }
        @{ Area = 'delivery mode set'; Old = "'SelfContained', 'Hosted', 'Dual'"; New = "'SelfContained', 'Hosted'"; ExpectedError = '*unexpected allowed value set*' }
    ) {
        param($Area, $Old, $New, $ExpectedError)
        $ast = Parse-TestRunbook ($script:pinned.Replace($Old, $New))
        { Assert-AutomationRunbookParameterContract -RunbookAst $ast -UpstreamCommit $script:pinnedCommit -RunbookSha256 $script:pinnedSha -BuildOnly } |
            Should -Throw $ExpectedError
    }

    It 'rejects the candidate when either reviewed new default drifts' -TestCases @(
        @{ Name = 'UseBoundedPublicationMetadataReader' }
        @{ Name = 'UseCompiledNormalization' }
    ) {
        param($Name)
        $literal = '$' + $Name + ' = '
        $ast = Parse-TestRunbook ($script:candidate.Replace(($literal + '$true'), ($literal + '$false')))
        { Assert-AutomationRunbookParameterContract -RunbookAst $ast -UpstreamCommit $script:candidateCommit -RunbookSha256 $script:candidateSha -BuildOnly } |
            Should -Throw "*parameter '$Name' has an unexpected Boolean default*"
    }

    It 'keeps the existing two scheduled parameter keys without adding Boolean wire behavior' {
        $jobSchedule = $script:publisherAst.Find({
            param($node)
            $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$jobSchedulePayload'
        }, $true)
        $parameterPair = $jobSchedule.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.HashtableAst] -and 'parameters' -in $node.KeyValuePairs.Item1.Value
        }, $true).KeyValuePairs | Where-Object { $_.Item1.Value -eq 'parameters' }
        $modeParameters = $parameterPair.Item2.Find({ param($node) $node -is [System.Management.Automation.Language.HashtableAst] }, $true)
        $keys = @($modeParameters.KeyValuePairs.Item1.Value)
        ($keys | Sort-Object) -join ',' | Should -BeExactly 'DashboardDeliveryMode,StorageAccountName'
    }
}
