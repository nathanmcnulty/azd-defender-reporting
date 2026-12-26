#Requires -Version 7.6

[CmdletBinding()]
param(
    [string]$SubscriptionId,
    [string]$TenantId,
    [string]$ResourceGroupName,
    [string]$FunctionAppName,
    [string]$RepositoryPath = $env:DEFENDER_REPORTING_PATH,
    [string]$RepositoryUrl = $env:DEFENDER_REPORTING_REPO,
    [string]$Ref = $env:DEFENDER_REPORTING_REF,
    [string]$OutputPath = (Join-Path (Split-Path -Path $PSScriptRoot -Parent) '.local\artifacts\function-app-package\defender-reporting-function-app.zip'),
    [string]$MetadataPath,
    [switch]$BuildOnly,
    [switch]$RebuildFromSource,
    [switch]$SkipTemplatePublish
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'Common-AzurePublish.ps1')

$requiredManifestFields = @(
    'packagePath',
    'packageSha256',
    'packageSizeBytes',
    'functionAppEntryPointFingerprint',
    'sharedHelpersFingerprint',
    'stagedAzAccountsModule'
)

$releasedPackageFileName = 'released-package.zip'

function Get-DefaultMetadataPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$PackagePath
    )

    $directory = Split-Path -Path $PackagePath -Parent
    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($PackagePath)
    return Join-Path $directory ($baseName + '.manifest.json')
}

function Assert-ManifestField {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        $Manifest,
        [Parameter(Mandatory = $true)]
        [string]$FieldName
    )

    if (-not $Manifest.PSObject.Properties.Match($FieldName)) {
        throw "Upstream manifest is missing required field '$FieldName'."
    }

    $value = $Manifest.$FieldName
    if (($null -eq $value) -or ($value -is [string] -and [string]::IsNullOrWhiteSpace($value))) {
        throw "Upstream manifest field '$FieldName' is empty."
    }
}

function Get-FunctionAppDeploymentStorage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ResourceGroupName,
        [Parameter(Mandatory = $true)]
        [string]$FunctionAppName
    )

    $resource = Get-AzCliJson -Arguments @(
        'resource', 'show',
        '--resource-group', $ResourceGroupName,
        '--resource-type', 'Microsoft.Web/sites',
        '--name', $FunctionAppName,
        '--api-version', '2024-04-01',
        '--query', '{id:id,deploymentContainerUrl:properties.functionAppConfig.deployment.storage.value}',
        '--output', 'json'
    )

    if ($null -eq $resource -or [string]::IsNullOrWhiteSpace([string]$resource.deploymentContainerUrl)) {
        throw "Function App '$FunctionAppName' does not expose functionAppConfig.deployment.storage.value. The Flex Consumption deployment container is missing."
    }

    Assert-PublishResourceId -Resource $resource -ResourceGroupName $ResourceGroupName -ResourceType 'Microsoft.Web/sites' -Name $FunctionAppName
    $deploymentContainerUri = [System.Uri]::new([string]$resource.deploymentContainerUrl)
    if ($deploymentContainerUri.Scheme -cne 'https' -or $deploymentContainerUri.Host -notmatch '\A[a-z0-9]{3,24}\.blob\.core\.windows\.net\z' -or
        $deploymentContainerUri.Port -ne 443 -or $deploymentContainerUri.Query -or $deploymentContainerUri.Fragment -or $deploymentContainerUri.UserInfo -or
        $deploymentContainerUri.AbsolutePath -notmatch '\A/[a-z0-9][a-z0-9-]{1,61}[a-z0-9]\z') { throw 'Invalid deployment storage endpoint.' }
    $storageAccountName = $deploymentContainerUri.Host.Split('.')[0]
    Assert-PublishStorage -StorageAccountName $storageAccountName -ResourceGroupName $ResourceGroupName
    $containerName = $deploymentContainerUri.AbsolutePath.Trim('/')

    if ([string]::IsNullOrWhiteSpace($storageAccountName) -or [string]::IsNullOrWhiteSpace($containerName)) {
        throw "Unable to parse the Flex Consumption deployment container from '$($deploymentContainerUri.AbsoluteUri)'."
    }

    return [PSCustomObject]@{
        StorageAccountName = $storageAccountName
        ContainerName = $containerName
        ContainerUri = ('{0}://{1}/{2}' -f $deploymentContainerUri.Scheme, $deploymentContainerUri.Host, $containerName)
    }
}

function Stage-ReleasedPackage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$SourcePackagePath,
        [string]$DestinationDirectory = (Split-Path -Path $SourcePackagePath -Parent)
    )

    New-Item -Path $DestinationDirectory -ItemType Directory -Force | Out-Null
    $stagedPackagePath = Join-Path $DestinationDirectory $releasedPackageFileName
    if ((Resolve-AbsolutePath -Path $SourcePackagePath) -ne (Resolve-AbsolutePath -Path $stagedPackagePath)) {
        Copy-Item -LiteralPath $SourcePackagePath -Destination $stagedPackagePath -Force
    }

    return $stagedPackagePath
}

function Publish-ReleasedPackageBlob {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$StorageAccountName,
        [Parameter(Mandatory = $true)]
        [string]$ContainerName,
        [Parameter(Mandatory = $true)]
        [string]$ContainerUri,
        [Parameter(Mandatory = $true)]
        [string]$PackagePath
    )

    Assert-PublishTarget
    $uploadOutput = @(az storage blob upload --subscription $SubscriptionId `
        --auth-mode login `
        --account-name $StorageAccountName `
        --container-name $ContainerName `
        --name $releasedPackageFileName `
        --file $PackagePath `
        --overwrite true `
        --only-show-errors `
        --output none 2>&1)

    $uploadText = Get-TextFromProcessOutput -Output $uploadOutput
    if ($LASTEXITCODE -ne 0) {
        throw "Uploading '$releasedPackageFileName' to deployment storage failed. Ensure the signed-in principal has blob data access to '$StorageAccountName'. $uploadText"
    }

    $sasExpiry = (Get-Date).ToUniversalTime().AddHours(2).ToString('yyyy-MM-ddTHH:mmZ')
    Assert-PublishTarget
    $sasOutput = @(az storage blob generate-sas --subscription $SubscriptionId `
        --auth-mode login `
        --as-user `
        --account-name $StorageAccountName `
        --container-name $ContainerName `
        --name $releasedPackageFileName `
        --permissions r `
        --expiry $sasExpiry `
        --https-only `
        --output tsv 2>$null)
    $sasExitCode = $LASTEXITCODE
    if ($sasExitCode -ne 0) {
        throw "Generating a read-only SAS for '$releasedPackageFileName' failed with exit code $sasExitCode. Ensure the signed-in principal has blob data access to '$StorageAccountName'."
    }

    $sasToken = (Get-TextFromProcessOutput -Output $sasOutput).TrimStart('?')
    if ($sasToken -match '\s' -or $sasToken -notmatch '(?:^|&)sig=[^&?]+(?:&|$)') {
        throw "Azure CLI returned an invalid read-only SAS for '$releasedPackageFileName'."
    }

    return ('{0}/{1}?{2}' -f $ContainerUri.TrimEnd('/'), $releasedPackageFileName, $sasToken)
}

function Invoke-FunctionAppOneDeploy {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$PackageUri,
        [Parameter(Mandatory = $true)]
        [string]$ResourceGroupName,
        [Parameter(Mandatory = $true)]
        [string]$FunctionAppName
    )

    $packageAddress = [uri]$PackageUri
    $sasQuery = $packageAddress.Query.TrimStart('?')
    $sasSignature = [regex]::Match($sasQuery, '(?:^|&)sig=([^&]+)').Groups[1].Value
    $temporaryDirectory = [IO.Directory]::CreateTempSubdirectory('onedeploy-').FullName
    $maxAttempts = 5
    try {
        $templatePath = Join-Path $temporaryDirectory 'main.bicep'
        $parametersPath = Join-Path $temporaryDirectory 'main.parameters.json'
        @'
targetScope = 'resourceGroup'

param functionAppName string
@secure()
param packageUri string

resource oneDeploy 'Microsoft.Web/sites/extensions@2022-09-01' = {
  name: '${functionAppName}/onedeploy'
  properties: {
    packageUri: packageUri
    remoteBuild: false
    type: 'zip'
    async: false
    restart: true
    clean: true
  }
}
'@ | Set-Content -LiteralPath $templatePath -Encoding utf8

        @{
            '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
            contentVersion = '1.0.0.0'
            parameters = @{
                functionAppName = @{
                    value = $FunctionAppName
                }
                packageUri = @{
                    value = $PackageUri
                }
            }
        } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $parametersPath -Encoding utf8

        for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
            $deploymentName = 'onedeploy-{0}-{1}' -f $FunctionAppName, $attempt
            Assert-PublishTarget
            $deployOutput = @(az deployment group create --subscription $SubscriptionId `
                --resource-group $ResourceGroupName `
                --name $deploymentName `
                --template-file $templatePath `
                --parameters "@$parametersPath" `
                --only-show-errors `
                --output none 2>&1)

            $deployExitCode = $LASTEXITCODE
            $deployText = Get-TextFromProcessOutput -Output $deployOutput
            if (-not [string]::IsNullOrWhiteSpace($deployText)) {
                $safeDeployText = $deployText
                if ($sasQuery) {
                    $safeDeployText = $safeDeployText.Replace($PackageUri, $packageAddress.GetLeftPart([UriPartial]::Path))
                    $safeDeployText = $safeDeployText.Replace($sasQuery, '[redacted SAS]')
                    $safeDeployText = $safeDeployText -replace '(?i)\bsig(?:=|%3d)[^\s&"''<>]+', 'sig=[redacted]'
                    if ($sasSignature) {
                        $safeDeployText = $safeDeployText.Replace($sasSignature, '[redacted]', [StringComparison]::OrdinalIgnoreCase)
                        $safeDeployText = $safeDeployText.Replace([uri]::UnescapeDataString($sasSignature), '[redacted]')
                    }
                }
                foreach ($line in ($safeDeployText -split "`r?`n")) {
                    if (-not [string]::IsNullOrWhiteSpace($line)) {
                        Write-Output $line
                    }
                }
            }

            if ($deployExitCode -eq 0) {
                return
            }

            if ($attempt -lt $maxAttempts -and $deployText -match 'BadGatewayConnection|Bad Gateway') {
                Start-Sleep -Seconds (5 * $attempt)
                continue
            }

            if ($attempt -lt $maxAttempts -and $deployText -match 'InaccessibleStorageException|BlobUploadFailed|403|inaccessible') {
                Start-Sleep -Seconds (60 * $attempt)
                continue
            }

            if ($attempt -lt $maxAttempts -and $deployText -match 'another deployment is in progress|Deployment was cancelled and another deployment is in progress') {
                Start-Sleep -Seconds (20 * $attempt)
                continue
            }

            throw "Function App OneDeploy failed for '$FunctionAppName' (attempt $attempt/$maxAttempts)."
        }
    }
    finally {
        Remove-Item -LiteralPath $temporaryDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }

    throw "Function App OneDeploy failed for '$FunctionAppName' after $maxAttempts attempt(s)."
}

$resolvedOutputPath = Resolve-AbsolutePath -Path $OutputPath
$resolvedMetadataPath = if ([string]::IsNullOrWhiteSpace($MetadataPath)) {
    Get-DefaultMetadataPath -PackagePath $resolvedOutputPath
}
else {
    Resolve-AbsolutePath -Path $MetadataPath
}

$upstreamRepo = & (Join-Path $PSScriptRoot 'Resolve-UpstreamRepo.ps1') `
    -RepositoryUrl $RepositoryUrl `
    -Ref $Ref `
    -RepositoryPath $RepositoryPath

$useReleasedPackage = $upstreamRepo.Source -eq 'bundled-release' -and -not $RebuildFromSource
if ($useReleasedPackage) {
    $repoRoot = Split-Path $PSScriptRoot -Parent
    $resolvedMetadataPath = Join-Path $repoRoot 'contracts\released-function-app.json'
    $manifest = Get-Content -LiteralPath $resolvedMetadataPath -Raw -ErrorAction Stop | ConvertFrom-Json
    if ([string]$manifest.sourceCommit -ne [string]$upstreamRepo.Commit -or [int]$manifest.schemaVersion -ne 1 -or
        [string]$manifest.packagePath -ne 'vendor/function-app-package.zip') {
        throw 'Released Function App package metadata does not match the bundled source lock.'
    }
    $resolvedPackagePath = Join-Path $repoRoot ([string]$manifest.packagePath)
    Write-Output ("Using SHA-256-locked Function App release package for upstream commit {0}." -f $upstreamRepo.Commit)
}
else {
    $buildScriptPath = Join-Path $upstreamRepo.ResolvedPath 'build\Build-FunctionAppPackage.ps1'
    if (-not (Test-Path -LiteralPath $buildScriptPath -PathType Leaf)) {
        throw "Required upstream package script was not found: $buildScriptPath"
    }
    Write-Output ("Resolved upstream repo: {0} ({1})" -f $upstreamRepo.ResolvedPath, $upstreamRepo.Commit)
    Write-Output ("Building Function App package with upstream script: {0}" -f $buildScriptPath)
    New-Item -Path (Split-Path -Path $resolvedOutputPath -Parent) -ItemType Directory -Force | Out-Null
    New-Item -Path (Split-Path -Path $resolvedMetadataPath -Parent) -ItemType Directory -Force | Out-Null
    # The upstream builder packages the whole Function directory, including ignored
    # files. Give it a fresh tree so local settings and prior outputs never enter it.
    $app = Join-Path $upstreamRepo.ResolvedPath 'azure/function-app'
    $inputs = @('host.json', 'profile.ps1', 'requirements.psd1', 'ExportAndGenerate/function.json')
    $requiredFiles = $inputs + 'ExportAndGenerate/run.ps1'
    $prebuilt = -not (Test-Path -LiteralPath (Join-Path $upstreamRepo.ResolvedPath 'build/azure/Build-FunctionApp.ps1') -PathType Leaf)
    if ($prebuilt) { $inputs = $requiredFiles }
    if (Test-Path -LiteralPath (Join-Path $app '.funcignore') -PathType Leaf) { $inputs += '.funcignore' }

    $stage = [IO.Directory]::CreateTempSubdirectory('function-source-').FullName
    try {
        $payload = Join-Path $stage 'azure/function-app'
        New-Item -ItemType Directory -Path (Join-Path $payload 'ExportAndGenerate') -Force | Out-Null
        foreach ($name in $inputs) {
            $file = Join-Path $app $name
            if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
                throw "Required Function App input is missing: $name"
            }
            Copy-Item -LiteralPath $file -Destination (Join-Path $payload $name) -Force
        }
        if ($prebuilt) {
            # Upstream also accepts releases with a generated entry point and staged module.
            New-Item -ItemType Directory -Path (Join-Path $payload 'Modules') | Out-Null
            Copy-Item -LiteralPath (Join-Path $app 'Modules/Az.Accounts') -Destination (Join-Path $payload 'Modules') -Recurse -Force
        }
        foreach ($directory in 'build', 'src') {
            $path = Join-Path $upstreamRepo.ResolvedPath $directory
            if (Test-Path -LiteralPath $path -PathType Container) {
                Copy-Item -LiteralPath $path -Destination $stage -Recurse -Force
            }
        }
        & (Join-Path $stage 'build/Build-FunctionAppPackage.ps1') -OutputPath $resolvedOutputPath -MetadataPath $resolvedMetadataPath
    }
    finally {
        Remove-Item -LiteralPath $stage -Recurse -Force
    }
    if (-not (Test-Path -LiteralPath $resolvedMetadataPath -PathType Leaf)) {
        throw "Upstream package manifest was not created: $resolvedMetadataPath"
    }
    $manifest = Get-Content -LiteralPath $resolvedMetadataPath -Raw | ConvertFrom-Json
    $resolvedPackagePath = Resolve-AbsolutePath -Path ([string]$manifest.packagePath)
}
foreach ($field in $requiredManifestFields) {
    Assert-ManifestField -Manifest $manifest -FieldName $field
}
if (-not (Test-Path -LiteralPath $resolvedPackagePath -PathType Leaf)) {
    throw "Manifest packagePath does not exist: $resolvedPackagePath"
}

$actualHash = (Get-FileHash -LiteralPath $resolvedPackagePath -Algorithm SHA256).Hash.ToLowerInvariant()
$expectedHash = ([string]$manifest.packageSha256).ToLowerInvariant()
if ($actualHash -ne $expectedHash) {
    throw "Manifest packageSha256 does not match the built package at '$resolvedPackagePath'."
}

$packageInfo = Get-Item -LiteralPath $resolvedPackagePath
if ([int64]$manifest.packageSizeBytes -ne $packageInfo.Length) {
    throw "Manifest packageSizeBytes does not match the built package at '$resolvedPackagePath'."
}

if (-not $useReleasedPackage) {
    # Check the actual build artifact before either publication or lock refresh.
    $archive = [IO.Compression.ZipFile]::OpenRead($resolvedPackagePath)
    try {
        $members = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($entry in $archive.Entries) {
            if (-not $entry.Name) { continue }
            $name = $entry.FullName
            $moduleFile = $name.StartsWith('Modules/Az.Accounts/', [StringComparison]::Ordinal)
            if (-not $members.Add($name) -or ($name -cnotin $requiredFiles -and $name -cne '.funcignore' -and -not $moduleFile)) {
                throw "Unexpected Function App package member: $name"
            }
        }
        foreach ($name in $requiredFiles) {
            if (-not $members.Contains($name)) {
                throw "Missing Function App package member: $name"
            }
        }
        if (-not ($members -cmatch '^Modules/Az\.Accounts/(?:[^/]+/)?Az\.Accounts\.psd1$')) {
            throw 'Missing packaged Az.Accounts module manifest.'
        }
    }
    finally { $archive.Dispose() }
}

$result = [PSCustomObject]@{
    UpstreamRepositoryPath = $upstreamRepo.ResolvedPath
    UpstreamCommit = $upstreamRepo.Commit
    PackagePath = $resolvedPackagePath
    ManifestPath = $resolvedMetadataPath
    PackageSha256 = $manifest.packageSha256
    PackageSizeBytes = $manifest.packageSizeBytes
    FunctionAppEntryPointFingerprint = $manifest.functionAppEntryPointFingerprint
    SharedHelpersFingerprint = $manifest.sharedHelpersFingerprint
}

if ($BuildOnly) {
    $result
    return
}

Initialize-PublishTarget -SubscriptionId $SubscriptionId -TenantId $TenantId
$SubscriptionId = $script:PublishTarget.SubscriptionId
$TenantId = $script:PublishTarget.TenantId

if ([string]::IsNullOrWhiteSpace($ResourceGroupName) -or [string]::IsNullOrWhiteSpace($FunctionAppName)) {
    throw 'ResourceGroupName and FunctionAppName are required unless -BuildOnly is specified.'
}

if (-not (Get-Command -Name 'az' -ErrorAction SilentlyContinue)) {
    throw 'Azure CLI (az) is required for Function App OneDeploy.'
}

$stagingDirectory = if ($useReleasedPackage) { Join-Path (Split-Path $PSScriptRoot -Parent) '.local\artifacts\function-app-package' } else { Split-Path $resolvedPackagePath -Parent }
$releasedPackagePath = Stage-ReleasedPackage -SourcePackagePath $resolvedPackagePath -DestinationDirectory $stagingDirectory
$deploymentStorage = Get-FunctionAppDeploymentStorage -ResourceGroupName $ResourceGroupName -FunctionAppName $FunctionAppName
$templatePublishResult = if ($SkipTemplatePublish) {
    [PSCustomObject]@{
        StorageAccountName = $deploymentStorage.StorageAccountName
        ContainerName = 'templates'
        PublisherContract = 'prepublished'
    }
}
else {
    @(& (Join-Path $PSScriptRoot 'Publish-TemplateAssets.ps1') -SubscriptionId $SubscriptionId -TenantId $TenantId `
        -StorageAccountName $deploymentStorage.StorageAccountName `
        -ResourceGroupName $ResourceGroupName `
        -RepositoryPath $upstreamRepo.ResolvedPath) | Where-Object {
        $_ -is [psobject] -and $_.PSObject.Properties.Match('ContainerName').Count -gt 0
    } | Select-Object -Last 1
}

if ($null -eq $templatePublishResult) {
    throw 'Publish-TemplateAssets.ps1 did not return the expected template publish result.'
}
$packageUri = Publish-ReleasedPackageBlob `
    -StorageAccountName $deploymentStorage.StorageAccountName `
    -ContainerName $deploymentStorage.ContainerName `
    -ContainerUri $deploymentStorage.ContainerUri `
    -PackagePath $releasedPackagePath

Write-Output ("Deploying Function App package '{0}' to {1}/{2} with OneDeploy..." -f $releasedPackagePath, $ResourceGroupName, $FunctionAppName)
Invoke-FunctionAppOneDeploy -PackageUri $packageUri -ResourceGroupName $ResourceGroupName -FunctionAppName $FunctionAppName

$result | Add-Member -NotePropertyName ReleasedPackagePath -NotePropertyValue $releasedPackagePath
$result | Add-Member -NotePropertyName PackageUri -NotePropertyValue ([System.Uri]::new($packageUri).GetLeftPart([System.UriPartial]::Path))
$result | Add-Member -NotePropertyName TemplatesContainerName -NotePropertyValue $templatePublishResult.ContainerName

$result
