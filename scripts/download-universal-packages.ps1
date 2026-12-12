[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[a-z0-9][a-z0-9-]*$')]
    [string] $ResourceType,

    [Parameter(Mandatory)]
    [ValidatePattern('^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$')]
    [string] $Version,

    [ValidateSet('dev', 'stag', 'prod')]
    [string] $Environment,

    [Parameter(Mandatory)]
    [string] $Organization,

    [Parameter(Mandatory)]
    [string] $Project,

    [Parameter(Mandatory)]
    [string] $Feed,

    [Parameter(Mandatory)]
    [string] $DestinationPath,

    [string] $CatalogRootPath = (Join-Path (Join-Path $PSScriptRoot '..') 'terraform'),

    [switch] $Force
)

$ErrorActionPreference = 'Stop'

function Write-Step {
    param([string] $Message)
    Write-Host "`n==> $Message" -ForegroundColor Cyan
}

function Invoke-Az {
    param([string[]] $Arguments)

    & az @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "Azure CLI command failed with exit code $LASTEXITCODE."
    }
}

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw 'Azure CLI (az) is required to download universal packages.'
}

Write-Step 'Validating Azure DevOps CLI'
& az extension show --name azure-devops --only-show-errors *> $null
if ($LASTEXITCODE -ne 0) {
    Invoke-Az -Arguments @('extension', 'add', '--name', 'azure-devops', '--only-show-errors')
}

$resolvedDestinationPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($DestinationPath)
if (Test-Path -LiteralPath $resolvedDestinationPath) {
    $existingItems = @(Get-ChildItem -LiteralPath $resolvedDestinationPath -Force)
    if ($existingItems.Count -gt 0) {
        throw "Destination '$resolvedDestinationPath' must be empty."
    }
}

Write-Host "Organization : $Organization"
Write-Host "Project      : $Project"
Write-Host "Feed         : $Feed"
Write-Host "Package      : $ResourceType@$Version"
Write-Host "Destination  : $resolvedDestinationPath"

if ($WhatIfPreference) {
    $null = $PSCmdlet.ShouldProcess(
        "$ResourceType@$Version",
        "Download Universal Package into '$resolvedDestinationPath'"
    )
    return
}
$confirmed = $Force -or $PSCmdlet.ShouldProcess(
    "$ResourceType@$Version",
    "Download Universal Package into '$resolvedDestinationPath'"
)
if (-not $confirmed) {
    Write-Warning 'Operation cancelled. No Universal Package was downloaded.'
    return
}

if (-not (Test-Path -LiteralPath $resolvedDestinationPath)) {
    New-Item -ItemType Directory -Path $resolvedDestinationPath -Force | Out-Null
}

Write-Step 'Downloading package'
Invoke-Az -Arguments @(
    'artifacts', 'universal', 'download',
    '--organization', $Organization,
    '--project', $Project,
    '--scope', 'project',
    '--feed', $Feed,
    '--name', $ResourceType,
    '--version', $Version,
    '--path', $resolvedDestinationPath,
    '--only-show-errors'
)

$releaseManifestPath = Join-Path $resolvedDestinationPath 'release.json'
if (-not (Test-Path -LiteralPath $releaseManifestPath -PathType Leaf)) {
    throw "Downloaded package '$ResourceType@$Version' does not contain release.json."
}

$downloadedItems = @(Get-ChildItem -LiteralPath $resolvedDestinationPath -Force -Recurse)
if ($downloadedItems.Count -ne 1 -or
    $downloadedItems[0].PSIsContainer -or
    $downloadedItems[0].Name -cne 'release.json') {
    throw "Downloaded package '$ResourceType@$Version' must contain only release.json; Terraform files and other payloads are not allowed."
}

$releaseManifest = Get-Content -LiteralPath $releaseManifestPath -Raw | ConvertFrom-Json
$manifestProperties = @($releaseManifest.PSObject.Properties.Name | Sort-Object)
if ($manifestProperties.Count -ne 2 -or
    $manifestProperties[0] -cne 'name' -or
    $manifestProperties[1] -cne 'version' -or
    $releaseManifest.name -cne $ResourceType -or
    $releaseManifest.version -cne $Version) {
    throw "Downloaded release manifest does not match the requested package '$ResourceType@$Version'."
}

$metadataPath = Join-Path (Join-Path $CatalogRootPath $ResourceType) 'metadata.json'
if (-not (Test-Path -LiteralPath $metadataPath -PathType Leaf)) {
    throw "Catalog metadata for '$ResourceType' was not found at '$metadataPath'."
}
try {
    $metadata = Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json -ErrorAction Stop
}
catch {
    throw "Unable to read catalog metadata '$metadataPath': $($_.Exception.Message)"
}
if ([string]$metadata.name -cne $ResourceType -or
    [string]$metadata.resourceType -cne $ResourceType -or
    [string]$metadata.version -cne $Version) {
    throw "Published release '$ResourceType@$Version' does not match the current catalog metadata in '$metadataPath'."
}

Write-Output "Downloaded $ResourceType@$Version to '$resolvedDestinationPath'."
