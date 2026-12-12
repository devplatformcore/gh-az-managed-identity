[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory)]
    [string] $PackagePath,

    [Parameter(Mandatory)]
    [string] $Organization,

    [Parameter(Mandatory)]
    [string] $Project,

    [Parameter(Mandatory)]
    [string] $Feed,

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

$sourcePackagePath = (Resolve-Path -LiteralPath $PackagePath).Path
$stagedPackagePath = Join-Path ([IO.Path]::GetTempPath()) "resource-package-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $stagedPackagePath | Out-Null

try {
    Write-Step 'Validating package metadata'
    $metadataPath = Join-Path $sourcePackagePath 'metadata.json'
    if (-not (Test-Path -LiteralPath $metadataPath -PathType Leaf)) {
        throw "Package metadata was not found at '$metadataPath'."
    }

    $metadata = Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json
    if ($metadata.name -cnotmatch '^[a-z0-9][a-z0-9-]*$' -or
        $metadata.name -cne $metadata.resourceType -or [string]::IsNullOrWhiteSpace($metadata.description)) {
        throw 'metadata.json must have matching valid name/resourceType fields and a description.'
    }
    if ($metadata.version -notmatch '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$') {
        throw "Invalid package version '$($metadata.version)'."
    }

    $releaseManifestPath = Join-Path $stagedPackagePath 'release.json'
    [ordered]@{
        name    = [string]$metadata.name
        version = [string]$metadata.version
    } | ConvertTo-Json -Compress | Set-Content -LiteralPath $releaseManifestPath -Encoding utf8

    Write-Host "Organization : $Organization"
    Write-Host "Project      : $Project"
    Write-Host "Feed         : $Feed"
    Write-Host "Package      : $($metadata.name)@$($metadata.version)"
    Write-Host "Description  : $($metadata.description)"

    if ($WhatIfPreference) {
        $null = $PSCmdlet.ShouldProcess(
            "$($metadata.name)@$($metadata.version)",
            "Publish Universal Package to feed '$Feed'"
        )
        return
    }
    $confirmed = $Force -or $PSCmdlet.ShouldProcess(
        "$($metadata.name)@$($metadata.version)",
        "Publish Universal Package to feed '$Feed'"
    )
    if (-not $confirmed) {
        Write-Warning 'Operation cancelled. No Universal Package was published.'
        return
    }

    if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
        throw 'Azure CLI (az) is required to publish universal packages.'
    }

    Write-Step 'Validating Azure DevOps CLI'
    & az extension show --name azure-devops --only-show-errors *> $null
    if ($LASTEXITCODE -ne 0) {
        Invoke-Az -Arguments @('extension', 'add', '--name', 'azure-devops', '--only-show-errors')
    }

    $publishArguments = @(
        'artifacts', 'universal', 'publish',
        '--organization', $Organization,
        '--project', $Project,
        '--scope', 'project',
        '--feed', $Feed,
        '--name', $metadata.name,
        '--version', $metadata.version,
        '--description', $metadata.description,
        '--path', $stagedPackagePath,
        '--only-show-errors'
    )
    Write-Step 'Publishing package'
    $publishOutput = & az @publishArguments 2>&1
    if ($LASTEXITCODE -ne 0) {
        $publishError = $publishOutput -join [Environment]::NewLine
        $existingPackagePath = Join-Path ([IO.Path]::GetTempPath()) "resource-package-verify-$([guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $existingPackagePath | Out-Null
        try {
            $downloadArguments = @(
                'artifacts', 'universal', 'download',
                '--organization', $Organization,
                '--project', $Project,
                '--scope', 'project',
                '--feed', $Feed,
                '--name', $metadata.name,
                '--version', $metadata.version,
                '--path', $existingPackagePath,
                '--only-show-errors'
            )
            $downloadOutput = & az @downloadArguments 2>&1
            if ($LASTEXITCODE -ne 0) {
                throw "Universal Package publish failed: $publishError. Checking for an already-published identical package also failed: $($downloadOutput -join [Environment]::NewLine)"
            }

            $publishedItems = @(Get-ChildItem -LiteralPath $existingPackagePath -Force -Recurse)
            $identical = $false
            if ($publishedItems.Count -eq 1 -and
                -not $publishedItems[0].PSIsContainer -and
                $publishedItems[0].Name -ceq 'release.json') {
                $expectedHash = (Get-FileHash -LiteralPath $releaseManifestPath -Algorithm SHA256).Hash
                $publishedHash = (Get-FileHash -LiteralPath $publishedItems[0].FullName -Algorithm SHA256).Hash
                $identical = $expectedHash -ceq $publishedHash
            }
            if (-not $identical) {
                throw "Package '$($metadata.name)@$($metadata.version)' already exists with different or unexpected contents; refusing to treat it as a successful publish."
            }
            Write-Output "Package $($metadata.resourceType)@$($metadata.version) already exists with identical contents."
        }
        finally {
            Remove-Item -LiteralPath $existingPackagePath -Recurse -Force
        }
    }
    else {
        Write-Output "Published $($metadata.resourceType)@$($metadata.version) to feed '$Feed'."
    }
}
finally {
    Remove-Item -LiteralPath $stagedPackagePath -Recurse -Force
}