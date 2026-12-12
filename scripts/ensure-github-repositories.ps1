[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[a-z0-9][a-z0-9-]*$')]
    [string] $ResourceType,

    [string] $RepositoryMapPath = (Join-Path (Join-Path $PSScriptRoot '..') 'repository-map.json'),

    [string] $GitHubOwner,

    [string] $ResourceSourcePath = (Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'terraform') $ResourceType),

    [string] $GitHubServiceConnection = 'SPN-GITHUB-PLATFORMCORE-01',

    [string] $GitHubToken,

    [ValidateSet('private', 'public', 'internal')]
    [string] $Visibility = 'private',

    [switch] $CreateMissing
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'repository-map-helpers.ps1')

$token = [string]$GitHubToken
if ([string]::IsNullOrWhiteSpace($token) -or $token -match '^\$\([^)]+\)$') {
    $token = $env:GH_TOKEN
}
if ([string]::IsNullOrWhiteSpace($token) -or $token -match '^\$\([^)]+\)$') {
    $token = $env:GITHUB_TOKEN
}
if ([string]::IsNullOrWhiteSpace($token)) {
    throw 'GitHub credentials are missing. Add the secret variable named githubToken to the PlatformCoreLZ variable group; it must allow repository administration and contents write access.'
}

$targets = Get-RepositoryTargets -ResourceType $ResourceType -RepositoryMapPath $RepositoryMapPath
$owner = $GitHubOwner
if ([string]::IsNullOrWhiteSpace($owner)) {
    $owner = $targets.CentralRepository.github.owner
}
if ([string]::IsNullOrWhiteSpace($owner)) {
    throw 'GitHub owner is required; set it in repository-map.json or pass -GitHubOwner.'
}
if ($owner -notmatch '^[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})$') {
    throw "GitHub owner '$owner' is not a valid GitHub organization name."
}

$centralName = [string]$targets.CentralRepository.github.name
$resourceName = [string]$targets.Resource.githubRepository
if ([string]::IsNullOrWhiteSpace($centralName) -or [string]::IsNullOrWhiteSpace($resourceName)) {
    throw "Repository map is missing the GitHub repository name for '$ResourceType' or the central repository."
}
foreach ($repoName in @($centralName, $resourceName)) {
    if ($repoName -notmatch '^[A-Za-z0-9_.-]+$') {
        throw "Repository name '$repoName' contains unsupported characters."
    }
}

$headers = @{
    Authorization          = "Bearer $token"
    Accept                 = 'application/vnd.github+json'
    'X-GitHub-Api-Version' = '2022-11-28'
}

try {
    $ownerProfile = Invoke-RestMethod `
        -Method Get `
        -Uri "https://api.github.com/users/$owner" `
        -Headers $headers `
        -ErrorAction Stop
}
catch {
    $statusCode = $null
    if ($_.Exception.Response -and $null -ne $_.Exception.Response.StatusCode) {
        $statusCode = [int]$_.Exception.Response.StatusCode
    }
    if ($statusCode -eq 404) {
        throw "GitHub account '$owner' was not found. Verify the owner value in repository-map.json."
    }
    if ($statusCode -eq 401) {
        throw "GitHub returned 401. The githubToken is invalid or expired. Replace githubToken in the PlatformCoreLZ variable group."
    }
    throw "Unable to verify GitHub owner '$owner'. $($_.Exception.Message)"
}

$ownerType = [string]$ownerProfile.type
if ($ownerType -notin @('User', 'Organization')) {
    throw "Unable to determine whether GitHub owner '$owner' is a personal account or organization."
}
if ($ownerType -eq 'User') {
    try {
        $authenticatedUser = Invoke-RestMethod `
            -Method Get `
            -Uri 'https://api.github.com/user' `
            -Headers $headers `
            -ErrorAction Stop
        $authenticatedLogin = [string]$authenticatedUser.login
        if (-not [string]::IsNullOrWhiteSpace($authenticatedLogin) -and
            !($authenticatedLogin.Equals($owner, [StringComparison]::OrdinalIgnoreCase))) {
            throw "githubToken belongs to GitHub account '$authenticatedLogin', but repository-map.json uses '$owner'. Set owner to '$authenticatedLogin' or replace githubToken with a token from '$owner'."
        }
    }
    catch {
        if ($_.Exception.Message -like "*githubToken belongs to GitHub account*") {
            throw
        }
        throw "Unable to verify the account associated with githubToken. $($_.Exception.Message)"
    }
}
if ($ownerType -eq 'User' -and $Visibility -eq 'internal') {
    throw "GitHub visibility 'internal' is only supported for organization repositories; select 'private' or 'public' for personal-account repositories."
}

$repositoryNames = @($centralName, $resourceName) | Select-Object -Unique
$existingNames = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$page = 1
do {
    try {
        $listUri = if ($ownerType -eq 'Organization') {
            "https://api.github.com/orgs/$owner/repos?per_page=100&page=$page"
        }
        else {
            "https://api.github.com/user/repos?affiliation=owner&per_page=100&page=$page"
        }
        $repositories = @(Invoke-RestMethod `
            -Method Get `
            -Uri $listUri `
            -Headers $headers `
            -ErrorAction Stop)
    }
    catch {
        $statusCode = $null
        if ($_.Exception.Response -and $null -ne $_.Exception.Response.StatusCode) {
            $statusCode = [int]$_.Exception.Response.StatusCode
        }

        if ($statusCode -eq 404) {
            if ($ownerType -eq 'Organization') {
                throw "GitHub returned 404 while listing organization '$owner'. The token cannot see this organization or lacks organization access. Verify fine-grained token organization access and SAML SSO authorization."
            }
            throw "GitHub returned 404 while listing repositories for personal account '$owner'. Verify that githubToken belongs to '$owner' and has repository contents and administration permissions."
        }
        if ($statusCode -eq 401) {
            throw "GitHub returned 401 for '$owner'. The githubToken is invalid or expired. Replace githubToken in the PlatformCoreLZ variable group."
        }
        if ($statusCode -eq 403) {
            throw "GitHub returned 403 for '$owner'. The token was rejected or rate-limited; verify token permissions and GitHub API access."
        }
        throw "Unable to list GitHub repositories for '$owner'. Verify the token and organization access. $($_.Exception.Message)"
    }

    foreach ($repository in $repositories) {
        if (-not [string]::IsNullOrWhiteSpace([string]$repository.name)) {
            $null = $existingNames.Add([string]$repository.name)
        }
    }
    $page++
}
while ($repositories.Count -eq 100)

foreach ($repoName in $repositoryNames) {
    if ($existingNames.Contains($repoName)) {
        Write-Output "GitHub repository '$owner/$repoName' exists."
        continue
    }

    try {
        $directRepository = Invoke-RestMethod `
            -Method Get `
            -Uri "https://api.github.com/repos/$owner/$repoName" `
            -Headers $headers `
            -ErrorAction Stop
        if (-not [string]::IsNullOrWhiteSpace([string]$directRepository.name)) {
            $null = $existingNames.Add([string]$directRepository.name)
            Write-Output "GitHub repository '$owner/$repoName' exists."
            continue
        }
    }
    catch {
        $directStatusCode = $null
        if ($_.Exception.Response -and $null -ne $_.Exception.Response.StatusCode) {
            $directStatusCode = [int]$_.Exception.Response.StatusCode
        }
        if ($directStatusCode -eq 401) {
            throw "GitHub returned 401 while verifying '$owner/$repoName'. The githubToken is invalid or expired."
        }
        if ($directStatusCode -eq 403) {
            throw "GitHub returned 403 while verifying '$owner/$repoName'. The token lacks repository access."
        }
        if ($directStatusCode -ne 404) {
            throw "Unable to verify GitHub repository '$owner/$repoName'. $($_.Exception.Message)"
        }
    }

    if (-not $CreateMissing) {
        throw "Required GitHub repository '$owner/$repoName' does not exist. Run this script with -CreateMissing to provision it."
    }

    try {
        $body = @{ name = $repoName; visibility = $Visibility } | ConvertTo-Json
        $createUri = if ($ownerType -eq 'Organization') {
            "https://api.github.com/orgs/$owner/repos"
        }
        else {
            "https://api.github.com/user/repos"
        }
        $null = Invoke-RestMethod `
            -Method Post `
            -Uri $createUri `
            -Headers $headers `
            -ContentType 'application/json' `
            -Body $body `
            -ErrorAction Stop
    }
    catch {
        try {
            $createdRepository = Invoke-RestMethod `
                -Method Get `
                -Uri "https://api.github.com/repos/$owner/$repoName" `
                -Headers $headers `
                -ErrorAction Stop
            if (-not [string]::IsNullOrWhiteSpace([string]$createdRepository.name)) {
                $null = $existingNames.Add($repoName)
                Write-Output "GitHub repository '$owner/$repoName' exists after the concurrent create attempt."
                continue
            }
        }
        catch {
            # Preserve the targeted creation error when the repository does not exist after creation failed.
        }

        if ($ownerType -eq 'Organization') {
            throw "Unable to create GitHub repository '$owner/$repoName'. Verify that the token has organization repository administration permission. $($_.Exception.Message)"
        }
        throw "Unable to create GitHub repository '$owner/$repoName'. Verify that githubToken belongs to personal account '$owner' and has Contents and Administration write access. $($_.Exception.Message)"
    }

    $null = $existingNames.Add($repoName)
    Write-Output "Created GitHub repository '$owner/$repoName' with '$Visibility' visibility."
}

if ($CreateMissing) {
    $commonRemoteUrl = "https://github.com/$owner/$centralName.git"
    $encodedToken = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("x-access-token:$token"))
    $priorCount = $env:GIT_CONFIG_COUNT
    $priorKey = $env:GIT_CONFIG_KEY_0
    $priorValue = $env:GIT_CONFIG_VALUE_0
    $env:GIT_CONFIG_COUNT = '1'
    $env:GIT_CONFIG_KEY_0 = 'http.https://github.com/.extraheader'
    $env:GIT_CONFIG_VALUE_0 = "AUTHORIZATION: Basic $encodedToken"
    try {
        $remoteBranches = @(& git ls-remote --heads $commonRemoteUrl)
        if ($LASTEXITCODE -ne 0) {
            throw "Unable to inspect GitHub common repository '$owner/$centralName'. Verify the token and repository access."
        }

        $branch = [string](Get-Content -LiteralPath $RepositoryMapPath -Raw | ConvertFrom-Json).branch
        $branchExists = $false
        foreach ($remoteBranch in $remoteBranches) {
            if ($remoteBranch -match "refs/heads/$([regex]::Escape($branch))$") {
                $branchExists = $true
                break
            }
        }
        if ($branchExists) {
            Write-Output "GitHub common repository '$owner/$centralName' already has branch '$branch'."
            $commonBootstrap = Join-Path ([IO.Path]::GetTempPath()) "github-common-$([guid]::NewGuid().ToString('N'))"
            try {
                & git clone --quiet --single-branch --branch $branch $commonRemoteUrl $commonBootstrap
                if ($LASTEXITCODE -ne 0) {
                    throw "Unable to clone existing GitHub common repository '$owner/$centralName' on '$branch'."
                }

                $repositoryRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
                foreach ($sourceFile in Get-ChildItem -LiteralPath $repositoryRoot -File -Recurse -Force) {
                    $relativePath = [IO.Path]::GetRelativePath($repositoryRoot, $sourceFile.FullName).Replace('\', '/')
                    $topLevelSegment = $relativePath.Split('/')[0]
                    if ($topLevelSegment -in @('.git', '.terraform', 'tests', '.github')) {
                        continue
                    }
                    $destinationFile = Join-Path $commonBootstrap ($relativePath.Replace('/', [IO.Path]::DirectorySeparatorChar))
                    New-Item -ItemType Directory -Path (Split-Path -Parent $destinationFile) -Force | Out-Null
                    Copy-Item -LiteralPath $sourceFile.FullName -Destination $destinationFile -Force
                }

                & git -C $commonBootstrap config user.name 'PlatformCore Repository Provisioner'
                if ($LASTEXITCODE -ne 0) { throw 'Unable to configure the common repository author name.' }
                & git -C $commonBootstrap config user.email 'resource-repository-provisioner@users.noreply.github.com'
                if ($LASTEXITCODE -ne 0) { throw 'Unable to configure the common repository author email.' }
                & git -C $commonBootstrap add --all
                if ($LASTEXITCODE -ne 0) { throw 'Unable to stage common repository platform files.' }
                & git -C $commonBootstrap diff --cached --quiet
                if ($LASTEXITCODE -gt 1) { throw 'Unable to inspect common repository platform changes.' }
                if ($LASTEXITCODE -eq 1) {
                    & git -C $commonBootstrap commit --quiet -m 'chore: synchronize PlatformCore pipeline and repository files [skip ci]'
                    if ($LASTEXITCODE -ne 0) { throw 'Unable to commit common repository platform files.' }
                    & git -C $commonBootstrap push --quiet origin "HEAD:refs/heads/$branch"
                    if ($LASTEXITCODE -ne 0) {
                        throw "Unable to push platform files to existing GitHub common repository '$owner/$centralName' on '$branch'."
                    }
                    Write-Output "Synchronized build, deploy, and template files to GitHub common repository '$owner/$centralName'."
                }
            }
            finally {
                if (Test-Path -LiteralPath $commonBootstrap) {
                    Remove-Item -LiteralPath $commonBootstrap -Recurse -Force
                }
            }
        }
        elseif ($remoteBranches.Count -gt 0) {
            throw "GitHub common repository '$owner/$centralName' has branches but not '$branch'. Migrate it explicitly; initialization will not overwrite it."
        }
        else {
            $repositoryRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
            & git -C $repositoryRoot push $commonRemoteUrl "HEAD:refs/heads/$branch"
            if ($LASTEXITCODE -ne 0) {
                throw "Unable to publish the common repository to '$owner/$centralName' on '$branch'."
            }
        }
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

    & (Join-Path $PSScriptRoot 'initialize-github-resource-repository.ps1') `
        -ResourceType $ResourceType `
        -RepositoryMapPath $RepositoryMapPath `
        -GitHubOwner $owner `
        -ResourceSourcePath $ResourceSourcePath `
        -GitHubServiceConnection $GitHubServiceConnection `
        -GitHubToken $token
}
