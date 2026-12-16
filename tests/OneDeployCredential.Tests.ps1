#Requires -Version 7.6

Describe 'Function App OneDeploy credential handling' {
    BeforeAll {
        $root = Split-Path $PSScriptRoot -Parent
        . (Join-Path $root 'scripts/Common-AzurePublish.ps1')
        $path = Join-Path $root 'scripts/Publish-FunctionAppPackage.ps1'
        $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$errors)
        if ($errors.Count) { throw "Unable to parse the publisher fixture: $errors" }
        foreach ($name in @('Publish-ReleasedPackageBlob','Invoke-FunctionAppOneDeploy')) {
            $function = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $false)
            . ([scriptblock]::Create($function.Extent.Text))
        }

        # These credential controls use a verified publisher target. The target guard
        # itself is exercised against inert responses in PublisherTarget.Tests.ps1.
        function Assert-PublishTarget { $fixture.TargetChecks++ }

        function az {
            $subscriptionIndex = [array]::IndexOf($args, '--subscription')
            if ($subscriptionIndex -lt 0 -or $args[$subscriptionIndex + 1] -cne $SubscriptionId) {
                throw 'The publisher did not bind the test command to the verified subscription.'
            }
            $commandArguments = [System.Collections.Generic.List[object]]::new()
            $commandArguments.AddRange($args)
            $commandArguments.RemoveRange($subscriptionIndex, 2)
            $global:LASTEXITCODE = 0
            if ($commandArguments[0] -eq 'storage' -and $commandArguments[1] -eq 'blob') {
                if ($commandArguments[2] -eq 'upload') { return }
                if ($commandArguments[2] -eq 'generate-sas') {
                    $global:LASTEXITCODE = $fixture.SasExitCode
                    return 'sp=r&sig=fixture%2Bprivate%2Fsignature'
                }
            }
            if ($commandArguments[0] -ne 'deployment' -or $commandArguments[1] -ne 'group' -or $commandArguments[2] -ne 'create') {
                throw "Unexpected test command: $args"
            }

            $template = $commandArguments[$commandArguments.IndexOf('--template-file') + 1]
            $parameters = $commandArguments[$commandArguments.IndexOf('--parameters') + 1].Substring(1)
            $fixture.Template = Get-Content -LiteralPath $template -Raw
            $fixture.Staging = Split-Path $parameters -Parent
            if (-not $IsWindows) {
                $fixture.StagingMode = [IO.File]::GetUnixFileMode($fixture.Staging)
            }
            $fixture.DeploymentAttempts++
            $fixture.DeploymentInput = (Get-Content -LiteralPath $parameters -Raw | ConvertFrom-Json).parameters.packageUri.value
            if ($fixture.DeploymentAttempts -le $fixture.Failures) { $global:LASTEXITCODE = 17 }
            return @($fixture.ErrorCode, "Fixture diagnostic: $($fixture.DeploymentInput)", 'Decoded signature: fixture+private/signature')
        }

        $SubscriptionId = '10000000-0000-4000-8000-000000000001'
        $releasedPackageFileName = 'released-package.zip'
        $fixtureUri = 'https://example.blob.core.windows.net/packages/released-package.zip?sp=r&sig=fixture%2Bprivate%2Fsignature'
    }

    BeforeEach {
        $fixture = @{ TargetChecks = 0; SasExitCode = 0; DeploymentAttempts = 0; Failures = 0; ErrorCode = '' }
    }

    It 'keeps failed token generation output private' {
        $fixture.SasExitCode = 19
        $failure = $null
        try {
            Publish-ReleasedPackageBlob -StorageAccountName example -ContainerName packages -ContainerUri 'https://example.blob.core.windows.net/packages' -PackagePath fake.zip | Out-Null
        }
        catch { $failure = $_.Exception.Message }
        $fixture.TargetChecks | Should -Be 2
        $failure | Should -Match 'Generating a read-only SAS.*19'
        $failure | Should -Not -Match 'fixture%2Bprivate%2Fsignature'
    }

    It 'protects the parameter and diagnostics during <Outcome>' -ForEach @(
        @{ Outcome = 'success'; ErrorCode = ''; Failures = 0; Attempts = 1 }
        @{ Outcome = 'retry then success'; ErrorCode = 'BadGatewayConnection'; Failures = 1; Attempts = 2 }
        @{ Outcome = 'retry exhaustion'; ErrorCode = 'InaccessibleStorageException'; Failures = 5; Attempts = 5 }
    ) {
        Mock Start-Sleep { }
        $fixture.ErrorCode = $ErrorCode
        $fixture.Failures = $Failures
        $output = [Collections.Generic.List[object]]::new()
        $publish = {
            Invoke-FunctionAppOneDeploy -PackageUri $fixtureUri -ResourceGroupName rg -FunctionAppName fn |
                ForEach-Object { $output.Add($_) }
        }
        if ($Outcome -eq 'retry exhaustion') { $publish | Should -Throw '*attempt 5/5*' }
        else { & $publish }

        $fixture.DeploymentInput | Should -BeExactly $fixtureUri
        $fixture.Template | Should -Match '(?m)^@secure\(\)\s+param packageUri string\r?$'
        if (-not $IsWindows) { $fixture.StagingMode | Should -Be ([IO.UnixFileMode]448) }
        $diagnostics = $output | Out-String
        $diagnostics | Should -Match 'Fixture diagnostic:'
        $diagnostics | Should -Not -Match 'fixture%2Bprivate%2Fsignature|fixture\+private/signature'
        $fixture.DeploymentAttempts | Should -Be $Attempts
        $fixture.TargetChecks | Should -Be $Attempts
        Should -Invoke Start-Sleep -Times ($Attempts - 1) -Exactly
        $fixture.Staging | Should -Not -Exist
    }
}
