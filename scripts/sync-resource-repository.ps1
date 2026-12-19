[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[a-z0-9][a-z0-9-]*$')]
    [string] $ResourceType,

    [Parameter(Mandatory)]
    [string] $ResourceRepositoryPath,

    [Parameter(Mandatory)]
    [string] $CommonRepositoryPath,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string] $AzureOrganization,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string] $AzureProject,

    [string] $RepositoryMapPath = (Join-Path $CommonRepositoryPath 'repository-map.json'),

    [string] $AzureRepositoryBaseUrl,

    [string] $TargetBranch
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'repository-map-helpers.ps1')

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    throw 'Git is required to synchronize resource repositories.'
}
if ([string]::IsNullOrWhiteSpace($env:AZURE_DEVOPS_EXT_PAT)) {
    throw 'AZURE_DEVOPS_EXT_PAT is required to push the resource and common repository mirrors to Azure Repos.'
}

$targets = Get-RepositoryTargets -ResourceType $ResourceType -RepositoryMapPath $RepositoryMapPath -TargetBranch $TargetBranch
$resourcePath = (Resolve-Path -LiteralPath $ResourceRepositoryPath).Path
$resourceTerraformPath = Join-Path (Join-Path $resourcePath 'terraform') $ResourceType
if (-not (Test-Path -LiteralPath $resourceTerraformPath -PathType Container) -or
    -not (Get-ChildItem -LiteralPath $resourceTerraformPath -Filter '*.tf' -File)) {
    throw "Resource repository '$ResourceRepositoryPath' must contain Terraform configuration under 'terraform/$ResourceType'."
}
if (Test-Path -LiteralPath (Join-Path $resourceTerraformPath 'modules') -PathType Container) {
    throw "Independent resource repository '$ResourceRepositoryPath' must not contain a modules folder."
}
$resourceTerraformPath = (Resolve-Path -LiteralPath $resourceTerraformPath).Path
$commonPath = (Resolve-Path -LiteralPath $CommonRepositoryPath).Path
$branch = if ([string]::IsNullOrWhiteSpace($TargetBranch)) { $targets.Branch } else { $TargetBranch }
$resourceBranch = $targets.ResourceBranch
$resourceAzureName = [string]$targets.Resource.azureRepository
$commonAzureName = [string]$targets.CentralRepository.azureRepos.name
if ([string]::IsNullOrWhiteSpace($resourceAzureName) -or [string]::IsNullOrWhiteSpace($commonAzureName)) {
    throw "Repository map is missing the Azure Repos name for '$ResourceType' or the common repository."
}

foreach ($repositoryPath in @($resourcePath, $commonPath)) {
    & git -C $repositoryPath rev-parse --is-inside-work-tree *> $null
    if ($LASTEXITCODE -ne 0) {
        throw "Path '$repositoryPath' is not a Git working tree."
    }
}
if ([string]::IsNullOrWhiteSpace($AzureRepositoryBaseUrl)) {
    $organizationUrl = $AzureOrganization.TrimEnd('/')
    $projectPath = [Uri]::EscapeDataString($AzureProject)
    $AzureRepositoryBaseUrl = "$organizationUrl/$projectPath/_git"
}
$AzureRepositoryBaseUrl = $AzureRepositoryBaseUrl.TrimEnd('/')

function Get-AzureRepositoryUrl {
    param([Parameter(Mandatory)][string] $RepositoryName)

    "$AzureRepositoryBaseUrl/$([Uri]::EscapeDataString($RepositoryName))"
}

function Copy-ResourceFiles {
    param(
        [Parameter(Mandatory)][string] $SourcePath,
        [Parameter(Mandatory)][string] $DestinationPath
    )

    New-Item -ItemType Directory -Path $DestinationPath -Force | Out-Null
    $sourceFiles = @{}
    foreach ($file in Get-ChildItem -LiteralPath $SourcePath -File -Recurse -Force) {
        $relativePath = [IO.Path]::GetRelativePath($SourcePath, $file.FullName).Replace('\', '/')
        $topLevelSegment = $relativePath.Split('/')[0]
        if ($topLevelSegment -in @('.git', '.github', '.azure-pipelines', '.terraform')) {
            continue
        }
        $sourceFiles[$relativePath] = $file.FullName
    }

    foreach ($file in Get-ChildItem -LiteralPath $DestinationPath -File -Recurse -Force) {
        $relativePath = [IO.Path]::GetRelativePath($DestinationPath, $file.FullName).Replace('\', '/')
        if (-not $sourceFiles.ContainsKey($relativePath)) {
            Remove-Item -LiteralPath $file.FullName -Force
        }
    }

    foreach ($relativePath in $sourceFiles.Keys) {
        $destinationFile = Join-Path $DestinationPath ($relativePath.Replace('/', [IO.Path]::DirectorySeparatorChar))
        $destinationDirectory = Split-Path -Parent $destinationFile
        New-Item -ItemType Directory -Path $destinationDirectory -Force | Out-Null
        Copy-Item -LiteralPath $sourceFiles[$relativePath] -Destination $destinationFile -Force
    }
}

function Invoke-CommonPush {
    param(
        [Parameter(Mandatory)][string] $RepositoryPath,
        [Parameter(Mandatory)][string] $TargetBranch
    )

    for ($attempt = 1; $attempt -le 3; $attempt++) {
        & git -C $RepositoryPath push origin "HEAD:refs/heads/$TargetBranch"
        if ($LASTEXITCODE -eq 0) {
            return
        }
        if ($attempt -eq 3) {
            throw "Unable to push the common repository update to branch '$TargetBranch' after $attempt attempts."
        }

        & git -C $RepositoryPath fetch origin $TargetBranch
        if ($LASTEXITCODE -ne 0) {
            throw "Unable to fetch the latest common repository branch '$TargetBranch' after a rejected push."
        }
        & git -C $RepositoryPath rebase "origin/$TargetBranch"
        if ($LASTEXITCODE -ne 0) {
            & git -C $RepositoryPath rebase --abort *> $null
            throw "Unable to rebase the common repository update onto '$TargetBranch'. Resolve concurrent edits to '$ResourceType' and retry."
        }
    }
}

function Invoke-AzureMirrorPush {
    param(
        [Parameter(Mandatory)][string] $RepositoryPath,
        [Parameter(Mandatory)][string] $RemoteUrl,
        [Parameter(Mandatory)][string] $TargetBranch
    )

    $token = $env:AZURE_DEVOPS_EXT_PAT
    $encodedToken = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(":$token"))
    $priorGitConfig = @{
        Count  = $env:GIT_CONFIG_COUNT
        Key0   = $env:GIT_CONFIG_KEY_0
        Value0 = $env:GIT_CONFIG_VALUE_0
    }
    $env:GIT_CONFIG_COUNT = '1'
    $env:GIT_CONFIG_KEY_0 = 'http.extraheader'
    $env:GIT_CONFIG_VALUE_0 = "AUTHORIZATION: Basic $encodedToken"
    try {
        & git -C $RepositoryPath push $RemoteUrl "HEAD:refs/heads/$TargetBranch"
        if ($LASTEXITCODE -ne 0) {
            throw "Unable to update Azure Repos mirror '$RemoteUrl' on branch '$TargetBranch'. Ensure the mirror has no independent commits and the token has code write permission."
        }
    }
    finally {
        if ($null -eq $priorGitConfig.Count) {
            Remove-Item Env:\GIT_CONFIG_COUNT -ErrorAction SilentlyContinue
        }
        else {
            $env:GIT_CONFIG_COUNT = $priorGitConfig.Count
        }
        if ($null -eq $priorGitConfig.Key0) {
            Remove-Item Env:\GIT_CONFIG_KEY_0 -ErrorAction SilentlyContinue
        }
        else {
            $env:GIT_CONFIG_KEY_0 = $priorGitConfig.Key0
        }
        if ($null -eq $priorGitConfig.Value0) {
            Remove-Item Env:\GIT_CONFIG_VALUE_0 -ErrorAction SilentlyContinue
        }
        else {
            $env:GIT_CONFIG_VALUE_0 = $priorGitConfig.Value0
        }
    }
}

& git -C $commonPath fetch origin $branch
if ($LASTEXITCODE -ne 0) {
    throw "Unable to fetch common GitHub repository branch '$branch'."
}
& git -C $commonPath checkout -B $branch "origin/$branch"
if ($LASTEXITCODE -ne 0) {
    throw "Unable to check out common GitHub repository branch '$branch'."
}

$resourceDestination = Join-Path (Join-Path $commonPath 'terraform') $ResourceType
$existingMetadataVersion = $null
$existingMetadata = $null
$commonMetadataPath = Join-Path $resourceDestination 'metadata.json'
if (Test-Path -LiteralPath $commonMetadataPath -PathType Leaf) {
    try {
        $existingMetadata = Get-Content -LiteralPath $commonMetadataPath -Raw | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "Unable to read common metadata '$commonMetadataPath': $($_.Exception.Message)"
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$existingMetadata.version)) {
        $existingMetadataVersion = [string]$existingMetadata.version
    }
}

Copy-ResourceFiles -SourcePath $resourceTerraformPath -DestinationPath $resourceDestination
$metadataPath = Join-Path $resourceDestination 'metadata.json'
if (-not (Test-Path -LiteralPath $metadataPath -PathType Leaf) -and $existingMetadata) {
    $existingMetadata | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $metadataPath -Encoding utf8
}
if (Test-Path -LiteralPath $metadataPath -PathType Leaf) {
    try {
        $metadata = Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "Unable to read synchronized metadata '$metadataPath': $($_.Exception.Message)"
    }
    if ($existingMetadataVersion) {
        $metadata.version = $existingMetadataVersion
    }
    $metadata | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $metadataPath -Encoding utf8
}

& git -C $commonPath add -- "terraform/$ResourceType"
if ($LASTEXITCODE -ne 0) {
    throw "Unable to stage '$ResourceType' in the common repository."
}
& git -C $commonPath diff --cached --quiet -- "terraform/$ResourceType"
$diffExitCode = $LASTEXITCODE
if ($diffExitCode -gt 1) {
    throw "Unable to inspect staged changes for '$ResourceType'."
}

if ($diffExitCode -eq 1) {
    & git -C $commonPath config user.name 'Resource Repository Synchronizer'
    if ($LASTEXITCODE -ne 0) { throw 'Unable to configure the common repository Git author name.' }
    & git -C $commonPath config user.email 'resource-repository-sync@users.noreply.github.com'
    if ($LASTEXITCODE -ne 0) { throw 'Unable to configure the common repository Git author email.' }
    & git -C $commonPath commit --quiet -m "sync: update $ResourceType from its resource repository"
    if ($LASTEXITCODE -ne 0) { throw "Unable to commit synchronized '$ResourceType' source." }
    Invoke-CommonPush -RepositoryPath $commonPath -TargetBranch $branch
    Write-Output "Synchronized '$ResourceType' into the common GitHub repository."
}
else {
    Write-Output "The common GitHub repository already has the current '$ResourceType' source."
}

Invoke-AzureMirrorPush `
    -RepositoryPath $resourcePath `
    -RemoteUrl (Get-AzureRepositoryUrl -RepositoryName $resourceAzureName) `
    -TargetBranch $resourceBranch
Invoke-AzureMirrorPush `
    -RepositoryPath $commonPath `
    -RemoteUrl (Get-AzureRepositoryUrl -RepositoryName $commonAzureName) `
    -TargetBranch $branch

Write-Output "Updated Azure Repos mirrors for '$ResourceType' and the common repository."
