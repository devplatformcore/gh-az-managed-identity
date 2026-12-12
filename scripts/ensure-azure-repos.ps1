[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[a-z0-9][a-z0-9-]*$')]
    [string] $ResourceType,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string] $Organization,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string] $Project,

    [string] $RepositoryMapPath = (Join-Path (Join-Path $PSScriptRoot '..') 'repository-map.json'),

    [switch] $CreateMissing
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'repository-map-helpers.ps1')

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw 'Azure CLI (az) is required to check or create Azure Repos repositories.'
}
if ([string]::IsNullOrWhiteSpace($env:AZURE_DEVOPS_EXT_PAT)) {
    throw 'Set AZURE_DEVOPS_EXT_PAT to an Azure DevOps token with repository read access; repository creation also requires repository create permission.'
}

$targets = Get-RepositoryTargets -ResourceType $ResourceType -RepositoryMapPath $RepositoryMapPath
$centralName = [string]$targets.CentralRepository.azureRepos.name
$resourceName = [string]$targets.Resource.azureRepository
if ([string]::IsNullOrWhiteSpace($centralName) -or [string]::IsNullOrWhiteSpace($resourceName)) {
    throw "Repository map is missing the Azure Repos repository name for '$ResourceType' or the central repository."
}
foreach ($repoName in @($centralName, $resourceName)) {
    if ($repoName -notmatch '^[A-Za-z0-9_.-]+$') {
        throw "Repository name '$repoName' contains unsupported characters."
    }
}

$repoListOutput = @(& az repos list --org $Organization --project $Project --output json --only-show-errors 2>&1)
if ($LASTEXITCODE -ne 0) {
    $details = ($repoListOutput | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine
    throw "Unable to list Azure Repos repositories in project '$Project' at '$Organization'. Verify AZURE_DEVOPS_EXT_PAT and project access. $details"
}

try {
    $repos = (($repoListOutput | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine) |
        ConvertFrom-Json -ErrorAction Stop
}
catch {
    throw "Azure CLI returned invalid repository-list JSON: $($_.Exception.Message)"
}

$existingNames = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($repo in @($repos)) {
    if (-not [string]::IsNullOrWhiteSpace([string]$repo.name)) {
        $null = $existingNames.Add([string]$repo.name)
    }
}

$repositoryNames = @($centralName, $resourceName) | Select-Object -Unique
foreach ($repoName in $repositoryNames) {
    if ($existingNames.Contains($repoName)) {
        Write-Output "Azure Repos repository '$repoName' exists in project '$Project'."
        continue
    }

    if (-not $CreateMissing) {
        throw "Required Azure Repos repository '$repoName' does not exist in project '$Project'. Run this script with -CreateMissing to provision it."
    }

    $createOutput = @(& az repos create --name $repoName --org $Organization --project $Project --only-show-errors --output json 2>&1)
    if ($LASTEXITCODE -ne 0) {
        $details = ($createOutput | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine

        $refreshOutput = @(& az repos list --org $Organization --project $Project --output json --only-show-errors 2>&1)
        if ($LASTEXITCODE -eq 0) {
            try {
                $refreshRepos = (($refreshOutput | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine) |
                    ConvertFrom-Json -ErrorAction Stop
                if (@($refreshRepos).Name -contains $repoName) {
                    $null = $existingNames.Add($repoName)
                    Write-Output "Azure Repos repository '$repoName' exists in project '$Project' after the concurrent create attempt."
                    continue
                }
            }
            catch {
                # Fall through to the original creation error if the refresh response is invalid.
            }
        }

        throw "Unable to create Azure Repos repository '$repoName' in project '$Project'. $details"
    }

    $null = $existingNames.Add($repoName)
    Write-Output "Created Azure Repos repository '$repoName' in project '$Project'."
}
