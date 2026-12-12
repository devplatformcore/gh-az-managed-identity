
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    [string] $ResourceRoot = 'terraform',

    [string] $ResourceType,

    [string] $BaseRef,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string] $Organization,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string] $Project,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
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

# ------------------------------------------------------------
# Helper functions
# ------------------------------------------------------------

function Invoke-Git {
    param(
        [Parameter(Mandatory)]
        [string[]] $GitArguments,

        [string] $ErrorMessage
    )

    $output = & git -C $script:RepositoryRoot @GitArguments 2>&1
    $exitCode = $LASTEXITCODE

    if ($exitCode -ne 0) {
        $details = ($output | Out-String).Trim()

        if ([string]::IsNullOrWhiteSpace($details)) {
            throw "$ErrorMessage Git exited with code $exitCode."
        }

        throw "$ErrorMessage Git exited with code ${exitCode}: $details"
    }

    return $output
}

function Get-RepositoryRelativePath {
    param(
        [Parameter(Mandatory)]
        [string] $FullPath
    )

    $repositoryPrefix = $script:RepositoryRoot.TrimEnd(
        [IO.Path]::DirectorySeparatorChar,
        [IO.Path]::AltDirectorySeparatorChar
    ) + [IO.Path]::DirectorySeparatorChar

    $resolvedPath = (Resolve-Path -LiteralPath $FullPath).Path

    if (-not $resolvedPath.StartsWith(
        $repositoryPrefix,
        [StringComparison]::OrdinalIgnoreCase
    )) {
        throw "Path '$resolvedPath' is outside the repository."
    }

    return $resolvedPath.Substring($repositoryPrefix.Length).Replace('\', '/')
}

# ------------------------------------------------------------
# Initialize paths and credentials
# ------------------------------------------------------------

$script:RepositoryRoot = (
    Resolve-Path (Join-Path $PSScriptRoot '..')
).Path

if ([string]::IsNullOrWhiteSpace($env:GH_TOKEN) -and
    [string]::IsNullOrWhiteSpace($env:GITHUB_TOKEN) -and
    -not [string]::IsNullOrWhiteSpace($GitHubToken)) {

    $env:GH_TOKEN = $GitHubToken
    $env:GITHUB_TOKEN = $GitHubToken
}

if ($CommitVersionsToGitHub -and -not $CommitVersions) {
    throw '-CommitVersionsToGitHub requires -CommitVersions.'
}

# Resolve resource root

$resourceRootPath = if ([IO.Path]::IsPathRooted($ResourceRoot)) {
    $ResourceRoot
}
else {
    Join-Path $script:RepositoryRoot $ResourceRoot
}

if (-not (Test-Path -LiteralPath $resourceRootPath -PathType Container)) {
    throw "Resource root '$resourceRootPath' does not exist."
}

$resourceRootPath = (
    Resolve-Path -LiteralPath $resourceRootPath
).Path

# ------------------------------------------------------------
# Locate resource metadata files
# ------------------------------------------------------------

$metadataFiles = @(
    Get-ChildItem -LiteralPath $resourceRootPath -Directory |
        Where-Object {
            [string]::IsNullOrWhiteSpace($ResourceType) -or
            $_.Name -ceq $ResourceType
        } |
        ForEach-Object {
            Join-Path $_.FullName 'metadata.json'
        } |
        Where-Object {
            Test-Path -LiteralPath $_ -PathType Leaf
        } |
        Get-Item |
        Sort-Object FullName
)

if ($metadataFiles.Count -eq 0) {
    if ([string]::IsNullOrWhiteSpace($ResourceType)) {
        throw "No metadata.json files were found under '$resourceRootPath'."
    }

    throw "Resource '$ResourceType' has no metadata.json under '$resourceRootPath'."
}

Write-Output "Found $($metadataFiles.Count) resource metadata file(s)."

# ------------------------------------------------------------
# Determine Git base reference
# ------------------------------------------------------------

$forceInitialPublish = $false

if ([string]::IsNullOrWhiteSpace($BaseRef)) {

    $previousVersionCommit = @(
        Invoke-Git `
            -GitArguments @(
                'log',
                '-1',
                '--format=%H',
                '--grep=^chore: update resource package versions'
            ) `
            -ErrorMessage 'Unable to find the previous resource version commit.'
    )

    $BaseRef = ($previousVersionCommit -join "`n").Trim()

    if ([string]::IsNullOrWhiteSpace($BaseRef)) {

        $commitCount = @(
            Invoke-Git `
                -GitArguments @('rev-list', '--count', 'HEAD') `
                -ErrorMessage 'Unable to determine repository history.'
        )

        if ([int]($commitCount | Select-Object -First 1) -lt 2) {
            throw 'Insufficient Git history to determine the initial publishing base. Provide -BaseRef explicitly.'
        }

        $forceInitialPublish = $true
        $BaseRef = 'HEAD^'
    }
}

# Validate the base reference.

Invoke-Git `
    -GitArguments @('rev-parse', '--verify', "$BaseRef^{commit}") `
    -ErrorMessage "Invalid Git base reference '$BaseRef'." |
    Out-Null

Write-Output "Using Git base reference: $BaseRef"

# ------------------------------------------------------------
# Process resources
# ------------------------------------------------------------

$changedMetadataPaths = [System.Collections.Generic.List[string]]::new()

$publishedCount = 0

foreach ($metadataFile in $metadataFiles) {

    Write-Output "Checking resource: $($metadataFile.Directory.Name)"

    # Resolve the corresponding Terraform module.
    # The module path is relative to the configured resource root.

    $modulePath = Join-Path `
        (Join-Path $resourceRootPath 'modules') `
        $metadataFile.Directory.Name

    $additionalPaths = @()

    if (Test-Path -LiteralPath $modulePath -PathType Container) {

        $additionalPaths = @(
            Get-RepositoryRelativePath -FullPath $modulePath
        )
    }

    # Build named arguments explicitly.

    $bumpArguments = @{
        MetadataPath    = $metadataFile.FullName
        BaseRef         = $BaseRef
        AdditionalPaths = $additionalPaths
        PatchLimit      = $PatchLimit
        MinorLimit      = $MinorLimit
        ErrorAction     = 'Stop'
    }

    if ($forceInitialPublish) {
        $bumpArguments.Force = $true
    }

    # Execute metadata version bump.

    $bumpOutput = @(
        & (Join-Path $PSScriptRoot 'metadata-version-bump.ps1') @bumpArguments
    )

    if ($bumpOutput.Count -eq 0) {
        throw "Version bump script returned no output for '$($metadataFile.FullName)'."
    }

    try {
        $bumpResult = (
            $bumpOutput -join "`n"
        ) | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "Invalid JSON returned by metadata-version-bump.ps1 for '$($metadataFile.FullName)': $($_.Exception.Message)"
    }

    if ($null -eq $bumpResult.changed) {
        throw "Version bump result for '$($metadataFile.FullName)' is missing the 'changed' property."
    }

    if (-not $bumpResult.changed) {
        Write-Output "No changes detected for $($metadataFile.Directory.Name)."
        continue
    }

    if ([string]::IsNullOrWhiteSpace([string]$bumpResult.resourceType) -or
        [string]::IsNullOrWhiteSpace([string]$bumpResult.version)) {
        throw "Version bump result for '$($metadataFile.FullName)' is missing resourceType or version."
    }

    $metadataPath = [string]$bumpResult.metadataPath

    if ([string]::IsNullOrWhiteSpace($metadataPath)) {
        $metadataPath = $metadataFile.FullName
    }

    $changedMetadataPaths.Add($metadataPath)

    Write-Output "Packaging $($bumpResult.resourceType)@$($bumpResult.version)"

    # Publish the Universal Package.

    $publishArguments = @{
        PackagePath  = Split-Path -Parent $metadataFile.FullName
        Organization = $Organization
        Project      = $Project
        Feed         = $Feed
        Force        = [bool]$Force
        ErrorAction  = 'Stop'
    }

    & (Join-Path $PSScriptRoot 'publish-universal-packages.ps1') @publishArguments

    if ($LASTEXITCODE -ne 0) {
        throw "Publishing $($bumpResult.resourceType)@$($bumpResult.version) failed with exit code $LASTEXITCODE."
    }

    $publishedCount++

    Write-Output "Successfully processed $($bumpResult.resourceType)@$($bumpResult.version)."
}

# ------------------------------------------------------------
# Commit updated metadata
# ------------------------------------------------------------

if ($CommitVersions -and $changedMetadataPaths.Count -gt 0) {

    $sourceBranch = $env:BUILD_SOURCEBRANCH

    if ([string]::IsNullOrWhiteSpace($sourceBranch) -or
        -not $sourceBranch.StartsWith('refs/heads/')) {

        throw 'Automatic metadata commits are only supported on a branch build (refs/heads/*).'
    }

    $githubRemoteUrl = $null
    $githubTokenValue = $null

    # Resolve GitHub repository if required.

    if ($CommitVersionsToGitHub) {

        $githubTokenValue = $env:GH_TOKEN

        if ([string]::IsNullOrWhiteSpace($githubTokenValue)) {
            $githubTokenValue = $env:GITHUB_TOKEN
        }

        if ([string]::IsNullOrWhiteSpace($githubTokenValue)) {
            throw 'GitHub credentials are missing. Add the secret variable named githubToken to the PlatformCoreLZ variable group.'
        }

        $repositoryMapPath = Join-Path $script:RepositoryRoot 'repository-map.json'

        if (-not (Test-Path -LiteralPath $repositoryMapPath -PathType Leaf)) {
            throw "Repository map '$repositoryMapPath' is required."
        }

        try {
            $repositoryMap = Get-Content `
                -LiteralPath $repositoryMapPath `
                -Raw |
                ConvertFrom-Json -ErrorAction Stop
        }
        catch {
            throw "Unable to read repository map: $($_.Exception.Message)"
        }

        $githubOwner = [string]$repositoryMap.centralRepository.github.owner
        $githubRepository = [string]$repositoryMap.centralRepository.github.name

        if ([string]::IsNullOrWhiteSpace($githubOwner) -or
            [string]::IsNullOrWhiteSpace($githubRepository)) {

            throw 'Repository map is missing the canonical GitHub owner or repository name.'
        }

        $githubRemoteUrl = "https://github.com/$githubOwner/$githubRepository.git"
    }

    # Configure Git author.

    Invoke-Git `
        -GitArguments @('config', 'user.name', 'Azure Pipelines') `
        -ErrorMessage 'Unable to configure Git commit author.' |
        Out-Null

    Invoke-Git `
        -GitArguments @('config', 'user.email', 'azure-pipelines@users.noreply.github.com') `
        -ErrorMessage 'Unable to configure Git commit email.' |
        Out-Null

    # Stage changed metadata.

    $repositoryRelativePaths = @(
        foreach ($path in $changedMetadataPaths) {

            if ([IO.Path]::IsPathRooted($path)) {
                Get-RepositoryRelativePath -FullPath $path
            }
            else {
                $path.Replace('\', '/')
            }
        }
    )

    Invoke-Git `
        -GitArguments (@('add', '--') + $repositoryRelativePaths) `
        -ErrorMessage 'Unable to stage updated resource metadata.' |
        Out-Null

    # Verify staged changes.

    $stagedChanges = @(
        Invoke-Git `
            -GitArguments @('diff', '--cached', '--name-only') `
            -ErrorMessage 'Unable to verify staged metadata changes.'
    )

    if ($stagedChanges.Count -eq 0) {
        throw 'No staged metadata changes were found. Nothing can be committed.'
    }

    # Commit.

    Invoke-Git `
        -GitArguments @(
            'commit',
            '-m',
            'chore: update resource package versions [skip ci]'
        ) `
        -ErrorMessage 'Unable to commit updated resource metadata.' |
        Out-Null

    # Push to GitHub or Azure DevOps.

    if ($CommitVersionsToGitHub) {

        $encodedToken = [Convert]::ToBase64String(
            [Text.Encoding]::UTF8.GetBytes(
                "x-access-token:$githubTokenValue"
            )
        )

        $priorGitConfig = @{
            Count  = $env:GIT_CONFIG_COUNT
            Key0   = $env:GIT_CONFIG_KEY_0
            Value0 = $env:GIT_CONFIG_VALUE_0
        }

        try {

            $env:GIT_CONFIG_COUNT = '1'
            $env:GIT_CONFIG_KEY_0 = 'http.https://github.com/.extraheader'
            $env:GIT_CONFIG_VALUE_0 = "AUTHORIZATION: Basic $encodedToken"

            Invoke-Git `
                -GitArguments @(
                    'push',
                    $githubRemoteUrl,
                    "HEAD:$sourceBranch"
                ) `
                -ErrorMessage "Unable to push updated metadata to canonical GitHub branch '$sourceBranch'." |
                Out-Null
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

        Invoke-Git `
            -GitArguments @(
                'push',
                'origin',
                "HEAD:$sourceBranch"
            ) `
            -ErrorMessage "Unable to push updated metadata to '$sourceBranch'. Ensure the pipeline identity has repository write permission." |
            Out-Null
    }

    Write-Output 'Successfully committed and pushed resource metadata changes.'
}

# ------------------------------------------------------------
# Final summary
# ------------------------------------------------------------

if ($publishedCount -eq 0) {

    Write-Output 'No resource changes were found; no packages were published.'
}
else {

    Write-Output "Published $publishedCount changed resource package(s)."
}

if ($CommitVersions -and $changedMetadataPaths.Count -eq 0) {
    Write-Output 'No metadata changes were available to commit.'
}
