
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

    [Alias('ResourceSourcePath')]
    [string] $ResourceRoot = (Join-Path (Join-Path $PSScriptRoot '..') 'terraform'),

    [string] $RepositoryMapPath = (Join-Path (Join-Path $PSScriptRoot '..') 'repository-map.json'),

    [switch] $PushCatalog
)

$ErrorActionPreference = 'Stop'

# ------------------------------------------------------------
# 1. Resolve credentials
# ------------------------------------------------------------

$resolvedGitHubToken = [string]$GitHubToken

if (
    [string]::IsNullOrWhiteSpace($resolvedGitHubToken) -or
    $resolvedGitHubToken -match '^\$\([^)]+\)$'
) {
    $resolvedGitHubToken = $env:GH_TOKEN
}

if (
    [string]::IsNullOrWhiteSpace($resolvedGitHubToken) -or
    $resolvedGitHubToken -match '^\$\([^)]+\)$'
) {
    $resolvedGitHubToken = $env:GITHUB_TOKEN
}

if ([string]::IsNullOrWhiteSpace($resolvedGitHubToken)) {
    throw 'GitHub credentials are missing. Configure githubToken and pass it through GH_TOKEN or -GitHubToken.'
}

$env:GH_TOKEN = $resolvedGitHubToken
$env:GITHUB_TOKEN = $resolvedGitHubToken

if ([string]::IsNullOrWhiteSpace($env:AZURE_DEVOPS_EXT_PAT)) {
    throw 'AZURE_DEVOPS_EXT_PAT is required with Azure Repos create and code write permissions.'
}

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    throw 'Git is required.'
}

# ------------------------------------------------------------
# 2. Resolve repository paths
# ------------------------------------------------------------

$repositoryMapPath = (Resolve-Path -LiteralPath $RepositoryMapPath).Path
$repositoryRoot = Split-Path -Parent $repositoryMapPath

$resourceRootPath = if ([IO.Path]::IsPathRooted($ResourceRoot)) {
    (Resolve-Path -LiteralPath $ResourceRoot).Path
}
else {
    (Resolve-Path -LiteralPath (Join-Path $repositoryRoot $ResourceRoot)).Path
}

Write-Host "Parent repository: $repositoryRoot" -ForegroundColor Cyan
Write-Host "Terraform root: $resourceRootPath" -ForegroundColor Cyan

# ------------------------------------------------------------
# 3. Git authentication helpers
# ------------------------------------------------------------

function Save-GitAuthenticationEnvironment {

    return @{
        Count = $env:GIT_CONFIG_COUNT
        Key0  = $env:GIT_CONFIG_KEY_0
        Value0 = $env:GIT_CONFIG_VALUE_0
    }
}

function Restore-GitAuthenticationEnvironment {

    param(
        [Parameter(Mandatory)]
        [hashtable] $Previous
    )

    if ($null -eq $Previous.Count) {
        Remove-Item Env:GIT_CONFIG_COUNT -ErrorAction SilentlyContinue
    }
    else {
        $env:GIT_CONFIG_COUNT = $Previous.Count
    }

    if ($null -eq $Previous.Key0) {
        Remove-Item Env:GIT_CONFIG_KEY_0 -ErrorAction SilentlyContinue
    }
    else {
        $env:GIT_CONFIG_KEY_0 = $Previous.Key0
    }

    if ($null -eq $Previous.Value0) {
        Remove-Item Env:GIT_CONFIG_VALUE_0 -ErrorAction SilentlyContinue
    }
    else {
        $env:GIT_CONFIG_VALUE_0 = $Previous.Value0
    }
}

function Set-GitHubAuthentication {

    param(
        [Parameter(Mandatory)]
        [string] $Token
    )

    $credential = [Convert]::ToBase64String(
        [Text.Encoding]::UTF8.GetBytes("x-access-token:$Token")
    )

    $env:GIT_CONFIG_COUNT = '1'
    $env:GIT_CONFIG_KEY_0 = 'http.https://github.com/.extraheader'
    $env:GIT_CONFIG_VALUE_0 = "AUTHORIZATION: Basic $credential"
}

function Set-AzureDevOpsGitAuthentication {

    if ([string]::IsNullOrWhiteSpace($env:AZURE_DEVOPS_EXT_PAT)) {
        throw 'AZURE_DEVOPS_EXT_PAT is missing. Cannot authenticate to Azure Repos.'
    }

    $credential = [Convert]::ToBase64String(
        [Text.Encoding]::UTF8.GetBytes(":$env:AZURE_DEVOPS_EXT_PAT")
    )

    # IMPORTANT:
    # Use http.extraheader, not the GitHub-specific URL header.
    # This allows Git to authenticate against dev.azure.com.
    $env:GIT_CONFIG_COUNT = '1'
    $env:GIT_CONFIG_KEY_0 = 'http.extraheader'
    $env:GIT_CONFIG_VALUE_0 = "AUTHORIZATION: Basic $credential"
}

# ------------------------------------------------------------
# 4. Validate parent repository scaffold
# ------------------------------------------------------------

$requiredSourceFiles = @(
    'azure-pipelines/build.yml'
    'azure-pipelines/deploy.yml'
    'azure-pipelines/pipeline-templates/build-pipeline-template.yml'
    'azure-pipelines/pipeline-templates/deploy-pipeline-template.yml'
    '.azure-pipelines/resource-sync.yml'
    'scripts/sync-resource-repository.ps1'
    'scripts/repository-map-helpers.ps1'
    'scripts/register-terraform-resources.ps1'
    'scripts/ensure-azure-repos.ps1'
    'scripts/ensure-github-repositories.ps1'
    'scripts/ensure-azure-pipeline.ps1'
)

$missingFiles = @(
    foreach ($relativePath in $requiredSourceFiles) {
        $fullPath = Join-Path $repositoryRoot $relativePath

        if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) {
            $relativePath
        }
    }
)

if ($missingFiles.Count -gt 0) {
    throw @"
Parent repository is missing required scaffold files.

Repository root:
$repositoryRoot

Missing files:
$($missingFiles -join [Environment]::NewLine)

Please add and commit the required files before provisioning.
"@
}

Write-Host 'Parent repository scaffold validation passed.' -ForegroundColor Green

# ------------------------------------------------------------
# 5. Register Terraform resources
# ------------------------------------------------------------

$registrationScript = Join-Path $PSScriptRoot 'register-terraform-resources.ps1'

$registrationOutput = @(
    & $registrationScript `
        -ResourceRoot $resourceRootPath `
        -RepositoryMapPath $repositoryMapPath
)

if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) {
    throw 'Terraform resource registration failed.'
}

try {
    $registration = ($registrationOutput -join [Environment]::NewLine) |
        ConvertFrom-Json -ErrorAction Stop
}
catch {
    throw "Resource registration returned invalid JSON: $($_.Exception.Message)"
}

$repositoryMap = Get-Content -LiteralPath $repositoryMapPath -Raw |
    ConvertFrom-Json -ErrorAction Stop

$commonBranch = [string]$repositoryMap.branch

if ($commonBranch -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
    throw "Repository map must define a valid common branch. Found '$commonBranch'."
}

# ------------------------------------------------------------
# 6. Publish changed resource catalog
# ------------------------------------------------------------

$changedPaths = @($registration.changedPaths)

if ($changedPaths.Count -gt 0) {

    if (-not $PushCatalog) {
        throw 'Resource catalog changes detected. Rerun with -PushCatalog.'
    }

    & git -C $repositoryRoot rev-parse --is-inside-work-tree *> $null

    if ($LASTEXITCODE -ne 0) {
        throw "Repository '$repositoryRoot' is not a Git working tree."
    }

    $pipelineBranch = $null

    if ($env:BUILD_SOURCEBRANCH) {
        $pipelineBranch = [string]$env:BUILD_SOURCEBRANCH
    }
    elseif ($env:GITHUB_REF) {
        $pipelineBranch = [string]$env:GITHUB_REF
    }

    if ($pipelineBranch) {
        $pipelineBranch = $pipelineBranch -replace '^refs/heads/', ''

        if ($pipelineBranch -cne $commonBranch) {
            throw "Catalog updates are allowed only from '$commonBranch'. Current source branch: '$pipelineBranch'."
        }
    }

    $currentBranch = @(
        & git -C $repositoryRoot symbolic-ref --quiet --short HEAD 2>$null
    )

    $branchExitCode = $LASTEXITCODE

    if ($branchExitCode -eq 0) {
        if ($currentBranch[0] -cne $commonBranch) {
            throw "Expected branch '$commonBranch'; found '$($currentBranch[0])'."
        }
    }
    elseif ($branchExitCode -eq 1) {
        Write-Warning "Detached HEAD detected. Attaching to '$commonBranch'."

        & git -C $repositoryRoot checkout -B $commonBranch

        if ($LASTEXITCODE -ne 0) {
            throw "Unable to attach checkout to '$commonBranch'."
        }
    }
    else {
        throw 'Unable to determine current Git branch.'
    }

    & git -C $repositoryRoot add -- $changedPaths

    if ($LASTEXITCODE -ne 0) {
        throw 'Unable to stage resource catalog changes.'
    }

    & git -C $repositoryRoot diff --cached --quiet -- $changedPaths
    $stagedChanges = $LASTEXITCODE

    if ($stagedChanges -gt 1) {
        throw 'Unable to inspect staged catalog changes.'
    }

    if ($stagedChanges -eq 1) {

        & git -C $repositoryRoot config user.name 'Resource Repository Provisioner'
        if ($LASTEXITCODE -ne 0) {
            throw 'Unable to configure Git author.'
        }

        & git -C $repositoryRoot config user.email 'resource-repository-provisioner@users.noreply.github.com'
        if ($LASTEXITCODE -ne 0) {
            throw 'Unable to configure Git email.'
        }

        & git -C $repositoryRoot commit --quiet -m 'chore: register Terraform resources [skip ci]'

        if ($LASTEXITCODE -ne 0) {
            throw 'Unable to commit resource catalog changes.'
        }

        $previousGitEnvironment = Save-GitAuthenticationEnvironment

        try {
            Set-GitHubAuthentication -Token $resolvedGitHubToken

            & git -C $repositoryRoot push origin "HEAD:refs/heads/$commonBranch"

            if ($LASTEXITCODE -ne 0) {
                throw "Unable to push resource catalog to '$commonBranch'."
            }
        }
        finally {
            Restore-GitAuthenticationEnvironment -Previous $previousGitEnvironment
        }
    }
}

# ------------------------------------------------------------
# 7. Resolve GitHub owner
# ------------------------------------------------------------

$owner = $GitHubOwner

if ([string]::IsNullOrWhiteSpace($owner)) {
    $owner = [string]$repositoryMap.centralRepository.github.owner
}

if ([string]::IsNullOrWhiteSpace($owner)) {
    throw 'GitHub owner is missing.'
}

# ------------------------------------------------------------
# 8. Child script compatibility wrapper
# ------------------------------------------------------------

function Invoke-CompatibleScript {

    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ScriptPath,

        [Parameter(Mandatory)]
        [hashtable] $Arguments
    )

    if (-not (Test-Path -LiteralPath $ScriptPath -PathType Leaf)) {
        throw "Required child script '$ScriptPath' was not found."
    }

    $command = Get-Command -Name $ScriptPath -ErrorAction Stop
    $supportedArguments = @{}

    foreach ($key in $Arguments.Keys) {
        if ($command.Parameters.ContainsKey([string]$key)) {
            $supportedArguments[$key] = $Arguments[$key]
        }
    }

    & $ScriptPath @supportedArguments

    if (-not $?) {
        throw "Execution failed: $ScriptPath"
    }

    if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) {
        throw "External command failed while executing: $ScriptPath"
    }
}

# ------------------------------------------------------------
# 9. Azure Repos mirror function
# ------------------------------------------------------------

function Invoke-FastForwardAzureMirror {

    param(
        [Parameter(Mandatory)][string] $RepositoryPath,
        [Parameter(Mandatory)][string] $RemoteUrl,
        [Parameter(Mandatory)][string] $TargetBranch,
        [Parameter(Mandatory)][string] $MirrorName
    )

    # Always configure Azure DevOps authentication before
    # executing any Git command against the Azure remote.
    Set-AzureDevOpsGitAuthentication

    Write-Host "Inspecting Azure Repos mirror: $MirrorName" -ForegroundColor Cyan

    & git -C $RepositoryPath ls-remote $RemoteUrl "refs/heads/$TargetBranch"

    $remoteExitCode = $LASTEXITCODE

    if ($remoteExitCode -ne 0) {
        throw "Unable to inspect Azure mirror '$MirrorName'. Verify the Azure DevOps token and repository permissions."
    }

    $remoteHeads = @(
        & git -C $RepositoryPath ls-remote $RemoteUrl "refs/heads/$TargetBranch"
    )

    if ($LASTEXITCODE -ne 0) {
        throw "Unable to inspect Azure mirror '$MirrorName'."
    }

    if ($remoteHeads.Count -gt 0) {

        & git -C $RepositoryPath fetch $RemoteUrl `
            "refs/heads/${TargetBranch}:refs/remotes/azure-mirror/$TargetBranch"

        if ($LASTEXITCODE -ne 0) {
            throw "Unable to fetch Azure mirror '$MirrorName'."
        }

        & git -C $RepositoryPath merge-base --is-ancestor `
            "refs/remotes/azure-mirror/$TargetBranch" HEAD

        if ($LASTEXITCODE -ne 0) {

            & git -C $RepositoryPath merge `
                --no-edit `
                --allow-unrelated-histories `
                -X ours `
                "refs/remotes/azure-mirror/$TargetBranch"

            if ($LASTEXITCODE -ne 0) {
                & git -C $RepositoryPath merge --abort *> $null
                throw "Unable to reconcile Azure mirror '$MirrorName'."
            }
        }
    }

    & git -C $RepositoryPath push $RemoteUrl "HEAD:refs/heads/$TargetBranch"

    if ($LASTEXITCODE -ne 0) {
        throw "Unable to push Azure mirror '$MirrorName'."
    }

    Write-Host "Azure Repos mirror updated: $MirrorName" -ForegroundColor Green
}

# ------------------------------------------------------------
# 10. Repository validation
# ------------------------------------------------------------

function Assert-ResourceRepositoryLayout {

    param(
        [Parameter(Mandatory)][string] $RepositoryPath,
        [Parameter(Mandatory)][string] $ResourceType
    )

    $requiredPaths = @(
        "terraform/$ResourceType/metadata.json"
        'azure-pipelines/build.yml'
        'azure-pipelines/deploy.yml'
        'azure-pipelines/pipeline-templates/build-pipeline-template.yml'
        'azure-pipelines/pipeline-templates/deploy-pipeline-template.yml'
        '.azure-pipelines/resource-sync.yml'
        'scripts/sync-resource-repository.ps1'
        'scripts/repository-map-helpers.ps1'
        'repository-map.json'
    )

    foreach ($relativePath in $requiredPaths) {

        $fullPath = Join-Path $RepositoryPath $relativePath

        if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) {
            throw "Resource repository validation failed: '$fullPath' is missing."
        }
    }

    $terraformRoot = Join-Path (Join-Path $RepositoryPath 'terraform') $ResourceType

    $tfFiles = @(
        Get-ChildItem -LiteralPath $terraformRoot -Filter '*.tf' -File -Recurse -Force |
            Where-Object {
                $_.FullName -notmatch '[\\/]\.(terraform|git)[\\/]'
            }
    )

    if ($tfFiles.Count -eq 0) {
        throw "No Terraform files found under terraform/$ResourceType."
    }

    if (Test-Path -LiteralPath (Join-Path $terraformRoot 'modules') -PathType Container) {
        throw 'Independent resource repository must not contain a modules folder.'
    }
}

function Assert-CommonRepositoryLayout {

    param(
        [Parameter(Mandatory)]
        [string] $RepositoryPath
    )

    $requiredPaths = @(
        'azure-pipelines/build.yml'
        'azure-pipelines/deploy.yml'
        'azure-pipelines/pipeline-templates/build-pipeline-template.yml'
        'azure-pipelines/pipeline-templates/deploy-pipeline-template.yml'
        'repository-map.json'
    )

    foreach ($relativePath in $requiredPaths) {

        $fullPath = Join-Path $RepositoryPath $relativePath

        if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) {
            throw "Common repository validation failed: '$fullPath' is missing."
        }
    }
}

# ------------------------------------------------------------
# 11. Repository copy functions
# ------------------------------------------------------------

function Copy-RepositoryDirectoryContents {

    param(
        [Parameter(Mandatory)][string] $SourceDirectory,
        [Parameter(Mandatory)][string] $DestinationDirectory
    )

    if (-not (Test-Path -LiteralPath $SourceDirectory -PathType Container)) {
        throw "Source directory '$SourceDirectory' does not exist."
    }

    New-Item -ItemType Directory -Path $DestinationDirectory -Force |
        Out-Null

    foreach ($item in Get-ChildItem -LiteralPath $SourceDirectory -Force) {

        if ($item.Name -in @('.git', '.terraform')) {
            continue
        }

        if ($item.PSIsContainer) {

            $childDestination = Join-Path $DestinationDirectory $item.Name

            Copy-RepositoryDirectoryContents `
                -SourceDirectory $item.FullName `
                -DestinationDirectory $childDestination
        }
        else {

            Copy-Item `
                -LiteralPath $item.FullName `
                -Destination $DestinationDirectory `
                -Force
        }
    }
}

# ------------------------------------------------------------
# 12. Synchronize common repository scaffold
# ------------------------------------------------------------

function Sync-RepositoryScaffoldFromParent {

    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $RepositoryPath
    )

    if (-not (Test-Path -LiteralPath $RepositoryPath -PathType Container)) {
        throw "Destination repository '$RepositoryPath' does not exist."
    }

    $scaffoldDirectories = @(
        'azure-pipelines'
        '.azure-pipelines'
        'scripts'
    )

    foreach ($directoryName in $scaffoldDirectories) {

        $sourceDirectory = Join-Path $repositoryRoot $directoryName
        $destinationDirectory = Join-Path $RepositoryPath $directoryName

        if (-not (Test-Path -LiteralPath $sourceDirectory -PathType Container)) {
            throw "Parent repository scaffold directory '$sourceDirectory' is missing."
        }

        Write-Host "Synchronizing scaffold directory: $directoryName" -ForegroundColor Cyan

        Copy-RepositoryDirectoryContents `
            -SourceDirectory $sourceDirectory `
            -DestinationDirectory $destinationDirectory

        if (-not (Test-Path -LiteralPath $destinationDirectory -PathType Container)) {
            throw "Unable to create destination scaffold directory '$destinationDirectory'."
        }
    }

    $rootFiles = @(
        'repository-map.json'
        '.gitignore'
        '.gitattributes'
        'README.md'
        'LICENSE'
    )

    foreach ($fileName in $rootFiles) {

        $sourceFile = Join-Path $repositoryRoot $fileName

        if (Test-Path -LiteralPath $sourceFile -PathType Leaf) {

            Copy-Item `
                -LiteralPath $sourceFile `
                -Destination $RepositoryPath `
                -Force

            Write-Host "Copied root file: $fileName" -ForegroundColor DarkGray
        }
    }

    $mandatoryFiles = @(
        'azure-pipelines/build.yml'
        'azure-pipelines/deploy.yml'
        'azure-pipelines/pipeline-templates/build-pipeline-template.yml'
        'azure-pipelines/pipeline-templates/deploy-pipeline-template.yml'
        '.azure-pipelines/resource-sync.yml'
        'scripts/sync-resource-repository.ps1'
        'scripts/repository-map-helpers.ps1'
        'repository-map.json'
    )

    $missingFiles = @(
        foreach ($relativePath in $mandatoryFiles) {

            $destinationPath = Join-Path $RepositoryPath $relativePath

            if (-not (Test-Path -LiteralPath $destinationPath -PathType Leaf)) {
                $relativePath
            }
        }
    )

    if ($missingFiles.Count -gt 0) {

        throw @"
Resource repository scaffold synchronization failed.

Destination:
$RepositoryPath

Missing files:
$($missingFiles -join [Environment]::NewLine)

Please verify the parent repository scaffold and retry.
"@
    }

    Write-Host ''
    Write-Host 'Resource repository scaffold synchronized successfully.' -ForegroundColor Green
    Write-Host "Destination: $RepositoryPath" -ForegroundColor Green
}

# ------------------------------------------------------------
# 13. Synchronize Terraform payload
# ------------------------------------------------------------

function Sync-ResourcePayloadFromParent {

    param(
        [Parameter(Mandatory)][string] $RepositoryPath,
        [Parameter(Mandatory)][string] $ResourceSourcePath,
        [Parameter(Mandatory)][string] $ResourceType
    )

    $sourcePath = (Resolve-Path -LiteralPath $ResourceSourcePath).Path
    $destinationPath = Join-Path (Join-Path $RepositoryPath 'terraform') $ResourceType

    if (-not (Test-Path -LiteralPath $sourcePath -PathType Container)) {
        throw "Parent resource directory '$sourcePath' does not exist."
    }

    $sourceMetadata = Join-Path $sourcePath 'metadata.json'

    if (-not (Test-Path -LiteralPath $sourceMetadata -PathType Leaf)) {
        throw "Parent repository is missing metadata.json for '$ResourceType'."
    }

    $null = Get-Content -LiteralPath $sourceMetadata -Raw |
        ConvertFrom-Json -ErrorAction Stop

    Copy-RepositoryDirectoryContents `
        -SourceDirectory $sourcePath `
        -DestinationDirectory $destinationPath

    $destinationMetadata = Join-Path $destinationPath 'metadata.json'

    if (-not (Test-Path -LiteralPath $destinationMetadata -PathType Leaf)) {
        throw "Unable to synchronize metadata.json for '$ResourceType'."
    }

    $sourceHash = (Get-FileHash -LiteralPath $sourceMetadata -Algorithm SHA256).Hash
    $destinationHash = (Get-FileHash -LiteralPath $destinationMetadata -Algorithm SHA256).Hash

    if ($sourceHash -ne $destinationHash) {
        throw "metadata.json mismatch for '$ResourceType'."
    }

    Write-Host "Terraform payload synchronized: $ResourceType" -ForegroundColor Green
}

# ------------------------------------------------------------
# 14. Save canonical repository changes
# ------------------------------------------------------------

function Save-CanonicalRepositoryChanges {

    param(
        [Parameter(Mandatory)][string] $RepositoryPath,
        [Parameter(Mandatory)][string] $CommitMessage
    )

    & git -C $RepositoryPath add --all

    if ($LASTEXITCODE -ne 0) {
        throw "Unable to stage changes in '$RepositoryPath'."
    }

    & git -C $RepositoryPath diff --cached --quiet
    $changes = $LASTEXITCODE

    if ($changes -gt 1) {
        throw 'Unable to inspect staged repository changes.'
    }

    if ($changes -eq 1) {

        & git -C $RepositoryPath config user.name 'Resource Repository Provisioner'
        if ($LASTEXITCODE -ne 0) {
            throw 'Unable to configure Git author.'
        }

        & git -C $RepositoryPath config user.email 'resource-repository-provisioner@users.noreply.github.com'
        if ($LASTEXITCODE -ne 0) {
            throw 'Unable to configure Git email.'
        }

        & git -C $RepositoryPath commit --quiet -m $CommitMessage

        if ($LASTEXITCODE -ne 0) {
            throw 'Unable to commit canonical repository changes.'
        }

        return $true
    }

    return $false
}

# ------------------------------------------------------------
# 15. Metadata parity validation
# ------------------------------------------------------------

function Assert-MetadataParity {

    param(
        [Parameter(Mandatory)][string] $ParentMetadataPath,
        [Parameter(Mandatory)][string] $ChildMetadataPath,
        [Parameter(Mandatory)][string] $ResourceType
    )

    foreach ($path in @($ParentMetadataPath, $ChildMetadataPath)) {

        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw "Metadata validation failed for '$ResourceType': '$path' is missing."
        }
    }

    $parentHash = (Get-FileHash -LiteralPath $ParentMetadataPath -Algorithm SHA256).Hash
    $childHash = (Get-FileHash -LiteralPath $ChildMetadataPath -Algorithm SHA256).Hash

    if ($parentHash -ne $childHash) {
        throw "Metadata mismatch for '$ResourceType'."
    }
}

# ------------------------------------------------------------
# 16. Azure mirror verification
# ------------------------------------------------------------

function Assert-AzureMirrorCommit {

    param(
        [Parameter(Mandatory)][string] $RepositoryPath,
        [Parameter(Mandatory)][string] $RemoteUrl,
        [Parameter(Mandatory)][string] $Branch,
        [Parameter(Mandatory)][string] $RepositoryName
    )

    Set-AzureDevOpsGitAuthentication

    $localSha = (& git -C $RepositoryPath rev-parse HEAD).Trim()

    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($localSha)) {
        throw "Unable to resolve local commit for '$RepositoryName'."
    }

    $remoteResult = @(
        & git -C $RepositoryPath ls-remote $RemoteUrl "refs/heads/$Branch"
    )

    if ($LASTEXITCODE -ne 0 -or $remoteResult.Count -eq 0) {
        throw "Unable to verify Azure Repos branch '$Branch' for '$RepositoryName'."
    }

    $remoteSha = ([string]$remoteResult[0]).Split()[0]

    if ($localSha -ne $remoteSha) {
        throw "Azure Repos verification failed for '$RepositoryName'."
    }

    Write-Host "Azure Repos commit verified: $RepositoryName ($Branch)." -ForegroundColor Green
}

# ------------------------------------------------------------
# 17. Validate common repository
# ------------------------------------------------------------

Assert-CommonRepositoryLayout -RepositoryPath $repositoryRoot

# ------------------------------------------------------------
# 18. Provision each resource repository
# ------------------------------------------------------------

foreach ($resourceType in @($registration.resourceTypes)) {

    Write-Host ''
    Write-Host "Provisioning resource: $resourceType" -ForegroundColor Cyan

    $resourceSourcePath = Join-Path $resourceRootPath $resourceType

    $resourceEntry = @(
        $repositoryMap.resources |
            Where-Object { $_.resourceType -ceq $resourceType }
    )

    if ($resourceEntry.Count -ne 1) {
        throw "Resource '$resourceType' must have exactly one repository map entry."
    }

    $resourceBranch = [string]$resourceEntry[0].branch

    if ([string]::IsNullOrWhiteSpace($resourceBranch)) {
        $resourceBranch = $commonBranch
    }

    # Create Azure Repos repository.
    Invoke-CompatibleScript `
        -ScriptPath (Join-Path $PSScriptRoot 'ensure-azure-repos.ps1') `
        -Arguments @{
            ResourceType      = $resourceType
            Organization      = $Organization
            Project           = $Project
            RepositoryMapPath = $repositoryMapPath
            CreateMissing     = $true
        }

    # Create GitHub repository.
    Invoke-CompatibleScript `
        -ScriptPath (Join-Path $PSScriptRoot 'ensure-github-repositories.ps1') `
        -Arguments @{
            ResourceType            = $resourceType
            RepositoryMapPath       = $repositoryMapPath
            GitHubOwner             = $owner
            GitHubServiceConnection = $GitHubServiceConnection
            GitHubToken             = $resolvedGitHubToken
            ResourceSourcePath      = $resourceSourcePath
            ResourceRoot            = $resourceRootPath
            CreateMissing           = $true
        }

    $githubRemoteUrl = "https://github.com/$owner/$([string]$resourceEntry[0].githubRepository).git"

    $azureRemoteUrl = "$($Organization.TrimEnd('/'))/$([Uri]::EscapeDataString($Project))/_git/$([Uri]::EscapeDataString([string]$resourceEntry[0].azureRepository))"

    $temporaryRepository = Join-Path `
        ([IO.Path]::GetTempPath()) `
        "resource-mirror-$([guid]::NewGuid().ToString('N'))"

    $previousGitEnvironment = Save-GitAuthenticationEnvironment

    try {

        # Authenticate to GitHub.
        Set-GitHubAuthentication -Token $resolvedGitHubToken

        $remoteBranch = @(
            & git ls-remote --heads $githubRemoteUrl "refs/heads/$resourceBranch"
        )

        if ($LASTEXITCODE -ne 0) {
            throw "Unable to inspect GitHub repository '$githubRemoteUrl'."
        }

        if ($remoteBranch.Count -gt 0) {

            & git clone --quiet --single-branch `
                --branch $resourceBranch `
                $githubRemoteUrl `
                $temporaryRepository

            if ($LASTEXITCODE -ne 0) {
                throw "Unable to clone GitHub resource repository '$resourceType'."
            }
        }
        else {

            New-Item -ItemType Directory -Path $temporaryRepository -Force |
                Out-Null

            & git -C $temporaryRepository init --quiet

            if ($LASTEXITCODE -ne 0) {
                throw 'Unable to initialize temporary Git repository.'
            }

            & git -C $temporaryRepository checkout -B $resourceBranch

            if ($LASTEXITCODE -ne 0) {
                throw "Unable to create branch '$resourceBranch'."
            }

            & git -C $temporaryRepository remote add origin $githubRemoteUrl

            if ($LASTEXITCODE -ne 0) {
                throw 'Unable to configure GitHub origin.'
            }
        }

        # Synchronize shared scaffold.
        Sync-RepositoryScaffoldFromParent -RepositoryPath $temporaryRepository

        # Synchronize Terraform source.
        Sync-ResourcePayloadFromParent `
            -RepositoryPath $temporaryRepository `
            -ResourceSourcePath $resourceSourcePath `
            -ResourceType $resourceType

        # Commit and push GitHub.
        $resourceChanges = Save-CanonicalRepositoryChanges `
            -RepositoryPath $temporaryRepository `
            -CommitMessage "chore: synchronize $resourceType resource payload"

        if ($resourceChanges) {

            Set-GitHubAuthentication -Token $resolvedGitHubToken

            & git -C $temporaryRepository push origin "HEAD:refs/heads/$resourceBranch"

            if ($LASTEXITCODE -ne 0) {
                throw "Unable to push GitHub resource repository '$resourceType'."
            }
        }

        # Validate complete child repository.
        Assert-ResourceRepositoryLayout `
            -RepositoryPath $temporaryRepository `
            -ResourceType $resourceType

        # Validate metadata.
        Assert-MetadataParity `
            -ParentMetadataPath (Join-Path $resourceSourcePath 'metadata.json') `
            -ChildMetadataPath (Join-Path (Join-Path (Join-Path $temporaryRepository 'terraform') $resourceType) 'metadata.json') `
            -ResourceType $resourceType

        # Explicitly switch to Azure DevOps authentication.
        Set-AzureDevOpsGitAuthentication

        # Mirror GitHub into Azure Repos.
        Invoke-FastForwardAzureMirror `
            -RepositoryPath $temporaryRepository `
            -RemoteUrl $azureRemoteUrl `
            -TargetBranch $resourceBranch `
            -MirrorName ([string]$resourceEntry[0].azureRepository)

        # Verify Azure Repos commit.
        Assert-AzureMirrorCommit `
            -RepositoryPath $temporaryRepository `
            -RemoteUrl $azureRemoteUrl `
            -Branch $resourceBranch `
            -RepositoryName ([string]$resourceEntry[0].azureRepository)

        # Bootstrap the daily sync branches when they do not yet exist.
        # Existing GitHub branches remain authoritative and are never replaced.
        foreach ($syncBranch in @('main', 'feature', 'local')) {
            Set-GitHubAuthentication -Token $resolvedGitHubToken
            $branchHeads = @(& git -C $temporaryRepository ls-remote $githubRemoteUrl "refs/heads/$syncBranch")
            if ($LASTEXITCODE -ne 0) {
                throw "Unable to inspect GitHub branch '$syncBranch' for '$resourceType'."
            }
            if ($branchHeads.Count -eq 0) {
                & git -C $temporaryRepository push origin "HEAD:refs/heads/$syncBranch"
                if ($LASTEXITCODE -ne 0) {
                    throw "Unable to initialize missing GitHub branch '$syncBranch' for '$resourceType'."
                }
            }

            & git -C $temporaryRepository fetch --quiet origin "refs/heads/${syncBranch}:refs/remotes/resource-sync/$syncBranch"
            if ($LASTEXITCODE -ne 0) {
                throw "Unable to fetch GitHub branch '$syncBranch' for '$resourceType'."
            }

            & git -C $temporaryRepository checkout --quiet -B $syncBranch "refs/remotes/resource-sync/$syncBranch"
            if ($LASTEXITCODE -ne 0) {
                throw "Unable to prepare GitHub branch '$syncBranch' for scaffold synchronization."
            }
            Sync-RepositoryScaffoldFromParent -RepositoryPath $temporaryRepository
            $scaffoldChanged = Save-CanonicalRepositoryChanges `
                -RepositoryPath $temporaryRepository `
                -CommitMessage "chore: update $resourceType repository scaffold"
            if ($scaffoldChanged) {
                Set-GitHubAuthentication -Token $resolvedGitHubToken
                & git -C $temporaryRepository push origin "HEAD:refs/heads/$syncBranch"
                if ($LASTEXITCODE -ne 0) {
                    throw "Unable to publish updated scaffold to GitHub branch '$syncBranch'."
                }
            }

            Set-AzureDevOpsGitAuthentication
            & git -C $temporaryRepository push $azureRemoteUrl "refs/remotes/resource-sync/${syncBranch}:refs/heads/$syncBranch"
            if ($LASTEXITCODE -ne 0) {
                throw "Unable to mirror '$resourceType' branch '$syncBranch' to Azure Repos. Resolve divergent mirror history before retrying."
            }
        }
    }
    finally {

        if (Test-Path -LiteralPath $temporaryRepository) {
            Remove-Item -LiteralPath $temporaryRepository -Recurse -Force
        }

        Restore-GitAuthenticationEnvironment -Previous $previousGitEnvironment
    }

    # --------------------------------------------------------
    # Register resource pipelines
    # --------------------------------------------------------

    Invoke-CompatibleScript `
        -ScriptPath (Join-Path $PSScriptRoot 'ensure-azure-pipeline.ps1') `
        -Arguments @{
            Organization            = $Organization
            Project                 = $Project
            PipelineName            = "sync-$resourceType"
            GitHubRepository        = "$owner/$([string]$resourceEntry[0].githubRepository)"
            Branch                  = $resourceBranch
            YamlPath                = '.azure-pipelines/resource-sync.yml'
            GitHubServiceConnection = $GitHubServiceConnection
        }

    Write-Host "Resource provisioning completed: $resourceType" -ForegroundColor Green
}

# ------------------------------------------------------------
# 19. Mirror common repository into Azure Repos
# ------------------------------------------------------------

$commonAzureRepository = [string]$repositoryMap.centralRepository.azureRepos.name

if ([string]::IsNullOrWhiteSpace($commonAzureRepository)) {
    throw 'Central Azure Repos repository name is missing.'
}

$commonAzureRemoteUrl = "$($Organization.TrimEnd('/'))/$([Uri]::EscapeDataString($Project))/_git/$([Uri]::EscapeDataString($commonAzureRepository))"

$previousGitEnvironment = Save-GitAuthenticationEnvironment

try {

    Set-AzureDevOpsGitAuthentication

    Invoke-FastForwardAzureMirror `
        -RepositoryPath $repositoryRoot `
        -RemoteUrl $commonAzureRemoteUrl `
        -TargetBranch $commonBranch `
        -MirrorName $commonAzureRepository
}
finally {
    Restore-GitAuthenticationEnvironment -Previous $previousGitEnvironment
}

# ------------------------------------------------------------
# 20. Register central repository pipelines
# ------------------------------------------------------------

$commonRepository = "$owner/$([string]$repositoryMap.centralRepository.github.name)"

$centralPipelines = @(
    @{
        Name = 'platformcore-repository-provisioning'
        Yaml = 'azure-pipelines/repository-provisioning.yml'
    }
)

foreach ($pipeline in $centralPipelines) {

    Invoke-CompatibleScript `
        -ScriptPath (Join-Path $PSScriptRoot 'ensure-azure-pipeline.ps1') `
        -Arguments @{
            Organization            = $Organization
            Project                 = $Project
            PipelineName            = $pipeline.Name
            GitHubRepository        = $commonRepository
            Branch                  = $commonBranch
            YamlPath                = $pipeline.Yaml
            GitHubServiceConnection = $GitHubServiceConnection
        }
}

# ------------------------------------------------------------
# 21. Completion
# ------------------------------------------------------------

Write-Host ''
Write-Host '====================================================' -ForegroundColor Green
Write-Host ' PLATFORMCORE RESOURCE PROVISIONING COMPLETED' -ForegroundColor Green
Write-Host '====================================================' -ForegroundColor Green
Write-Host "Resources processed : $(@($registration.resourceTypes).Count)"
Write-Host "GitHub owner         : $owner"
Write-Host "Common branch        : $commonBranch"
Write-Host 'GitHub repositories  : Synchronized'
Write-Host 'Azure Repos mirrors  : Updated'
Write-Host 'Provisioning and daily sync pipelines: Registered'
Write-Host '====================================================' -ForegroundColor Green
