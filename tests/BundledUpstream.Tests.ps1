#Requires -Version 7.6

Describe 'Bundled upstream release' {
    BeforeAll {
        $repoRoot = Split-Path $PSScriptRoot -Parent
        $fixtureRoot = Join-Path $TestDrive 'wrapper'
        foreach ($directory in @('scripts', 'contracts', 'vendor')) {
            New-Item -Path (Join-Path $fixtureRoot $directory) -ItemType Directory -Force | Out-Null
        }
        foreach ($file in @(
            'scripts/Publish-TargetGuard.ps1', 'scripts/Resolve-UpstreamRepo.ps1', 'scripts/Common-AzurePublish.ps1', 'scripts/Publish-FunctionAppPackage.ps1',
            'contracts/upstream-lock.json', 'contracts/upstream-package.json', 'contracts/released-function-app.json',
            'vendor/defender-reporting-source.zip', 'vendor/function-app-package.zip'
        )) {
            Copy-Item -LiteralPath (Join-Path $repoRoot $file) -Destination (Join-Path $fixtureRoot $file)
        }
        $script:resolver = Join-Path $fixtureRoot 'scripts/Resolve-UpstreamRepo.ps1'
        $script:publisher = Join-Path $fixtureRoot 'scripts/Publish-FunctionAppPackage.ps1'
        $script:archive = Join-Path $fixtureRoot 'vendor/defender-reporting-source.zip'
        $script:functionPackage = Join-Path $fixtureRoot 'vendor/function-app-package.zip'
        $script:originalFunctionPackage = Join-Path $repoRoot 'vendor/function-app-package.zip'
        $script:savedEnvironment = @{}
        foreach ($name in @('DEFENDER_REPORTING_PATH', 'DEFENDER_REPORTING_REPO', 'DEFENDER_REPORTING_REF')) {
            $script:savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
            [Environment]::SetEnvironmentVariable($name, $null)
        }
    }

    AfterAll {
        foreach ($name in $script:savedEnvironment.Keys) {
            [Environment]::SetEnvironmentVariable($name, $script:savedEnvironment[$name])
        }
    }

    It 'resolves exact build source without invoking Git or a network fetch' {
        & {
            function git { throw 'Git must not be used for the supported bundled path.' }
            $source = & $script:resolver
            $source.Source | Should -Be 'bundled-release'
            $source.MatchesCompatibilityLock | Should -BeTrue
            $source.Commit | Should -Be 'c4a16ef371be5813825bfd228ebc774200ccd02e'
            Test-Path -LiteralPath (Join-Path $source.ResolvedPath 'build/Build-FunctionAppPackage.ps1') | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $source.ResolvedPath 'build/azure/Build-Runbook.ps1') | Should -BeTrue
            (& $script:resolver -RepositoryPath $source.ResolvedPath).Source | Should -Be 'bundled-release'
        }
    }

    It 'uses the exact released Function App package without rebuilding on the publishing host' {
        & {
            function git { throw 'Git must not be used for the supported release package.' }
            $result = & $script:publisher -BuildOnly
            $result.PackageSha256 | Should -Be '1DE14B6582B5DACD7B0FB58335404A420BECCD84E14EFCBDFA5C7D4912E0B44C'
            $result.PackagePath | Should -Be $script:functionPackage
            $result.UpstreamCommit | Should -Be 'c4a16ef371be5813825bfd228ebc774200ccd02e'
        }
    }

    Context 'Function source packaging' {
        BeforeAll {
            $moduleRoot = Join-Path $TestDrive 'modules'
            $accounts = New-Item -ItemType Directory -Path "$moduleRoot/Az.Accounts/5.5.0" -Force
            New-ModuleManifest -Path "$accounts/Az.Accounts.psd1" -ModuleVersion '5.5.0'
            # The upstream builder validates a module manifest and at least five files.
            1..4 | ForEach-Object { Set-Content -LiteralPath "$accounts/fixture$_.txt" -Value 'synthetic module' }
            $originalModulePath = $env:PSModulePath
            $env:PSModulePath = $moduleRoot + [IO.Path]::PathSeparator + (Join-Path $PSHOME 'Modules')
        }

        AfterAll { $env:PSModulePath = $originalModulePath }

        BeforeEach {
            # Use the verified source and its real builder with only Git identity stubbed.
            $bundle = & $script:resolver
            $caseRoot = New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid()))
            $checkout = Join-Path $caseRoot 'checkout'
            Copy-Item -LiteralPath $bundle.ResolvedPath -Destination $checkout -Recurse -Force
            $app = Join-Path $checkout 'azure/function-app'
            $zip = Join-Path $caseRoot 'source.zip'
            function git {
                if (($args -join ' ') -ne "-C $checkout rev-parse HEAD") { throw 'Unexpected Git operation.' }
                $global:LASTEXITCODE = 0
                $bundle.Commit
            }
        }

        It 'packages only runtime files and newly staged Az.Accounts from a dirty checkout' {
            foreach ($path in 'local.settings.json', 'test/sample.json', '.vscode/settings.json', '.gitkeep',
                'scratch-notes.md', 'old.zip', 'ExportAndGenerate/notes.txt', 'Modules/Leftover/stale.psm1',
                'ExportAndGenerate/run.ps1') {
                $file = Join-Path $app $path
                New-Item -ItemType Directory -Path (Split-Path $file) -Force | Out-Null
                Set-Content -LiteralPath $file -Value 'synthetic leftover' -NoNewline
            }
            $result = & $script:publisher -BuildOnly -RepositoryPath $checkout -OutputPath $zip | Select-Object -Last 1
            (Get-FileHash -LiteralPath $zip).Hash | Should -Be $result.PackageSha256
            $archive = [IO.Compression.ZipFile]::OpenRead($zip)
            try {
                $names = @($archive.Entries | Where-Object Name | ForEach-Object FullName)
                # Compress-Archive omits the dotfile on Unix.
                @($names | Where-Object { $_ -cne '.funcignore' } | Sort-Object) | Should -BeExactly @(
                    'ExportAndGenerate/function.json'
                    'ExportAndGenerate/run.ps1'
                    'host.json'
                    'Modules/Az.Accounts/5.5.0/Az.Accounts.psd1'
                    1..4 | ForEach-Object { "Modules/Az.Accounts/5.5.0/fixture$_.txt" }
                    'profile.ps1'
                    'requirements.psd1'
                )
                $manifest = Get-Content -LiteralPath $result.ManifestPath -Raw | ConvertFrom-Json
                $entry = $archive.GetEntry('ExportAndGenerate/run.ps1').Open()
                try { (Get-FileHash -InputStream $entry).Hash | Should -Be $manifest.functionAppEntryPointSha256 }
                finally { $entry.Dispose() }
            }
            finally { $archive.Dispose() }
            Get-Content -LiteralPath "$app/ExportAndGenerate/run.ps1" -Raw | Should -BeExactly 'synthetic leftover'
        }

        It 'fails before building when <_> is missing' -ForEach @(
            'host.json', 'profile.ps1', 'requirements.psd1', 'ExportAndGenerate/function.json'
        ) {
            Remove-Item -LiteralPath (Join-Path $app $_)
            { & $script:publisher -BuildOnly -RepositoryPath $checkout -OutputPath $zip } |
                Should -Throw "*Required Function App input*$_*"
            Test-Path -LiteralPath $zip | Should -BeFalse
            Test-Path -LiteralPath "$caseRoot/source.manifest.json" | Should -BeFalse
        }
    }

    It 'rejects changed released package bytes before publication' {
        try {
            Add-Content -LiteralPath $script:functionPackage -Value 'tampered'
            & {
                function git { throw 'Git must not be used for a tampered release package.' }
                { & $script:publisher -BuildOnly } | Should -Throw '*does not match*'
            }
        }
        finally {
            Copy-Item -LiteralPath $script:originalFunctionPackage -Destination $script:functionPackage -Force
        }
    }

    It 'rejects changed archive bytes before extracting source' {
        Add-Content -LiteralPath $script:archive -Value 'tampered'
        & {
            function git { throw 'Git must not be used for a tampered default bundle.' }
            { & $script:resolver } | Should -Throw '*failed size or SHA-256 verification*'
        }
    }
}
