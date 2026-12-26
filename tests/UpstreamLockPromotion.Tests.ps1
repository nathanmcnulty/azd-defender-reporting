#Requires -Version 7.6

Describe 'Upstream lock promotion' {
    BeforeAll {
        $repoRoot = Split-Path $PSScriptRoot -Parent
        . (Join-Path $repoRoot 'scripts/Common-AzurePublish.ps1')
        $candidate = Get-BuildOnlyAutomationCandidate
    }

    BeforeEach {
        $fixture = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        $scripts = Join-Path $fixture 'scripts'
        New-Item -ItemType Directory -Path $scripts, (Join-Path $fixture 'contracts'), (Join-Path $fixture 'vendor') | Out-Null
        foreach ($file in 'Common-AzurePublish.ps1', 'Publish-TargetGuard.ps1', 'Update-UpstreamLock.ps1') {
            Copy-Item (Join-Path $repoRoot "scripts/$file") $scripts
        }
        Copy-Item (Join-Path $repoRoot 'contracts/upstream-lock.json') (Join-Path $fixture 'contracts')
        $resolver = @"
param([string]`$RepositoryUrl, [string]`$Ref, [switch]`$ForceRemote)
[PSCustomObject]@{ ResolvedPath = `$PSScriptRoot; Commit = '$($candidate.Commit)' }
"@
        Set-Content (Join-Path $scripts 'Resolve-UpstreamRepo.ps1') $resolver
        Set-Content (Join-Path $scripts 'Validate-Repository.ps1') @'
param([string]$UpstreamRepositoryPath, [switch]$ValidateAllUpstreamContracts)
if (-not $ValidateAllUpstreamContracts -or $UpstreamRepositoryPath -ne $PSScriptRoot) {
    throw 'Expected full validation of the resolved source.'
}
Set-Content (Join-Path $PSScriptRoot 'validated') 'validated'
'@
        $updater = Join-Path $scripts 'Update-UpstreamLock.ps1'
        $protectedFiles = @(
            'contracts/upstream-lock.json'
            'contracts/upstream-package.json'
            'contracts/released-function-app.json'
            'vendor/defender-reporting-source.zip'
            'vendor/function-app-package.zip'
        ) | ForEach-Object { Join-Path $fixture $_ }
        foreach ($path in $protectedFiles | Select-Object -Skip 1) {
            Set-Content $path 'existing artifact'
        }
    }

    It 'validates the build-only candidate without lock or vendor writes in check-only mode' {
        $before = Get-FileHash $protectedFiles
        $result = & $updater -CandidateRef $candidate.Ref
        $result.CandidateCommit | Should -Be $candidate.Commit
        $result.Updated | Should -BeFalse
        Test-Path (Join-Path $scripts 'validated') | Should -BeTrue
        Compare-Object $before (Get-FileHash $protectedFiles) -Property Path, Hash | Should -BeNullOrEmpty
    }

    It 'blocks promotion before lock or vendor writes for the <Kind> ref' -TestCases @(
        @{ Kind = 'release' }
        @{ Kind = 'alias' }
    ) {
        param($Kind)
        $ref = if ($Kind -eq 'release') { $candidate.Ref } else { $candidate.Commit }
        $before = Get-FileHash $protectedFiles
        { & $updater -CandidateRef $ref -UpdateLock } |
            Should -Throw '*build-only pending native schedule qualification*Lock and vendor updates are blocked*'
        Test-Path (Join-Path $scripts 'validated') | Should -BeTrue
        Test-Path (Join-Path $fixture '.local/upstream/candidate-source.zip') | Should -BeFalse
        Compare-Object $before (Get-FileHash $protectedFiles) -Property Path, Hash | Should -BeNullOrEmpty
    }

    It 'blocks promotion of the latest build-only release' {
        $latest = Get-BuildOnlyAutomationCandidate -Commit '31803d91fe13f2468a3b9a3e3c1532a5bf6a0347'
        $resolverPath = Join-Path $scripts 'Resolve-UpstreamRepo.ps1'
        $resolverText = Get-Content -LiteralPath $resolverPath -Raw
        Set-Content -LiteralPath $resolverPath ($resolverText.Replace($candidate.Commit, $latest.Commit))
        $before = Get-FileHash $protectedFiles
        { & $updater -CandidateRef $latest.Ref -UpdateLock } |
            Should -Throw '*v2026.12.21*build-only pending native schedule qualification*'
        Compare-Object $before (Get-FileHash $protectedFiles) -Property Path, Hash | Should -BeNullOrEmpty
    }
}
