[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    [string] $ResourceRoot = 'terraform',

    [string] $ResourceType,

    [string] $BaseRef,

    [Parameter(Mandatory)]
    [string] $Organization,

    [Parameter(Mandatory)]
    [string] $Project,

    [Parameter(Mandatory)]
    [string] $Feed,

    [switch] $CommitVersions,

    [switch] $CommitVersionsToGitHub,

    [ValidateRange(1, 100)]
    [int] $PatchLimit = 100,

    [ValidateRange(1, 100)]
    [int] $MinorLimit = 100,

    [string] $GitHubToken,

    [switch] $Force
)

$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrWhiteSpace($env:GH_TOKEN) -and
    [string]::IsNullOrWhiteSpace($env:GITHUB_TOKEN) -and
    -not [string]::IsNullOrWhiteSpace($GitHubToken)) {
    $env:GH_TOKEN = $GitHubToken
    $env:GITHUB_TOKEN = $GitHubToken
}
$repositoryRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$resourceRootPath = if ([IO.Path]::IsPathRooted($ResourceRoot)) {
    $ResourceRoot
}
else {
    Join-Path $repositoryRoot $ResourceRoot
}
if (-not (Test-Path -LiteralPath $resourceRootPath -PathType Container)) {
    throw "Resource root '$resourceRootPath' does not exist."
}
if ($CommitVersionsToGitHub -and -not $CommitVersions) {
    throw '-CommitVersionsToGitHub requires -CommitVersions.'
}
$resourceRootPath = (Resolve-Path -LiteralPath $resourceRootPath).Path

$metadataFiles = @(
    Get-ChildItem -LiteralPath $resourceRootPath -Directory |
        Where-Object { [string]::IsNullOrWhiteSpace($ResourceType) -or $_.Name -ceq $ResourceType } |
        ForEach-Object { Join-Path $_.FullName 'metadata.json' } |
        Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } |
        Get-Item |
        Sort-Object FullName
)
if ($metadataFiles.Count -eq 0) {
    if ([string]::IsNullOrWhiteSpace($ResourceType)) {
        throw "No metadata.json files were found under '$resourceRootPath'."
    }
    throw "Resource '$ResourceType' has no metadata.json under '$resourceRootPath'."
}

$forceInitialPublish = $false
if ([string]::IsNullOrWhiteSpace($BaseRef)) {
    $BaseRef = & git -C $repositoryRoot log -1 --format=%H --grep='^chore: update resource package versions'
    if ($LASTEXITCODE -ne 0) {
        throw 'Unable to find the previous resource version commit.'
    }

    if ([string]::IsNullOrWhiteSpace($BaseRef)) {
        $forceInitialPublish = $true
        $BaseRef = 'HEAD^'
    }
}

$changedMetadataPaths = [System.Collections.Generic.List[string]]::new()
$publishedCount = 0
foreach ($metadataFile in $metadataFiles) {
    $modulePath = Join-Path (Join-Path (Join-Path $repositoryRoot 'terraform') 'modules') $metadataFile.Directory.Name
    $additionalPaths = if (Test-Path -LiteralPath $modulePath -PathType Container) {
        @("terraform/modules/$($metadataFile.Directory.Name)")
    }
    else {
        @()
    }
    $bumpArguments = @{
        MetadataPath    = $metadataFile.FullName
        BaseRef         = $BaseRef
        AdditionalPaths = $additionalPaths
        PatchLimit      = $PatchLimit
        MinorLimit      = $MinorLimit
    }
    if ($forceInitialPublish) {
        $bumpArguments.Force = $true
    }

    $bumpResult = & (Join-Path $PSScriptRoot 'metadata-version-bump.ps1') @bumpArguments | ConvertFrom-Json
    if (-not $bumpResult.changed) {
        continue
    }
    $changedMetadataPaths.Add($bumpResult.metadataPath)
    Write-Output "Packaging $($bumpResult.resourceType)@$($bumpResult.version)"

    & (Join-Path $PSScriptRoot 'publish-universal-packages.ps1') `
        -PackagePath (Split-Path -Parent $metadataFile.FullName) `
        -Organization $Organization `
        -Project $Project `
        -Feed $Feed `
        -Force:$Force
    if ($LASTEXITCODE -ne 0) {
        throw "Publishing $($bumpResult.resourceType)@$($bumpResult.version) failed with exit code $LASTEXITCODE."
    }
    $publishedCount++
}

if ($CommitVersions -and $changedMetadataPaths.Count -gt 0) {
    $sourceBranch = $env:BUILD_SOURCEBRANCH
    if ([string]::IsNullOrWhiteSpace($sourceBranch) -or -not $sourceBranch.StartsWith('refs/heads/')) {
        throw 'Automatic metadata commits are only supported on a branch build (refs/heads/*).'
    }

    $githubRemoteUrl = $null
    $githubToken = $null
    if ($CommitVersionsToGitHub) {
        $githubToken = $env:GH_TOKEN
        if ([string]::IsNullOrWhiteSpace($githubToken)) {
            $githubToken = $env:GITHUB_TOKEN
        }
        if ([string]::IsNullOrWhiteSpace($githubToken)) {
            throw 'GitHub credentials are missing. Add the secret variable named githubToken to the PlatformCoreLZ variable group.'
        }

        $repositoryMapPath = Join-Path $repositoryRoot 'repository-map.json'
        if (-not (Test-Path -LiteralPath $repositoryMapPath -PathType Leaf)) {
            throw "Repository map '$repositoryMapPath' is required to resolve the canonical GitHub repository."
        }
        try {
            $repositoryMap = Get-Content -LiteralPath $repositoryMapPath -Raw | ConvertFrom-Json -ErrorAction Stop
        }
        catch {
            throw "Unable to read repository map '$repositoryMapPath': $($_.Exception.Message)"
        }
        $githubOwner = [string]$repositoryMap.centralRepository.github.owner
        $githubRepository = [string]$repositoryMap.centralRepository.github.name
        if ([string]::IsNullOrWhiteSpace($githubOwner) -or [string]::IsNullOrWhiteSpace($githubRepository)) {
            throw 'Repository map is missing the canonical GitHub owner or repository name.'
        }
        $githubRemoteUrl = "https://github.com/$githubOwner/$githubRepository.git"
    }

    & git -C $repositoryRoot config user.name 'Azure Pipelines'
    if ($LASTEXITCODE -ne 0) {
        throw 'Unable to configure the Git commit author.'
    }
    & git -C $repositoryRoot config user.email 'azure-pipelines@users.noreply.github.com'
    if ($LASTEXITCODE -ne 0) {
        throw 'Unable to configure the Git commit email.'
    }
    & git -C $repositoryRoot add -- $changedMetadataPaths.ToArray()
    if ($LASTEXITCODE -ne 0) {
        throw 'Unable to stage updated resource metadata.'
    }
    & git -C $repositoryRoot commit -m 'chore: update resource package versions [skip ci]'
    if ($LASTEXITCODE -ne 0) {
        throw 'Unable to commit updated resource metadata.'
    }
    if ($CommitVersionsToGitHub) {
        $encodedToken = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("x-access-token:$githubToken"))
        $priorGitConfig = @{
            Count  = $env:GIT_CONFIG_COUNT
            Key0   = $env:GIT_CONFIG_KEY_0
            Value0 = $env:GIT_CONFIG_VALUE_0
        }
        $env:GIT_CONFIG_COUNT = '1'
        $env:GIT_CONFIG_KEY_0 = 'http.https://github.com/.extraheader'
        $env:GIT_CONFIG_VALUE_0 = "AUTHORIZATION: Basic $encodedToken"
        try {
            & git -C $repositoryRoot push $githubRemoteUrl "HEAD:$sourceBranch"
            if ($LASTEXITCODE -ne 0) {
                throw "Unable to push updated metadata to canonical GitHub branch '$sourceBranch'."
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
    else {
        & git -C $repositoryRoot push origin "HEAD:$sourceBranch"
        if ($LASTEXITCODE -ne 0) {
            throw "Unable to push updated metadata to '$sourceBranch'. Ensure the pipeline identity has repository write permission."
        }
    }
}

if ($publishedCount -eq 0) {
    Write-Output 'No resource changes were found; no packages were published.'
}
else {
    Write-Output "Published $publishedCount changed resource package(s)."
}
