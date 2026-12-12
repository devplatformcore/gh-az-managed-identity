[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string] $Organization,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string] $Project,

    [string] $GitHubOwner,

    [string] $GitHubServiceConnection = 'SPN-GITHUB-PLATFORMCORE-01',

    [string] $GitHubToken,

    [string] $ResourceRoot = (Join-Path (Join-Path $PSScriptRoot '..') 'terraform'),

    [string] $RepositoryMapPath = (Join-Path (Join-Path $PSScriptRoot '..') 'repository-map.json'),

    [switch] $PushCatalog
)

$ErrorActionPreference = 'Stop'
$resolvedGitHubToken = [string]$GitHubToken
if ([string]::IsNullOrWhiteSpace($resolvedGitHubToken) -or
    $resolvedGitHubToken -match '^\$\([^)]+\)$') {
    $resolvedGitHubToken = $env:GH_TOKEN
}
if ([string]::IsNullOrWhiteSpace($resolvedGitHubToken) -or
    $resolvedGitHubToken -match '^\$\([^)]+\)$') {
    $resolvedGitHubToken = $env:GITHUB_TOKEN
}
if ([string]::IsNullOrWhiteSpace($resolvedGitHubToken) -or
    $resolvedGitHubToken -match '^\$\([^)]+\)$') {
    throw 'GitHub credentials are missing. Configure the githubToken secret in the PlatformCoreLZ variable group and pass it through GH_TOKEN or -GitHubToken.'
}
$env:GH_TOKEN = $resolvedGitHubToken
$env:GITHUB_TOKEN = $resolvedGitHubToken
if ([string]::IsNullOrWhiteSpace($env:AZURE_DEVOPS_EXT_PAT)) {
    throw 'Set AZURE_DEVOPS_EXT_PAT to an Azure DevOps token with repository create and code write permissions.'
}

$repositoryMapPath = (Resolve-Path -LiteralPath $RepositoryMapPath).Path
$repositoryRoot = Split-Path -Parent $repositoryMapPath
if ([IO.Path]::IsPathRooted($ResourceRoot)) {
    $resourceRootPath = (Resolve-Path -LiteralPath $ResourceRoot).Path
}
else {
    $resourceRootPath = (Resolve-Path -LiteralPath (Join-Path $repositoryRoot $ResourceRoot)).Path
}

$registrationOutput = @(
    & (Join-Path $PSScriptRoot 'register-terraform-resources.ps1') `
        -ResourceRoot $resourceRootPath `
        -RepositoryMapPath $repositoryMapPath
)
try {
    $registration = ($registrationOutput -join [Environment]::NewLine) | ConvertFrom-Json -ErrorAction Stop
}
catch {
    throw "Resource registration returned invalid output: $($_.Exception.Message)"
}

$repositoryMap = Get-Content -LiteralPath $repositoryMapPath -Raw | ConvertFrom-Json -ErrorAction Stop
$commonBranch = [string]$repositoryMap.branch
if ($commonBranch -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
    throw "Repository map '$RepositoryMapPath' must define a valid common branch."
}

$changedPaths = @($registration.changedPaths)
if ($changedPaths.Count -gt 0) {
    if (-not $PushCatalog) {
        throw "New resource metadata or repository mappings were written. Rerun with -PushCatalog so the common GitHub repository receives the catalog before resource repositories are initialized."
    }

    & git -C $repositoryRoot rev-parse --is-inside-work-tree *> $null
    if ($LASTEXITCODE -ne 0) {
        throw "Path '$repositoryRoot' is not a Git working tree."
    }
    $currentBranch = (& git -C $repositoryRoot rev-parse --abbrev-ref HEAD).Trim()
    if ($LASTEXITCODE -ne 0 -or $currentBranch -ne $commonBranch) {
        throw "Catalog updates must be pushed from the common repository's '$commonBranch' branch; current branch is '$currentBranch'."
    }

    & git -C $repositoryRoot add -- $changedPaths
    if ($LASTEXITCODE -ne 0) {
        throw 'Unable to stage discovered resource metadata and repository mappings.'
    }
    & git -C $repositoryRoot diff --cached --quiet -- $changedPaths
    $stagedChanges = $LASTEXITCODE
    if ($stagedChanges -gt 1) {
        throw 'Unable to inspect staged resource catalog changes.'
    }
    if ($stagedChanges -eq 1) {
        & git -C $repositoryRoot config user.name 'Resource Repository Provisioner'
        if ($LASTEXITCODE -ne 0) { throw 'Unable to configure the resource catalog commit author name.' }
        & git -C $repositoryRoot config user.email 'resource-repository-provisioner@users.noreply.github.com'
        if ($LASTEXITCODE -ne 0) { throw 'Unable to configure the resource catalog commit author email.' }
        & git -C $repositoryRoot commit --quiet -m 'chore: register Terraform resources [skip ci]'
        if ($LASTEXITCODE -ne 0) { throw 'Unable to commit discovered resource metadata and mappings.' }

        $token = $env:GH_TOKEN
        if ([string]::IsNullOrWhiteSpace($token)) {
            $token = $env:GITHUB_TOKEN
        }
        $encodedToken = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("x-access-token:$token"))
        $priorConfigCountValue = $env:GIT_CONFIG_COUNT
        $priorConfigCount = 0
        if (-not [string]::IsNullOrWhiteSpace($priorConfigCountValue)) {
            $priorConfigCount = [int]$priorConfigCountValue
        }
        $tokenConfigIndex = $priorConfigCount
        $env:GIT_CONFIG_COUNT = [string]($priorConfigCount + 1)
        Set-Item "Env:GIT_CONFIG_KEY_$tokenConfigIndex" 'http.https://github.com/.extraheader'
        Set-Item "Env:GIT_CONFIG_VALUE_$tokenConfigIndex" "AUTHORIZATION: Basic $encodedToken"
        try {
            & git -C $repositoryRoot push origin "HEAD:refs/heads/$commonBranch"
            if ($LASTEXITCODE -ne 0) {
                throw "Unable to push the resource catalog to canonical GitHub branch '$commonBranch'."
            }
        }
        finally {
            Remove-Item "Env:GIT_CONFIG_KEY_$tokenConfigIndex" -ErrorAction SilentlyContinue
            Remove-Item "Env:GIT_CONFIG_VALUE_$tokenConfigIndex" -ErrorAction SilentlyContinue
            if ($null -eq $priorConfigCountValue) {
                Remove-Item Env:\GIT_CONFIG_COUNT -ErrorAction SilentlyContinue
            }
            else {
                $env:GIT_CONFIG_COUNT = $priorConfigCountValue
            }
        }
    }
}

$owner = $GitHubOwner
if ([string]::IsNullOrWhiteSpace($owner)) {
    $owner = [string]$repositoryMap.centralRepository.github.owner
}
if ([string]::IsNullOrWhiteSpace($owner)) {
    throw 'GitHub owner is required; set it in repository-map.json or pass -GitHubOwner.'
}

function Invoke-FastForwardAzureMirror {
    param(
        [Parameter(Mandatory)][string] $RepositoryPath,
        [Parameter(Mandatory)][string] $RemoteUrl,
        [Parameter(Mandatory)][string] $TargetBranch,
        [Parameter(Mandatory)][string] $MirrorName
    )

    $remoteHeads = @(& git -C $RepositoryPath ls-remote $RemoteUrl "refs/heads/$TargetBranch")
    if ($LASTEXITCODE -ne 0) {
        throw "Unable to inspect Azure Repos mirror '$MirrorName' on branch '$TargetBranch'."
    }

    if ($remoteHeads.Count -gt 0) {
        $remoteSha = ([string]$remoteHeads[0]).Split()[0]
        if ([string]::IsNullOrWhiteSpace($remoteSha)) {
            throw "Unable to resolve the Azure Repos mirror commit for '$MirrorName'."
        }
        & git -C $RepositoryPath fetch $RemoteUrl "refs/heads/${TargetBranch}:refs/remotes/azure-mirror/$TargetBranch"
        if ($LASTEXITCODE -ne 0) {
            throw "Unable to fetch Azure Repos mirror '$MirrorName' on branch '$TargetBranch'."
        }
        & git -C $RepositoryPath merge-base --is-ancestor "refs/remotes/azure-mirror/$TargetBranch" HEAD
        if ($LASTEXITCODE -ne 0) {
            throw "Azure Repos mirror '$MirrorName' has independent commits on '$TargetBranch'. Reconcile it manually or resync it from the canonical repository instead of overwriting it."
        }
    }

    & git -C $RepositoryPath push $RemoteUrl "HEAD:refs/heads/$TargetBranch"
    if ($LASTEXITCODE -ne 0) {
        throw "Unable to update Azure Repos mirror '$MirrorName' on branch '$TargetBranch'."
    }
}

foreach ($resourceType in @($registration.resourceTypes)) {
    $resourceSourcePath = Join-Path $resourceRootPath $resourceType
    $resourceEntry = @($repositoryMap.resources | Where-Object { $_.resourceType -ceq $resourceType })
    if ($resourceEntry.Count -ne 1) {
        throw "Resource '$resourceType' must have exactly one repository map entry after registration."
    }
    $resourceBranch = [string]$resourceEntry[0].branch
    if ([string]::IsNullOrWhiteSpace($resourceBranch)) {
        $resourceBranch = $commonBranch
    }

    & (Join-Path $PSScriptRoot 'ensure-azure-repos.ps1') `
        -ResourceType $resourceType `
        -Organization $Organization `
        -Project $Project `
        -RepositoryMapPath $repositoryMapPath `
        -CreateMissing

    & (Join-Path $PSScriptRoot 'ensure-github-repositories.ps1') `
        -ResourceType $resourceType `
        -RepositoryMapPath $repositoryMapPath `
        -GitHubOwner $owner `
        -ResourceSourcePath $resourceSourcePath `
        -GitHubServiceConnection $GitHubServiceConnection `
        -GitHubToken $resolvedGitHubToken `
        -CreateMissing

    $githubRemoteUrl = "https://github.com/$owner/$([string]$resourceEntry[0].githubRepository).git"
    $azureRemoteUrl = "$($Organization.TrimEnd('/'))/$([Uri]::EscapeDataString($Project))/_git/$([Uri]::EscapeDataString([string]$resourceEntry[0].azureRepository))"
    $temporaryRepository = Join-Path ([IO.Path]::GetTempPath()) "resource-mirror-$([guid]::NewGuid().ToString('N'))"
    $priorCount = $env:GIT_CONFIG_COUNT
    $priorKey = $env:GIT_CONFIG_KEY_0
    $priorValue = $env:GIT_CONFIG_VALUE_0
    try {
        $githubToken = if ([string]::IsNullOrWhiteSpace($env:GH_TOKEN)) { $env:GITHUB_TOKEN } else { $env:GH_TOKEN }
        $githubCredential = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("x-access-token:$githubToken"))
        $env:GIT_CONFIG_COUNT = '1'
        $env:GIT_CONFIG_KEY_0 = 'http.extraheader'
        $env:GIT_CONFIG_VALUE_0 = "AUTHORIZATION: Basic $githubCredential"
        & git clone --quiet --single-branch --branch $resourceBranch $githubRemoteUrl $temporaryRepository
        if ($LASTEXITCODE -ne 0) {
            throw "Unable to clone GitHub resource repository '$owner/$([string]$resourceEntry[0].githubRepository)'."
        }

        $azureCredential = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(":$env:AZURE_DEVOPS_EXT_PAT"))
        $env:GIT_CONFIG_VALUE_0 = "AUTHORIZATION: Basic $azureCredential"
        Invoke-FastForwardAzureMirror `
            -RepositoryPath $temporaryRepository `
            -RemoteUrl $azureRemoteUrl `
            -TargetBranch $resourceBranch `
            -MirrorName ([string]$resourceEntry[0].azureRepository)
    }
    finally {
        if (Test-Path -LiteralPath $temporaryRepository) {
            Remove-Item -LiteralPath $temporaryRepository -Recurse -Force
        }
        if ($null -eq $priorCount) {
            Remove-Item Env:\GIT_CONFIG_COUNT -ErrorAction SilentlyContinue
        }
        else {
            $env:GIT_CONFIG_COUNT = $priorCount
        }
        if ($null -eq $priorKey) {
            Remove-Item Env:\GIT_CONFIG_KEY_0 -ErrorAction SilentlyContinue
        }
        else {
            $env:GIT_CONFIG_KEY_0 = $priorKey
        }
        if ($null -eq $priorValue) {
            Remove-Item Env:\GIT_CONFIG_VALUE_0 -ErrorAction SilentlyContinue
        }
        else {
            $env:GIT_CONFIG_VALUE_0 = $priorValue
        }
    }

    & (Join-Path $PSScriptRoot 'ensure-azure-pipeline.ps1') `
        -Organization $Organization `
        -Project $Project `
        -PipelineName "sync-$resourceType" `
        -GitHubRepository "$owner/$([string]$resourceEntry[0].githubRepository)" `
        -Branch $resourceBranch `
        -YamlPath '.azure-pipelines/resource-sync.yml' `
        -GitHubServiceConnection $GitHubServiceConnection

    & (Join-Path $PSScriptRoot 'ensure-azure-pipeline.ps1') `
        -Organization $Organization `
        -Project $Project `
        -PipelineName "$resourceType-build" `
        -GitHubRepository "$owner/$([string]$resourceEntry[0].githubRepository)" `
        -Branch $resourceBranch `
        -YamlPath 'azure-pipelines/build.yml' `
        -GitHubServiceConnection $GitHubServiceConnection

    & (Join-Path $PSScriptRoot 'ensure-azure-pipeline.ps1') `
        -Organization $Organization `
        -Project $Project `
        -PipelineName "$resourceType-deploy" `
        -GitHubRepository "$owner/$([string]$resourceEntry[0].githubRepository)" `
        -Branch $resourceBranch `
        -YamlPath 'azure-pipelines/deploy.yml' `
        -GitHubServiceConnection $GitHubServiceConnection
}

$commonAzureRepository = [string]$repositoryMap.centralRepository.azureRepos.name
$commonAzureRemoteUrl = "$($Organization.TrimEnd('/'))/$([Uri]::EscapeDataString($Project))/_git/$([Uri]::EscapeDataString($commonAzureRepository))"
$encodedAzureToken = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(":$env:AZURE_DEVOPS_EXT_PAT"))
$priorCount = $env:GIT_CONFIG_COUNT
$priorKey = $env:GIT_CONFIG_KEY_0
$priorValue = $env:GIT_CONFIG_VALUE_0
$env:GIT_CONFIG_COUNT = '1'
$env:GIT_CONFIG_KEY_0 = 'http.extraheader'
$env:GIT_CONFIG_VALUE_0 = "AUTHORIZATION: Basic $encodedAzureToken"
try {
    Invoke-FastForwardAzureMirror `
        -RepositoryPath $repositoryRoot `
        -RemoteUrl $commonAzureRemoteUrl `
        -TargetBranch $commonBranch `
        -MirrorName $commonAzureRepository
}
finally {
    if ($null -eq $priorCount) {
        Remove-Item Env:\GIT_CONFIG_COUNT -ErrorAction SilentlyContinue
    }
    else {
        $env:GIT_CONFIG_COUNT = $priorCount
    }
    if ($null -eq $priorKey) {
        Remove-Item Env:\GIT_CONFIG_KEY_0 -ErrorAction SilentlyContinue
    }
    else {
        $env:GIT_CONFIG_KEY_0 = $priorKey
    }
    if ($null -eq $priorValue) {
        Remove-Item Env:\GIT_CONFIG_VALUE_0 -ErrorAction SilentlyContinue
    }
    else {
        $env:GIT_CONFIG_VALUE_0 = $priorValue
    }
}

$commonRepository = "$owner/$([string]$repositoryMap.centralRepository.github.name)"
& (Join-Path $PSScriptRoot 'ensure-azure-pipeline.ps1') `
    -Organization $Organization `
    -Project $Project `
    -PipelineName 'platformcore-common-mirror' `
    -GitHubRepository $commonRepository `
    -Branch $commonBranch `
    -YamlPath 'azure-pipelines/common-mirror.yml' `
    -GitHubServiceConnection $GitHubServiceConnection

& (Join-Path $PSScriptRoot 'ensure-azure-pipeline.ps1') `
    -Organization $Organization `
    -Project $Project `
    -PipelineName 'platformcore-repository-provisioning' `
    -GitHubRepository $commonRepository `
    -Branch $commonBranch `
    -YamlPath 'azure-pipelines/repository-provisioning.yml' `
    -GitHubServiceConnection $GitHubServiceConnection

& (Join-Path $PSScriptRoot 'ensure-azure-pipeline.ps1') `
    -Organization $Organization `
    -Project $Project `
    -PipelineName 'platformcore-build' `
    -GitHubRepository $commonRepository `
    -Branch $commonBranch `
    -YamlPath 'azure-pipelines/build.yml' `
    -GitHubServiceConnection $GitHubServiceConnection

& (Join-Path $PSScriptRoot 'ensure-azure-pipeline.ps1') `
    -Organization $Organization `
    -Project $Project `
    -PipelineName 'platformcore-deploy' `
    -GitHubRepository $commonRepository `
    -Branch $commonBranch `
    -YamlPath 'azure-pipelines/deploy.yml' `
    -GitHubServiceConnection $GitHubServiceConnection

Write-Output "Repository discovery and provisioning completed for $($registration.resourceTypes.Count) Terraform resource(s)."
