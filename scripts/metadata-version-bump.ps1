[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $MetadataPath,

    [string] $BaseRef,

    [string[]] $AdditionalPaths = @(),

    [ValidateRange(1, 100)]
    [int] $PatchLimit = 100,

    [ValidateRange(1, 100)]
    [int] $MinorLimit = 100,

    [switch] $Force
)

$ErrorActionPreference = 'Stop'

function Get-RepositoryRoot {
    param([string] $StartPath)

    $root = & git -C $StartPath rev-parse --show-toplevel 2>$null
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($root)) {
        throw 'Unable to find the Git repository root.'
    }

    return (Resolve-Path $root.Trim()).Path
}

function Test-ResourceChanged {
    param(
        [string] $RepositoryRoot,
        [string] $ResourceDirectory,
        [string] $Reference,
        [string[]] $RelatedPaths
    )

    if ($Force) {
        return $true
    }

    if ([string]::IsNullOrWhiteSpace($Reference)) {
        $Reference = 'HEAD^'
    }

    $relativePath = [IO.Path]::GetRelativePath($RepositoryRoot, $ResourceDirectory).Replace('\', '/')
    & git -C $RepositoryRoot rev-parse --verify "$Reference^{commit}" *> $null
    if ($LASTEXITCODE -ne 0) {
        if ($Reference -eq 'HEAD^') {
            return $true
        }

        throw "Git reference '$Reference' does not exist."
    }

    $pathFilters = @($relativePath) + @(
        $RelatedPaths |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
            ForEach-Object { $_.Replace('\', '/') }
    )
    $changedFiles = & git -C $RepositoryRoot diff --name-only --diff-filter=ACMRTUXB "$Reference...HEAD" -- @pathFilters
    if ($LASTEXITCODE -ne 0) {
        throw "Unable to compare resource changes against '$Reference'."
    }

    return (@($changedFiles).Count -gt 0)
}

$resolvedMetadataPath = (Resolve-Path -LiteralPath $MetadataPath).Path
$resourceDirectory = Split-Path -Parent $resolvedMetadataPath
$repositoryRoot = Get-RepositoryRoot -StartPath $resourceDirectory
$resourceChanged = Test-ResourceChanged `
    -RepositoryRoot $repositoryRoot `
    -ResourceDirectory $resourceDirectory `
    -Reference $BaseRef `
    -RelatedPaths $AdditionalPaths

$metadata = Get-Content -LiteralPath $resolvedMetadataPath -Raw | ConvertFrom-Json
if ([string]::IsNullOrWhiteSpace($metadata.name) -or
    [string]::IsNullOrWhiteSpace($metadata.resourceType) -or [string]::IsNullOrWhiteSpace($metadata.version)) {
    throw "Metadata '$resolvedMetadataPath' must contain name, resourceType, and version."
}

if ($metadata.name -notmatch '^[a-z0-9][a-z0-9-]*$' -or $metadata.resourceType -notmatch '^[a-z0-9][a-z0-9-]*$') {
    throw 'Metadata name and resourceType must contain lowercase letters, digits, and hyphens only.'
}

if ($metadata.name -ne $metadata.resourceType) {
    throw "Metadata name '$($metadata.name)' must match resourceType '$($metadata.resourceType)'."
}

if ($metadata.version -notmatch '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$') {
    throw "Metadata version '$($metadata.version)' must be a stable SemVer version (major.minor.patch)."
}

$version = [regex]::Match($metadata.version, '^(?<major>\d+)\.(?<minor>\d+)\.(?<patch>\d+)$')
$major = [int] $version.Groups['major'].Value
$minor = [int] $version.Groups['minor'].Value
$patch = [int] $version.Groups['patch'].Value
if ($minor -gt $MinorLimit -or $patch -gt $PatchLimit) {
    throw "Metadata version '$($metadata.version)' exceeds the configured minor/patch limit."
}

if ($resourceChanged) {
    if ($patch -lt $PatchLimit) {
        $patch++
    }
    elseif ($minor -lt $MinorLimit) {
        $minor++
        $patch = 0
    }
    else {
        $major++
        $minor = 0
        $patch = 0
    }

    $metadata.version = "$major.$minor.$patch"
    $metadata | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $resolvedMetadataPath -Encoding utf8
}

[pscustomobject]@{
    changed      = $resourceChanged
    name         = $metadata.name
    resourceType = $metadata.resourceType
    version      = $metadata.version
    metadataPath = [IO.Path]::GetRelativePath($repositoryRoot, $resolvedMetadataPath).Replace('\', '/')
} | ConvertTo-Json -Compress