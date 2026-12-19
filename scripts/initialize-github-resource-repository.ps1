[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[a-z0-9][a-z0-9-]*$')]
    [string] $ResourceType,

    [string] $RepositoryMapPath = (Join-Path (Join-Path $PSScriptRoot '..') 'repository-map.json'),

    [string] $GitHubOwner,

    [string] $ResourceSourcePath = (Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'terraform') $ResourceType),

    [ValidateNotNullOrEmpty()]
    [string] $GitHubServiceConnection = 'SPN-GITHUB-PLATFORMCORE-01',

    [string] $GitHubToken
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'repository-map-helpers.ps1')

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    throw 'Git is required to initialize a GitHub resource repository.'
}
$token = [string]$GitHubToken
if ([string]::IsNullOrWhiteSpace($token) -or $token -match '^\$\([^)]+\)$') {
    $token = $env:GH_TOKEN
}
if ([string]::IsNullOrWhiteSpace($token) -or $token -match '^\$\([^)]+\)$') {
    $token = $env:GITHUB_TOKEN
}
if ([string]::IsNullOrWhiteSpace($token) -or $token -match '^\$\([^)]+\)$') {
    throw 'GitHub credentials are missing. Add the secret variable named githubToken to the PlatformCoreLZ variable group.'
}

$targets = Get-RepositoryTargets -ResourceType $ResourceType -RepositoryMapPath $RepositoryMapPath
$owner = $GitHubOwner
if ([string]::IsNullOrWhiteSpace($owner)) {
    $owner = [string]$targets.CentralRepository.github.owner
}
$repositoryName = [string]$targets.Resource.githubRepository
$sourcePath = (Resolve-Path -LiteralPath $ResourceSourcePath).Path
if (Test-Path -LiteralPath (Join-Path $sourcePath 'modules') -PathType Container) {
    throw "Independent resource source '$sourcePath' must not contain a modules folder; common modules belong under 'terraform/modules/$ResourceType'."
}
$branch = $targets.ResourceBranch
$commonBranch = $targets.Branch
if ([string]::IsNullOrWhiteSpace($owner) -or [string]::IsNullOrWhiteSpace($repositoryName)) {
    throw "Repository map is missing the GitHub owner or repository name for '$ResourceType'."
}
if ($owner -notmatch '^[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})$' -or
    $repositoryName -notmatch '^[A-Za-z0-9_.-]+$') {
    throw 'The mapped GitHub owner or repository name contains unsupported characters.'
}

$remoteUrl = "https://github.com/$owner/$repositoryName.git"
$encodedToken = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("x-access-token:$token"))
$priorGitConfig = @{
    Count = $env:GIT_CONFIG_COUNT
    Key0  = $env:GIT_CONFIG_KEY_0
    Value0 = $env:GIT_CONFIG_VALUE_0
}
$env:GIT_CONFIG_COUNT = '1'
$env:GIT_CONFIG_KEY_0 = 'http.https://github.com/.extraheader'
$env:GIT_CONFIG_VALUE_0 = "AUTHORIZATION: Basic $encodedToken"

$temporaryRepository = Join-Path ([IO.Path]::GetTempPath()) "github-resource-$([guid]::NewGuid().ToString('N'))"
try {
    $remoteBranches = @(& git ls-remote --heads $remoteUrl)
    if ($LASTEXITCODE -ne 0) {
        throw "Unable to inspect GitHub repository '$owner/$repositoryName'. Verify the token and repository access."
    }

    $branchExists = $false
    foreach ($remoteBranch in $remoteBranches) {
        if ($remoteBranch -match "refs/heads/$([regex]::Escape($branch))$") {
            $branchExists = $true
            break
        }
    }
    if (-not $branchExists -and $remoteBranches.Count -gt 0) {
        throw "GitHub repository '$owner/$repositoryName' has existing branches but not '$branch'. Migrate it explicitly; initialization will not overwrite it."
    }

    if ($branchExists) {
        & git clone --quiet --single-branch --branch $branch $remoteUrl $temporaryRepository
        if ($LASTEXITCODE -ne 0) {
            throw "Unable to clone GitHub repository '$owner/$repositoryName' on '$branch'."
        }
    }
    else {
        New-Item -ItemType Directory -Path $temporaryRepository | Out-Null
        & git -C $temporaryRepository init --quiet --initial-branch $branch
        if ($LASTEXITCODE -ne 0) {
            throw "Unable to initialize the local repository for '$ResourceType'."
        }
    }

    $resourceTerraformDirectory = Join-Path (Join-Path $temporaryRepository 'terraform') $ResourceType
    New-Item -ItemType Directory -Path $resourceTerraformDirectory -Force | Out-Null
    if ($branchExists) {
        $legacyTerraformItems = @(
            Get-ChildItem -LiteralPath $temporaryRepository -Force |
                Where-Object {
                    -not $_.PSIsContainer -and (
                        $_.Name -ceq 'metadata.json' -or
                        $_.Name -ceq '.terraform.lock.hcl' -or
                        $_.Name -match '\.tf(vars(\.json)?|)$'
                    )
                }
        )
        foreach ($item in $legacyTerraformItems) {
            $destination = Join-Path $resourceTerraformDirectory $item.Name
            if (Test-Path -LiteralPath $destination) {
                throw "Both repository-root and terraform/$ResourceType contain '$($item.Name)'. Resolve the layout conflict manually before provisioning."
            }
            Move-Item -LiteralPath $item.FullName -Destination $destination
        }
    }

    foreach ($legacyModulesPath in @(
        (Join-Path $temporaryRepository 'modules'),
        (Join-Path $resourceTerraformDirectory 'modules')
    )) {
        if (Test-Path -LiteralPath $legacyModulesPath -PathType Container) {
            Remove-Item -LiteralPath $legacyModulesPath -Recurse -Force
        }
    }

    $existingMetadataVersion = $null
    $resourceMetadata = Join-Path $resourceTerraformDirectory 'metadata.json'
    if (Test-Path -LiteralPath $resourceMetadata -PathType Leaf) {
        try {
            $existingResourceMetadata = Get-Content -LiteralPath $resourceMetadata -Raw | ConvertFrom-Json -ErrorAction Stop
            if (-not [string]::IsNullOrWhiteSpace([string]$existingResourceMetadata.version)) {
                $existingMetadataVersion = [string]$existingResourceMetadata.version
            }
        }
        catch {
            throw "Unable to read existing resource metadata '$resourceMetadata': $($_.Exception.Message)"
        }
    }

    $sourceRelativeFiles = @{}
    foreach ($sourceFile in Get-ChildItem -LiteralPath $sourcePath -File -Recurse -Force) {
        $relativePath = [IO.Path]::GetRelativePath($sourcePath, $sourceFile.FullName).Replace('\', '/')
        if ($relativePath.Split('/')[0] -in @('.git', '.github', '.azure-pipelines', '.terraform')) {
            continue
        }
        $sourceRelativeFiles[$relativePath] = $sourceFile.FullName
    }

    foreach ($destinationFile in Get-ChildItem -LiteralPath $resourceTerraformDirectory -File -Recurse -Force) {
        $relativePath = [IO.Path]::GetRelativePath($resourceTerraformDirectory, $destinationFile.FullName).Replace('\', '/')
        if (-not $sourceRelativeFiles.ContainsKey($relativePath)) {
            Remove-Item -LiteralPath $destinationFile.FullName -Force
        }
    }

    foreach ($relativePath in $sourceRelativeFiles.Keys) {
        $destinationFile = Join-Path $resourceTerraformDirectory ($relativePath.Replace('/', [IO.Path]::DirectorySeparatorChar))
        $destinationDirectory = Split-Path -Parent $destinationFile
        New-Item -ItemType Directory -Path $destinationDirectory -Force | Out-Null
        Copy-Item -LiteralPath $sourceRelativeFiles[$relativePath] -Destination $destinationFile -Force
    }

    if (Test-Path -LiteralPath $resourceMetadata -PathType Leaf) {
        try {
            $resourceMetadataObject = Get-Content -LiteralPath $resourceMetadata -Raw | ConvertFrom-Json -ErrorAction Stop
            if ($existingMetadataVersion) {
                $resourceMetadataObject.version = $existingMetadataVersion
            }
            elseif ([string]::IsNullOrWhiteSpace([string]$resourceMetadataObject.version)) {
                $resourceMetadataObject | Add-Member -NotePropertyName version -NotePropertyValue '0.0.0' -Force
            }
            $resourceMetadataObject | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $resourceMetadata -Encoding utf8
        }
        catch {
            throw "Unable to normalize resource metadata '$resourceMetadata': $($_.Exception.Message)"
        }
    }

    $commonRepositoryRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
    $repositoryMapSource = Join-Path $commonRepositoryRoot 'repository-map.json'
    if (Test-Path -LiteralPath $repositoryMapSource -PathType Leaf) {
        Copy-Item -LiteralPath $repositoryMapSource -Destination (Join-Path $temporaryRepository 'repository-map.json') -Force
    }

    foreach ($canonicalFolder in @('scripts', 'azure-pipelines')) {
        $sourceFolder = Join-Path $commonRepositoryRoot $canonicalFolder
        $destinationFolder = Join-Path $temporaryRepository $canonicalFolder
        if (Test-Path -LiteralPath $sourceFolder -PathType Container) {
            New-Item -ItemType Directory -Path $destinationFolder -Force | Out-Null
            foreach ($sourceFile in Get-ChildItem -LiteralPath $sourceFolder -File -Recurse -Force) {
                $relativePath = [IO.Path]::GetRelativePath($sourceFolder, $sourceFile.FullName).Replace('\', '/')
                $topLevelSegment = $relativePath.Split('/')[0]
                if ($topLevelSegment -in @('.git', '.terraform')) {
                    continue
                }
                $destinationFile = Join-Path $destinationFolder ($relativePath.Replace('/', [IO.Path]::DirectorySeparatorChar))
                New-Item -ItemType Directory -Path (Split-Path -Parent $destinationFile) -Force | Out-Null
                Copy-Item -LiteralPath $sourceFile.FullName -Destination $destinationFile -Force
            }
        }
    }

    foreach ($pipelineName in @('build.yml', 'deploy.yml')) {
        $pipelinePath = Join-Path $temporaryRepository (Join-Path 'azure-pipelines' $pipelineName)
        if (Test-Path -LiteralPath $pipelinePath -PathType Leaf) {
            $pipelineContent = Get-Content -LiteralPath $pipelinePath -Raw
            $pipelineContent = [regex]::Replace(
                $pipelineContent,
                '(?ms)(  - name: deploymentMode.*?^    default:\s*)[^\r\n]+',
                '${1}resource'
            )
            $pipelineContent = [regex]::Replace(
                $pipelineContent,
                '(?ms)(  - name: deploymentMode.*?^    values:\r?\n)(?:      - [^\r\n]+\r?\n)+',
                '${1}      - resource' + "`n"
            )
            $pipelineContent = [regex]::Replace(
                $pipelineContent,
                '(?ms)(  - name: resourceType.*?^    default:\s*)[^\r\n]+',
                "`${1}$ResourceType"
            )
            $pipelineContent = [regex]::Replace(
                $pipelineContent,
                '(?ms)(  - name: resourceType.*?^    values:\r?\n)(?:      - [^\r\n]+\r?\n)+',
                '${1}      - ' + $ResourceType + "`n"
            )

            if ($pipelineName -eq 'build.yml') {
                $pipelineContent = [regex]::Replace(
                    $pipelineContent,
                    '(?ms)^trigger:\s*\r?\n(?:  branches:\r?\n(?:    include:\r?\n(?:      - [^\r\n]+\r?\n)+))?',
                    "trigger:`n  branches:`n    include:`n      - $branch`n"
                )
            }
            else {
                $pipelineContent = [regex]::Replace(
                    $pipelineContent,
                    '(?ms)^trigger:\s*[^\r\n]*\r?\n(?:  branches:\r?\n(?:    include:\r?\n(?:      - [^\r\n]+\r?\n)+))?',
                    "trigger:`n  branches:`n    include:`n      - $branch`n"
                )
            }
            Set-Content -LiteralPath $pipelinePath -Value $pipelineContent -Encoding utf8
        }
    }

    $resourceBuildTemplate = Join-Path $temporaryRepository 'azure-pipelines\pipeline-templates\build-pipeline-template.yml'
    if (Test-Path -LiteralPath $resourceBuildTemplate -PathType Leaf) {
        $templateContent = Get-Content -LiteralPath $resourceBuildTemplate -Raw
        $templateContent = [regex]::Replace(
            $templateContent,
            '(?ms)^\s+- task: PowerShell@2\r?\n\s+displayName: Fetch the latest provisioned catalog.*?(?=^\s+- task:)',
            ''
        )
        Set-Content -LiteralPath $resourceBuildTemplate -Value $templateContent -Encoding utf8
    }

    $pipelineDirectory = Join-Path $temporaryRepository '.azure-pipelines'
    New-Item -ItemType Directory -Path $pipelineDirectory -Force | Out-Null
    $commonRepository = "$([string]$targets.CentralRepository.github.owner)/$([string]$targets.CentralRepository.github.name)"
    $pipeline = @'
trigger: none
pr: none

schedules:
  - cron: "0 2 * * *"
    displayName: Daily repository synchronization
    branches:
      include:
        - main
        - feature
        - local
    always: true

resources:
  repositories:
    - repository: common
      type: github
      name: __COMMON_REPOSITORY__
      endpoint: __GITHUB_SERVICE_CONNECTION__
      ref: refs/heads/__COMMON_BRANCH__

pool:
  vmImage: ubuntu-latest

steps:
  - checkout: self
    persistCredentials: true
    path: resource

  - checkout: common
    persistCredentials: true
    path: common

  - task: PowerShell@2
    displayName: Synchronize current resource branch to common and Azure Repos
    inputs:
      targetType: inline
      pwsh: true
      script: |
        $resourcePath = Join-Path $env:PIPELINE_WORKSPACE 'resource'
        $commonPath = Join-Path $env:PIPELINE_WORKSPACE 'common'
        $resourceType = '__RESOURCE_TYPE__'
        & (Join-Path $commonPath 'scripts/sync-resource-repository.ps1') `
          -ResourceType $resourceType `
          -ResourceRepositoryPath $resourcePath `
          -CommonRepositoryPath $commonPath `
          -AzureOrganization '$(System.CollectionUri)' `
          -AzureProject '$(System.TeamProject)' `
          -TargetBranch '$(Build.SourceBranchName)'
        if ($LASTEXITCODE -ne 0) {
          throw "Resource synchronization failed with exit code $LASTEXITCODE."
        }
    env:
      AZURE_DEVOPS_EXT_PAT: $(System.AccessToken)
'@
    $pipeline = $pipeline.Replace('__COMMON_REPOSITORY__', $commonRepository).
        Replace('__COMMON_BRANCH__', $commonBranch).
        Replace('__RESOURCE_TYPE__', $ResourceType).
        Replace('__GITHUB_SERVICE_CONNECTION__', $GitHubServiceConnection)
    Set-Content -LiteralPath (Join-Path $pipelineDirectory 'resource-sync.yml') -Value $pipeline -Encoding utf8

    & git -C $temporaryRepository config user.name 'Resource Repository Bootstrap'
    if ($LASTEXITCODE -ne 0) { throw 'Unable to configure the bootstrap Git author name.' }
    & git -C $temporaryRepository config user.email 'resource-repository-bootstrap@users.noreply.github.com'
    if ($LASTEXITCODE -ne 0) { throw 'Unable to configure the bootstrap Git author email.' }
    & git -C $temporaryRepository add --all
    if ($LASTEXITCODE -ne 0) { throw "Unable to stage '$ResourceType' repository content." }
    & git -C $temporaryRepository diff --cached --quiet
    $stagedChanges = $LASTEXITCODE
    if ($stagedChanges -gt 1) { throw "Unable to inspect staged changes for '$ResourceType'." }
    if ($stagedChanges -eq 0) {
        Write-Output "GitHub repository '$owner/$repositoryName' already has its Azure Pipelines synchronization definition."
        return
    }

    $commitMessage = if ($branchExists) {
        'ci: add Azure Pipelines resource synchronization'
    }
    else {
        "Initialize $ResourceType resource repository"
    }
    & git -C $temporaryRepository commit --quiet -m $commitMessage
    if ($LASTEXITCODE -ne 0) { throw "Unable to commit '$ResourceType' repository content." }
    if (-not $branchExists) {
        & git -C $temporaryRepository remote add origin $remoteUrl
        if ($LASTEXITCODE -ne 0) { throw "Unable to configure the GitHub remote for '$ResourceType'." }
    }
    & git -C $temporaryRepository push --quiet origin "HEAD:refs/heads/$branch"
    if ($LASTEXITCODE -ne 0) {
        throw "Unable to publish '$ResourceType' repository content to '$owner/$repositoryName' on '$branch'."
    }

    if ($branchExists) {
        Write-Output "Installed the Azure Pipelines synchronization definition in '$owner/$repositoryName' on '$branch'."
    }
    else {
        Write-Output "Initialized GitHub repository '$owner/$repositoryName' from '$sourcePath' on '$branch'."
    }
}
finally {
    if (Test-Path -LiteralPath $temporaryRepository) {
        Remove-Item -LiteralPath $temporaryRepository -Recurse -Force
    }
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
