
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string] $TerraformRoot = 'terraform',

    [string] $RepositoryMapPath = (
        Join-Path (Join-Path $PSScriptRoot '..') 'repository-map.json'
    ),

    [string] $BuildYamlPath = 'azure-pipelines/build.yml',

    [string] $DeployYamlPath = 'azure-pipelines/deploy.yml',

    [switch] $Apply
)

$ErrorActionPreference = 'Stop'

# ============================================================
# 1. Resolve repository paths
# ============================================================

if (-not (Test-Path -LiteralPath $RepositoryMapPath -PathType Leaf)) {
    throw "Repository map not found: $RepositoryMapPath"
}

$RepositoryMapPath = (Resolve-Path -LiteralPath $RepositoryMapPath).Path
$RepositoryRoot = Split-Path -Parent $RepositoryMapPath

function Resolve-RepositoryPath {
    param([string] $Path)

    if ([IO.Path]::IsPathRooted($Path)) {
        return [IO.Path]::GetFullPath($Path)
    }

    return [IO.Path]::GetFullPath(
        (Join-Path $RepositoryRoot $Path)
    )
}

$TerraformRootPath = Resolve-RepositoryPath $TerraformRoot
$BuildYamlFullPath = Resolve-RepositoryPath $BuildYamlPath
$DeployYamlFullPath = Resolve-RepositoryPath $DeployYamlPath

foreach ($file in @($BuildYamlFullPath, $DeployYamlFullPath)) {
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
        throw "Pipeline YAML file not found: $file"
    }
}

if (-not (Test-Path -LiteralPath $TerraformRootPath -PathType Container)) {
    throw "Terraform directory not found: $TerraformRootPath"
}

# ============================================================
# 2. Load repository map
# ============================================================

try {
    $repositoryMap = Get-Content `
        -LiteralPath $RepositoryMapPath `
        -Raw |
        ConvertFrom-Json -ErrorAction Stop
}
catch {
    throw "Invalid repository-map.json: $($_.Exception.Message)"
}

if ($repositoryMap.schemaVersion -ne 1) {
    throw "Unsupported repository-map schema version."
}

if ($null -eq $repositoryMap.resources) {
    throw "repository-map.json must contain a resources array."
}

$existingResources = @($repositoryMap.resources)

$resourceMap = @{}

foreach ($resource in $existingResources) {

    $type = [string]$resource.resourceType

    if ($type -cnotmatch '^[a-z0-9][a-z0-9-]*$') {
        throw "Invalid resourceType in repository map: '$type'"
    }

    if ($resourceMap.ContainsKey($type)) {
        throw "Duplicate resource in repository map: '$type'"
    }

    $resourceMap[$type] = $resource
}

# ============================================================
# 3. Discover Terraform resources
# ============================================================

Write-Output "Scanning Terraform directory: $TerraformRootPath"

$resourceDirectories = @(
    Get-ChildItem -LiteralPath $TerraformRootPath -Directory |
        Where-Object {
            Test-Path -LiteralPath (
                Join-Path $_.FullName 'metadata.json'
            ) -PathType Leaf
        } |
        Sort-Object Name
)

if ($resourceDirectories.Count -eq 0) {
    throw "No Terraform resources containing metadata.json were found."
}

$discoveredResources = @{}

foreach ($directory in $resourceDirectories) {

    $resourceType = $directory.Name

    if ($resourceType -cnotmatch '^[a-z0-9][a-z0-9-]*$') {
        throw "Invalid Terraform resource directory: '$resourceType'"
    }

    $metadataPath = Join-Path $directory.FullName 'metadata.json'

    try {
        $metadata = Get-Content `
            -LiteralPath $metadataPath `
            -Raw |
            ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "Invalid metadata for '$resourceType': $($_.Exception.Message)"
    }

    if ([string]::IsNullOrWhiteSpace([string]$metadata.name)) {
        throw "Metadata name is missing for '$resourceType'."
    }

    if (-not [string]::IsNullOrWhiteSpace([string]$metadata.resourceType) -and
        [string]$metadata.resourceType -cne $resourceType) {
        throw "Metadata resourceType does not match directory '$resourceType'."
    }

    $terraformFiles = @(
        Get-ChildItem `
            -LiteralPath $directory.FullName `
            -Filter '*.tf' `
            -File
    )

    if ($terraformFiles.Count -eq 0) {
        throw "No Terraform configuration files found for '$resourceType'."
    }

    $dependencies = @(
        @($metadata.dependencies) |
            Where-Object {
                -not [string]::IsNullOrWhiteSpace([string]$_)
            } |
            ForEach-Object {
                ([string]$_).Trim()
            } |
            Sort-Object -Unique
    )

    foreach ($dependency in $dependencies) {

        if ($dependency -cnotmatch '^[a-z0-9][a-z0-9-]*$') {
            throw "Invalid dependency '$dependency' in '$resourceType'."
        }

        if ($dependency -ceq $resourceType) {
            throw "Resource '$resourceType' cannot depend on itself."
        }
    }

    $discoveredResources[$resourceType] = [PSCustomObject]@{
        ResourceType = $resourceType
        Name         = [string]$metadata.name
        Version      = [string]$metadata.version
        Description  = [string]$metadata.description
        Dependencies = $dependencies
        Directory    = $directory.FullName
    }
}

Write-Output "Discovered $($discoveredResources.Count) Terraform resources."

# ============================================================
# 4. Validate resource dependencies
# ============================================================

foreach ($resourceType in @($discoveredResources.Keys)) {

    foreach ($dependency in $discoveredResources[$resourceType].Dependencies) {

        if (-not $discoveredResources.ContainsKey($dependency) -and
            -not $resourceMap.ContainsKey($dependency)) {

            throw "Unknown dependency '$dependency' for '$resourceType'."
        }
    }
}

function Test-ResourceDependencyCycle {
    param(
        [string] $ResourceType,
        [hashtable] $Resources,
        [hashtable] $States
    )

    if ($States[$ResourceType] -eq 2) {
        return
    }

    if ($States[$ResourceType] -eq 1) {
        throw "Circular dependency detected at '$ResourceType'."
    }

    $States[$ResourceType] = 1

    foreach ($dependency in $Resources[$ResourceType].Dependencies) {

        if ($Resources.ContainsKey($dependency)) {
            Test-ResourceDependencyCycle `
                -ResourceType $dependency `
                -Resources $Resources `
                -States $States
        }
    }

    $States[$ResourceType] = 2
}

$dependencyStates = @{}

foreach ($resourceType in @($discoveredResources.Keys)) {

    Test-ResourceDependencyCycle `
        -ResourceType $resourceType `
        -Resources $discoveredResources `
        -States $dependencyStates
}

# ============================================================
# 5. Identify new resources for repository-map.json
# ============================================================

$newResources = [System.Collections.Generic.List[object]]::new()

foreach ($resourceType in @($discoveredResources.Keys | Sort-Object)) {

    if ($resourceMap.ContainsKey($resourceType)) {
        continue
    }

    $resource = $discoveredResources[$resourceType]

    $newEntry = [PSCustomObject][ordered]@{
        resourceType             = $resource.ResourceType
        sourcePath               = "terraform/$resourceType"
        githubRepository         = ""
        azureRepository          = ""
        existingGitHubRepositories = @()
        dependencies             = @($resource.Dependencies)
    }

    $newResources.Add($newEntry)

    Write-Output "[NEW RESOURCE] $resourceType"
}

# ============================================================
# 6. Update YAML resourceType values block
# ============================================================

function Update-YamlResourceList {

    param(
        [Parameter(Mandatory)]
        [string] $YamlPath,

        [Parameter(Mandatory)]
        [string[]] $ResourceTypes
    )

    $lines = [System.Collections.Generic.List[string]]::new()

    foreach ($line in [System.IO.File]::ReadAllLines($YamlPath)) {
        $lines.Add($line)
    }

    $parameterIndexes = @()

    for ($i = 0; $i -lt $lines.Count; $i++) {

        if ($lines[$i] -match '^(?<indent>\s*)-\s*name:\s*resourceType\s*$') {
            $parameterIndexes += $i
        }
    }

    if ($parameterIndexes.Count -ne 1) {
        throw "Expected exactly one resourceType parameter in '$YamlPath'. Found: $($parameterIndexes.Count)"
    }

    $parameterIndex = $parameterIndexes[0]

    $parameterIndent = (
        [regex]::Match(
            $lines[$parameterIndex],
            '^\s*'
        ).Value.Length
    )

    $blockEnd = $lines.Count

    for ($i = $parameterIndex + 1; $i -lt $lines.Count; $i++) {

        if ([string]::IsNullOrWhiteSpace($lines[$i])) {
            continue
        }

        $indent = [regex]::Match($lines[$i], '^\s*').Value.Length

        if ($indent -lt $parameterIndent) {
            $blockEnd = $i
            break
        }

        if ($indent -eq $parameterIndent -and
            $lines[$i] -match '^\s*-\s*name:') {

            $blockEnd = $i
            break
        }
    }

    # Find the values property.

    $valuesIndex = -1

    for ($i = $parameterIndex + 1; $i -lt $blockEnd; $i++) {

        if ($lines[$i] -match '^(?<indent>\s*)values:\s*(?:#.*)?$') {
            $valuesIndex = $i
            break
        }
    }

    if ($valuesIndex -lt 0) {
        throw "resourceType parameter has no values property in '$YamlPath'."
    }

    $valuesIndent = [regex]::Match(
        $lines[$valuesIndex],
        '^\s*'
    ).Value.Length

    $listIndent = $valuesIndent + 2
    $listStart = -1
    $listEnd = $valuesIndex

    for ($i = $valuesIndex + 1; $i -lt $blockEnd; $i++) {

        if ([string]::IsNullOrWhiteSpace($lines[$i])) {
            continue
        }

        $currentIndent = [regex]::Match(
            $lines[$i],
            '^\s*'
        ).Value.Length

        if ($currentIndent -le $valuesIndent) {
            $listEnd = $i
            break
        }

        if ($lines[$i] -match '^\s*-\s*(?<value>[a-z0-9][a-z0-9-]*)\s*(?:#.*)?$') {

            if ($listStart -eq -1) {
                $listStart = $i
                $listIndent = $currentIndent
            }
        }
        elseif ($lines[$i] -notmatch '^\s*#') {
            throw "Unexpected content inside resourceType values list in '$YamlPath': $($lines[$i])"
        }

        $listEnd = $i + 1
    }

    if ($listStart -eq -1) {
        $listStart = $valuesIndex + 1
        $listEnd = $valuesIndex + 1
    }

    # Read existing values.

    $existingValues = [System.Collections.Generic.List[string]]::new()

    for ($i = $valuesIndex + 1; $i -lt $listEnd; $i++) {

        if ($lines[$i] -match '^\s*-\s*(?<value>[a-z0-9][a-z0-9-]*)\s*(?:#.*)?$') {
            $existingValues.Add($Matches['value'])
        }
    }

    # Preserve existing values and append missing resources.

    $finalValues = [System.Collections.Generic.List[string]]::new()

    foreach ($value in $existingValues) {
        if (-not $finalValues.Contains($value)) {
            $finalValues.Add($value)
        }
    }

    foreach ($resourceType in @($ResourceTypes | Sort-Object -Unique)) {
        if (-not $finalValues.Contains($resourceType)) {
            $finalValues.Add($resourceType)
        }
    }

    # Generate replacement list.

    $replacement = [System.Collections.Generic.List[string]]::new()

    foreach ($value in $finalValues) {
        $replacement.Add(
            (' ' * $listIndent) + "- $value"
        )
    }

    $lines.RemoveRange(
        $listStart,
        $listEnd - $listStart
    )

    $lines.InsertRange(
        $listStart,
        [string[]]$replacement.ToArray()
    )

    return [PSCustomObject]@{
        Path    = $YamlPath
        Content = ($lines -join "`n") + "`n"
        Added   = @(
            $finalValues |
                Where-Object { -not $existingValues.Contains($_) }
        )
    }
}

$allResourceTypes = @($discoveredResources.Keys)

$buildUpdate = Update-YamlResourceList `
    -YamlPath $BuildYamlFullPath `
    -ResourceTypes $allResourceTypes

$deployUpdate = Update-YamlResourceList `
    -YamlPath $DeployYamlFullPath `
    -ResourceTypes $allResourceTypes

# ============================================================
# 7. Prepare repository map update
# ============================================================

if ($newResources.Count -gt 0) {

    $repositoryMap.resources = @(
        $existingResources
        $newResources.ToArray()
    )
}

$updatedRepositoryJson = $repositoryMap |
    ConvertTo-Json -Depth 100

# Validate generated JSON before applying.

$null = $updatedRepositoryJson |
    ConvertFrom-Json -ErrorAction Stop

# ============================================================
# 8. Preview synchronization
# ============================================================

Write-Output ''
Write-Output '========== RESOURCE SYNCHRONIZATION PLAN =========='

Write-Output "Terraform resources: $($discoveredResources.Count)"
Write-Output "New repository map entries: $($newResources.Count)"

Write-Output "Build YAML: $($buildUpdate.Path)"
Write-Output "New build values: $(@($buildUpdate.Added).Count)"

Write-Output "Deploy YAML: $($deployUpdate.Path)"
Write-Output "New deploy values: $(@($deployUpdate.Added).Count)"

Write-Output "Repository map: $RepositoryMapPath"

foreach ($resource in $newResources) {
    Write-Output "[MAP ADD] $($resource.resourceType)"
}

Write-Output '===================================================='

if (-not $Apply) {
    Write-Output 'DRY RUN: No files were modified.'
    Write-Output 'Use -Apply to synchronize the files.'
    return
}

# ============================================================
# 9. Apply synchronization
# ============================================================

$updates = @(
    [PSCustomObject]@{
        Path    = $buildUpdate.Path
        Content = $buildUpdate.Content
    },
    [PSCustomObject]@{
        Path    = $deployUpdate.Path
        Content = $deployUpdate.Content
    },
    [PSCustomObject]@{
        Path    = $RepositoryMapPath
        Content = $updatedRepositoryJson + "`n"
    }
)

$preparedFiles = [System.Collections.Generic.List[object]]::new()

try {

    # Prepare all temporary files before replacing originals.

    foreach ($update in $updates) {

        if (-not $PSCmdlet.ShouldProcess(
            $update.Path,
            'Update Terraform resource configuration'
        )) {
            continue
        }

        $tempPath = Join-Path `
            (Split-Path -Parent $update.Path) `
            ('.resource-sync-' + [guid]::NewGuid().ToString('N') + '.tmp')

        [System.IO.File]::WriteAllText(
            $tempPath,
            $update.Content,
            [System.Text.UTF8Encoding]::new($false)
        )

        $preparedFiles.Add(
            [PSCustomObject]@{
                OriginalPath = $update.Path
                TempPath     = $tempPath
            }
        )
    }

    if ($preparedFiles.Count -ne 3) {
        throw "Synchronization was cancelled or incomplete. No files were replaced."
    }

    # Replace each original file.

    foreach ($file in $preparedFiles) {

        Move-Item `
            -LiteralPath $file.TempPath `
            -Destination $file.OriginalPath `
            -Force

        Write-Output "[UPDATED] $($file.OriginalPath)"
    }
}
catch {

    foreach ($file in $preparedFiles) {
        if (Test-Path -LiteralPath $file.TempPath) {
            Remove-Item -LiteralPath $file.TempPath -Force
        }
    }

    throw "Resource synchronization failed: $($_.Exception.Message)"
}

# ============================================================
# 10. Completion
# ============================================================

Write-Output ''
Write-Output '========== SYNCHRONIZATION COMPLETED =========='

Write-Output "Discovered resources: $($discoveredResources.Count)"
Write-Output "New repository entries: $($newResources.Count)"
Write-Output "Build YAML: updated"
Write-Output "Deploy YAML: updated"
Write-Output "Repository map: updated"

Write-Output '==============================================='
