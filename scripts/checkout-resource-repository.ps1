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

    [Parameter(Mandatory)]
    [string] $DestinationPath,

    [string] $RepositoryMapPath = (Join-Path (Join-Path $PSScriptRoot '..') 'repository-map.json'),

    [string] $AzureRepositoryBaseUrl
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'repository-map-helpers.ps1')

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    throw 'Git is required to check out a resource repository.'
}
if ([string]::IsNullOrWhiteSpace($env:AZURE_DEVOPS_EXT_PAT)) {
    throw 'AZURE_DEVOPS_EXT_PAT is required to check out the Azure Repos resource repository.'
}

$targets = Get-RepositoryTargets -ResourceType $ResourceType -RepositoryMapPath $RepositoryMapPath
$repositoryName = [string]$targets.Resource.azureRepository
$checkoutRef = $targets.ResourceBranch
if ([string]::IsNullOrWhiteSpace($repositoryName)) {
    throw "Repository map is missing the Azure Repos repository name for '$ResourceType'."
}

$resolvedDestination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($DestinationPath)
if (Test-Path -LiteralPath $resolvedDestination) {
    $existingItems = @(Get-ChildItem -LiteralPath $resolvedDestination -Force)
    if ($existingItems.Count -gt 0) {
        throw "Destination '$resolvedDestination' must be absent or empty before checking out the resource repository."
    }
}
else {
    $parentDirectory = Split-Path -Parent $resolvedDestination
    if ($parentDirectory) {
        New-Item -ItemType Directory -Path $parentDirectory -Force | Out-Null
    }
}

$organizationUrl = $Organization.TrimEnd('/')
$projectPath = [Uri]::EscapeDataString($Project)
$repositoryPath = [Uri]::EscapeDataString($repositoryName)
if ([string]::IsNullOrWhiteSpace($AzureRepositoryBaseUrl)) {
    $AzureRepositoryBaseUrl = "$organizationUrl/$projectPath/_git"
}
$remoteUrl = "$($AzureRepositoryBaseUrl.TrimEnd('/'))/$repositoryPath"
$encodedToken = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(":$env:AZURE_DEVOPS_EXT_PAT"))
$priorGitConfig = @{
    Count  = $env:GIT_CONFIG_COUNT
    Key0   = $env:GIT_CONFIG_KEY_0
    Value0 = $env:GIT_CONFIG_VALUE_0
}
$env:GIT_CONFIG_COUNT = '1'
$env:GIT_CONFIG_KEY_0 = 'http.extraheader'
$env:GIT_CONFIG_VALUE_0 = "AUTHORIZATION: Basic $encodedToken"
try {
    & git clone --quiet --depth 1 --single-branch --branch $checkoutRef $remoteUrl $resolvedDestination
    if ($LASTEXITCODE -ne 0) {
        throw "Unable to check out Azure Repos repository '$repositoryName' at '$checkoutRef'. Verify its version tag or mapped branch exists and the pipeline identity has read access."
    }
    $terraformDirectory = Join-Path (Join-Path $resolvedDestination 'terraform') $ResourceType
    if (-not (Test-Path -LiteralPath $terraformDirectory -PathType Container) -or
        -not (Get-ChildItem -LiteralPath $terraformDirectory -Filter '*.tf' -File)) {
        throw "Azure Repos repository '$repositoryName' must contain the selected resource configuration under 'terraform/$ResourceType'."
    }
    if (Test-Path -LiteralPath (Join-Path $terraformDirectory 'modules') -PathType Container) {
        throw "Azure Repos repository '$repositoryName' must not contain a modules folder under 'terraform/$ResourceType'. Run repository provisioning to migrate its layout."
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

Write-Output "Checked out '$ResourceType' from Azure Repos repository '$repositoryName' at '$checkoutRef'."
