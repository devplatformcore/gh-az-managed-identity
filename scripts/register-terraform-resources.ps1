[CmdletBinding()]
param(
    [string] $ResourceRoot = (Join-Path (Join-Path $PSScriptRoot '..') 'terraform'),

    [string] $RepositoryMapPath = (Join-Path (Join-Path $PSScriptRoot '..') 'repository-map.json')
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $RepositoryMapPath -PathType Leaf)) {
    throw "Repository map '$RepositoryMapPath' does not exist."
}
$RepositoryMapPath = (Resolve-Path -LiteralPath $RepositoryMapPath).Path
try {
    $repositoryMap = Get-Content -LiteralPath $RepositoryMapPath -Raw | ConvertFrom-Json -ErrorAction Stop
}
catch {
    throw "Unable to read repository map '$RepositoryMapPath': $($_.Exception.Message)"
}
if (-not $repositoryMap.centralRepository -or -not $repositoryMap.resources) {
    throw "Repository map '$RepositoryMapPath' must define centralRepository and resources."
}

$repositoryRoot = (Resolve-Path -LiteralPath (Split-Path -Parent $RepositoryMapPath)).Path
if ([IO.Path]::IsPathRooted($ResourceRoot)) {
    $resourceRootPath = (Resolve-Path -LiteralPath $ResourceRoot).Path
}
else {
    $resourceRootPath = (Resolve-Path -LiteralPath (Join-Path $repositoryRoot $ResourceRoot)).Path
}
$relativeResourceRoot = [IO.Path]::GetRelativePath($repositoryRoot, $resourceRootPath)
if ($relativeResourceRoot -eq '..' -or
    $relativeResourceRoot.StartsWith("..$([IO.Path]::DirectorySeparatorChar)") -or
    [IO.Path]::IsPathRooted($relativeResourceRoot)) {
    throw "Resource root '$resourceRootPath' must be inside repository root '$repositoryRoot'."
}

$resourceEntries = [System.Collections.Generic.List[object]]::new()
$knownTypes = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($resource in @($repositoryMap.resources)) {
    $resourceType = [string]$resource.resourceType
    if ([string]::IsNullOrWhiteSpace($resourceType) -or -not $knownTypes.Add($resourceType)) {
        throw "Repository map '$RepositoryMapPath' contains a missing or duplicate resourceType '$resourceType'."
    }
    $resourceEntries.Add($resource)
}

$discoveredTypes = [System.Collections.Generic.List[string]]::new()
$addedTypes = [System.Collections.Generic.List[string]]::new()
$changedPaths = [System.Collections.Generic.List[string]]::new()

function Ensure-EnvironmentVariableFiles {
    param(
        [Parameter(Mandatory)]
        [string] $Directory,

        [Parameter(Mandatory)]
        [string] $Template,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[string]] $ChangedPaths
    )

    $variableDirectory = Join-Path $Directory 'tfvars'
    New-Item -ItemType Directory -Path $variableDirectory -Force | Out-Null
    foreach ($environment in @('dev', 'stag', 'prod')) {
        $legacyPath = Join-Path $Directory "$environment.tfvars"
        $variableFilePath = Join-Path $variableDirectory "$environment.tfvars"
        $hasLegacyFile = Test-Path -LiteralPath $legacyPath -PathType Leaf
        $hasVariableFile = Test-Path -LiteralPath $variableFilePath -PathType Leaf

        if ($hasLegacyFile -and $hasVariableFile) {
            $legacyContent = Get-Content -LiteralPath $legacyPath -Raw
            $currentContent = Get-Content -LiteralPath $variableFilePath -Raw
            if ($legacyContent -cne $currentContent) {
                throw "Both legacy '$legacyPath' and '$variableFilePath' exist with different contents; reconcile them before registration."
            }
            Remove-Item -LiteralPath $legacyPath -Force
            $ChangedPaths.Add([IO.Path]::GetRelativePath($repositoryRoot, $legacyPath).Replace('\', '/'))
        }
        elseif ($hasLegacyFile) {
            Move-Item -LiteralPath $legacyPath -Destination $variableFilePath
            $ChangedPaths.Add([IO.Path]::GetRelativePath($repositoryRoot, $legacyPath).Replace('\', '/'))
            $ChangedPaths.Add([IO.Path]::GetRelativePath($repositoryRoot, $variableFilePath).Replace('\', '/'))
        }
        elseif (-not $hasVariableFile) {
            $content = $Template.Replace('__ENVIRONMENT__', $environment)
            Set-Content -LiteralPath $variableFilePath -Value $content -Encoding utf8
            $ChangedPaths.Add([IO.Path]::GetRelativePath($repositoryRoot, $variableFilePath).Replace('\', '/'))
        }
    }
}

function Update-ResourceTypePipelineChoices {
    param(
        [Parameter(Mandatory)]
        [string[]] $ResourceTypes,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[string]] $ChangedPaths
    )

    $resourceTypes = @($ResourceTypes | Sort-Object -Unique)
    foreach ($pipelineName in @('build.yml', 'deploy.yml')) {
        $pipelinePath = Join-Path (Join-Path $repositoryRoot 'azure-pipelines') $pipelineName
        if (-not (Test-Path -LiteralPath $pipelinePath -PathType Leaf)) {
            continue
        }

        $content = Get-Content -LiteralPath $pipelinePath -Raw
        $pattern = '(?ms)^(?<prefix>  - name: resourceType\r?\n(?:(?!^  - name:).)*?^    default: [^\r\n]*\r?\n)(?:^    values:\r?\n(?:^      - [^\r\n]*\r?\n)*)?'
        $match = [regex]::Match($content, $pattern)
        if (-not $match.Success) {
            throw "Pipeline '$pipelinePath' must define a resourceType string parameter with a default."
        }

        $newline = if ($content.Contains("`r`n")) { "`r`n" } else { "`n" }
        $prefix = $match.Groups['prefix'].Value
        $defaultMatch = [regex]::Match($prefix, '(?m)^    default:\s*(?<value>[^\r\n]+)')
        if (-not $defaultMatch.Success) {
            throw "Pipeline '$pipelinePath' must define a resourceType default."
        }
        if ($defaultMatch.Groups['value'].Value -notin $resourceTypes) {
            $prefix = [regex]::Replace(
                $prefix,
                '(?m)^    default:[^\r\n]*',
                "    default: $($resourceTypes[0])",
                1
            )
        }

        $valuesBlock = "    values:$newline" +
            (($resourceTypes | ForEach-Object { "      - $_" }) -join $newline) +
            $newline
        $replacement = $prefix + $valuesBlock
        $updatedContent = $content.Substring(0, $match.Index) +
            $replacement +
            $content.Substring($match.Index + $match.Length)
        if ($updatedContent -cne $content) {
            Set-Content -LiteralPath $pipelinePath -Value $updatedContent -Encoding utf8 -NoNewline
            $ChangedPaths.Add([IO.Path]::GetRelativePath($repositoryRoot, $pipelinePath).Replace('\', '/'))
        }
    }
}

$resourceDirectories = @(
    Get-ChildItem -LiteralPath $resourceRootPath -Directory |
        Where-Object { $_.Name -cne 'modules' } |
        Sort-Object Name
)
foreach ($directory in $resourceDirectories) {
    $resourceType = $directory.Name
    $metadataPath = Join-Path $directory.FullName 'metadata.json'
    if (Test-Path -LiteralPath (Join-Path $directory.FullName 'modules') -PathType Container) {
        throw "Independent resource '$resourceType' must not contain a modules folder; use 'terraform/modules/$resourceType' for common deployment."
    }
    $terraformFiles = @(
        Get-ChildItem -LiteralPath $directory.FullName -Filter '*.tf' -File -Recurse -Force |
            Where-Object { $_.FullName -notmatch '[\\/]\.(git|terraform)[\\/]' } |
            Select-Object -First 1
    )
    $rootTerraformFiles = @(Get-ChildItem -LiteralPath $directory.FullName -Filter '*.tf' -File -Force)
    $hasMetadata = Test-Path -LiteralPath $metadataPath -PathType Leaf
    if (-not $hasMetadata -and $terraformFiles.Count -eq 0) {
        continue
    }
    if ($terraformFiles.Count -gt 0 -and $rootTerraformFiles.Count -eq 0) {
        throw "Terraform files for '$resourceType' must include root-level .tf files because deployment runs Terraform from 'terraform/$resourceType'."
    }
    if ($resourceType -cnotmatch '^[a-z0-9][a-z0-9-]*$') {
        throw "Terraform resource folder '$resourceType' must use lowercase letters, digits, and hyphens."
    }

    if (-not $hasMetadata) {
        [ordered]@{
            name          = $resourceType
            resourceType  = $resourceType
            version       = '0.0.0'
            environment   = 'dev'
            description   = "$resourceType Terraform configuration."
        } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $metadataPath -Encoding utf8
        $relativeMetadataPath = [IO.Path]::GetRelativePath($repositoryRoot, $metadataPath).Replace('\', '/')
        $changedPaths.Add($relativeMetadataPath)
        $hasMetadata = $true
    }

    try {
        $metadata = Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "Unable to read resource metadata '$metadataPath': $($_.Exception.Message)"
    }
    $metadataChanged = $false
    if ([string]::IsNullOrWhiteSpace([string]$metadata.version)) {
        $metadata | Add-Member -NotePropertyName version -NotePropertyValue '0.0.0' -Force
        $metadataChanged = $true
    }
    if ($metadata.PSObject.Properties['schemaVersion']) {
        $metadata.PSObject.Properties.Remove('schemaVersion')
        $metadataChanged = $true
    }
    if ($metadata.PSObject.Properties['environment']) {
        $metadata.PSObject.Properties.Remove('environment')
        $metadataChanged = $true
    }
    if ($metadataChanged) {
        $metadata | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $metadataPath -Encoding utf8
        $changedPaths.Add([IO.Path]::GetRelativePath($repositoryRoot, $metadataPath).Replace('\', '/'))
    }
    if ([string]$metadata.name -cne $resourceType -or
        [string]$metadata.resourceType -cne $resourceType -or
        [string]::IsNullOrWhiteSpace([string]$metadata.description) -or
        [string]$metadata.version -notmatch '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$') {
        throw "Metadata '$metadataPath' must match folder '$resourceType' for name and resourceType, define a description, and use a stable SemVer version."
    }

    Ensure-EnvironmentVariableFiles `
        -Directory $directory.FullName `
        -Template "# Set environment-specific values for $resourceType in the __ENVIRONMENT__ environment." `
        -ChangedPaths $changedPaths

    $discoveredTypes.Add($resourceType)
    if (-not $knownTypes.Contains($resourceType)) {
        $relativeSourcePath = [IO.Path]::GetRelativePath($repositoryRoot, $directory.FullName).Replace('\', '/')
        $resourceEntries.Add([pscustomobject][ordered]@{
            resourceType             = $resourceType
            sourcePath               = $relativeSourcePath
            githubRepository         = "gh-$resourceType"
            azureRepository          = "ado-$resourceType"
            existingGitHubRepositories = @()
        })
        $null = $knownTypes.Add($resourceType)
        $addedTypes.Add($resourceType)
    }
}

if ($discoveredTypes.Count -eq 0) {
    throw "No Terraform resource folders with metadata.json or .tf files were found under '$resourceRootPath'."
}

if ($addedTypes.Count -gt 0) {
    $repositoryMap.resources = @($resourceEntries.ToArray())
    $repositoryMap | ConvertTo-Json -Depth 100 |
        Set-Content -LiteralPath $RepositoryMapPath -Encoding utf8
    $changedPaths.Add([IO.Path]::GetRelativePath($repositoryRoot, $RepositoryMapPath).Replace('\', '/'))
}

Update-ResourceTypePipelineChoices `
    -ResourceTypes $discoveredTypes.ToArray() `
    -ChangedPaths $changedPaths

[pscustomobject]@{
    resourceTypes        = @($discoveredTypes.ToArray())
    addedTypes           = @($addedTypes.ToArray())
    changedPaths         = @($changedPaths.ToArray())
} | ConvertTo-Json -Depth 10 -Compress
