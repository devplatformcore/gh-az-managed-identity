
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

Set-StrictMode -Version Latest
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
    param([Parameter(Mandatory)][string] $Path)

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
# 2. Helper functions
# ============================================================

function Get-OptionalString {
    param(
        [object] $Object,
        [string] $PropertyName
    )

    if ($null -eq $Object) {
        return ''
    }

    $property = $Object.PSObject.Properties[$PropertyName]

    if ($null -eq $property -or $null -eq $property.Value) {
        return ''
    }

    return ([string]$property.Value).Trim()
}

function Get-OptionalStringArray {
    param(
        [object] $Object,
        [string] $PropertyName
    )

    if ($null -eq $Object) {
        return @()
    }

    $property = $Object.PSObject.Properties[$PropertyName]

    if ($null -eq $property -or $null -eq $property.Value) {
        return @()
    }

    return @(
        $property.Value |
            Where-Object {
                -not [string]::IsNullOrWhiteSpace([string]$_)
            } |
            ForEach-Object {
                ([string]$_).Trim()
            } |
            Select-Object -Unique
    )
}

function Set-ObjectProperty {
    param(
        [Parameter(Mandatory)][object] $Object,
        [Parameter(Mandatory)][string] $Name,
        [AllowNull()][object] $Value
    )

    $property = $Object.PSObject.Properties[$Name]

    if ($null -ne $property) {
        $Object.$Name = $Value
    }
    else {
        $Object | Add-Member -MemberType NoteProperty -Name $Name -Value $Value
    }
}

function Get-RepositoryName {
    param(
        [string] $ExistingValue,
        [string] $MetadataValue,
        [string] $DefaultValue,
        [string] $FieldDescription
    )

    if (-not [string]::IsNullOrWhiteSpace($ExistingValue)) {
        return $ExistingValue.Trim()
    }

    if (-not [string]::IsNullOrWhiteSpace($MetadataValue)) {
        return $MetadataValue.Trim()
    }

    if ([string]::IsNullOrWhiteSpace($DefaultValue)) {
        throw "Unable to generate a repository name for $FieldDescription."
    }

    return $DefaultValue
}

function Get-SourceRelativePath {
    param(
        [string] $Root,
        [string] $Directory
    )

    $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd(
        [IO.Path]::DirectorySeparatorChar,
        [IO.Path]::AltDirectorySeparatorChar
    )

    $directoryFull = [IO.Path]::GetFullPath($Directory)

    $relative = $directoryFull.Substring($rootFull.Length).TrimStart(
        [IO.Path]::DirectorySeparatorChar,
        [IO.Path]::AltDirectorySeparatorChar
    )

    $rootName = Split-Path -Leaf $rootFull

    if ([string]::IsNullOrWhiteSpace($relative)) {
        throw "Unable to determine relative resource path for '$Directory'."
    }

    return (($rootName + '/' + $relative) -replace '\\', '/')
}

# ============================================================
# 3. Load repository map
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

if ($null -eq $repositoryMap.centralRepository) {
    throw "repository-map.json must contain centralRepository."
}

if ($null -eq $repositoryMap.centralRepository.github) {
    throw "repository-map.json must contain centralRepository.github."
}

if ([string]::IsNullOrWhiteSpace(
    [string]$repositoryMap.centralRepository.github.owner
)) {
    throw "centralRepository.github.owner is missing."
}

if ([string]::IsNullOrWhiteSpace(
    [string]$repositoryMap.centralRepository.github.name
)) {
    throw "centralRepository.github.name is missing."
}

if ($null -eq $repositoryMap.resources) {
    $repositoryMap.resources = @()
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
# 4. Discover Terraform resources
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

    if (
        -not [string]::IsNullOrWhiteSpace([string]$metadata.resourceType) -and
        [string]$metadata.resourceType -cne $resourceType
    ) {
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
        Get-OptionalStringArray `
            -Object $metadata `
            -PropertyName 'dependencies' |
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
        Name = [string]$metadata.name
        Version = [string]$metadata.version
        Description = [string]$metadata.description
        Dependencies = $dependencies
        Directory = $directory.FullName
        SourcePath = Get-SourceRelativePath `
            -Root $TerraformRootPath `
            -Directory $directory.FullName
        Metadata = $metadata
    }
}

Write-Output "Discovered $($discoveredResources.Count) Terraform resources."

# ============================================================
# 5. Validate dependencies
# ============================================================

foreach ($resourceType in @($discoveredResources.Keys)) {

    foreach ($dependency in $discoveredResources[$resourceType].Dependencies) {

        if (
            -not $discoveredResources.ContainsKey($dependency) -and
            -not $resourceMap.ContainsKey($dependency)
        ) {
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

    if ($States.ContainsKey($ResourceType) -and $States[$ResourceType] -eq 2) {
        return
    }

    if ($States.ContainsKey($ResourceType) -and $States[$ResourceType] -eq 1) {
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
# 6. Synchronize ALL repository-map resource entries
# ============================================================

$updatedResources = [System.Collections.Generic.List[object]]::new()

$mapAdded = 0
$mapUpdated = 0

foreach ($resourceType in @($discoveredResources.Keys | Sort-Object)) {

    $resource = $discoveredResources[$resourceType]
    $metadata = $resource.Metadata

    $isNew = -not $resourceMap.ContainsKey($resourceType)

    if ($isNew) {
        $entry = [PSCustomObject][ordered]@{
            resourceType = $resourceType
            sourcePath = $resource.SourcePath
            githubRepository = ''
            azureRepository = ''
            dependencies = @()
            existingGitHubRepositories = @()
        }

        Write-Output "[NEW RESOURCE] $resourceType"
        $mapAdded++
    }
    else {
        $entry = $resourceMap[$resourceType]
    }

    # Preserve existing values first.
    # If missing, use metadata.json.
    # If still missing, apply the default naming convention.

    $githubRepository = Get-RepositoryName `
        -ExistingValue (Get-OptionalString $entry 'githubRepository') `
        -MetadataValue (Get-OptionalString $metadata 'githubRepository') `
        -DefaultValue "$resourceType-iac" `
        -FieldDescription "$resourceType.githubRepository"

    $azureRepository = Get-RepositoryName `
        -ExistingValue (Get-OptionalString $entry 'azureRepository') `
        -MetadataValue (Get-OptionalString $metadata 'azureRepository') `
        -DefaultValue "ado-$resourceType" `
        -FieldDescription "$resourceType.azureRepository"

    # Preserve existingGitHubRepositories, including an intentionally
    # empty array. Only use metadata when the property is absent.

    $existingGitHubProperty = $entry.PSObject.Properties['existingGitHubRepositories']

    if ($null -ne $existingGitHubProperty -and $null -ne $existingGitHubProperty.Value) {
        $existingGitHubRepositories = @(
            Get-OptionalStringArray `
                -Object $entry `
                -PropertyName 'existingGitHubRepositories'
        )
    }
    else {
        $existingGitHubRepositories = @(
            Get-OptionalStringArray `
                -Object $metadata `
                -PropertyName 'existingGitHubRepositories'
        )
    }

    # Update required fields for both existing and new resources.

    Set-ObjectProperty -Object $entry -Name 'resourceType' -Value $resourceType
    Set-ObjectProperty -Object $entry -Name 'sourcePath' -Value $resource.SourcePath
    Set-ObjectProperty -Object $entry -Name 'githubRepository' -Value $githubRepository
    Set-ObjectProperty -Object $entry -Name 'azureRepository' -Value $azureRepository
    Set-ObjectProperty -Object $entry -Name 'dependencies' -Value @($resource.Dependencies)
    Set-ObjectProperty -Object $entry -Name 'existingGitHubRepositories' -Value @($existingGitHubRepositories)

    if (-not $isNew) {
        $mapUpdated++
    }

    $updatedResources.Add($entry)

    Write-Output "[MAP SYNC] $resourceType"
}

# Keep resources that are already in the map but are not currently
# discovered under Terraform. They are not deleted automatically.

$staleResources = @(
    $existingResources |
        Where-Object {
            -not $discoveredResources.ContainsKey([string]$_.resourceType)
        }
)

foreach ($staleResource in $staleResources) {
    $updatedResources.Add($staleResource)
    Write-Output "[PRESERVED - NOT DISCOVERED] $($staleResource.resourceType)"
}

$repositoryMap.resources = @($updatedResources.ToArray())

# ============================================================
# 7. Update YAML resourceType values block
# ============================================================

function Update-YamlResourceList {
    param(
        [Parameter(Mandatory)][string] $YamlPath,
        [Parameter(Mandatory)][string[]] $ResourceTypes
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
    $parameterIndent = [regex]::Match(
        $lines[$parameterIndex],
        '^\s*'
    ).Value.Length

    $blockEnd = $lines.Count

    for ($i = $parameterIndex + 1; $i -lt $lines.Count; $i++) {

        if ([string]::IsNullOrWhiteSpace($lines[$i])) {
            continue
        }

        $indent = [regex]::Match($lines[$i], '^\s*').Value.Length

        if (
            $indent -lt $parameterIndent -or
            (
                $indent -eq $parameterIndent -and
                $lines[$i] -match '^\s*-\s*name:'
            )
        ) {
            $blockEnd = $i
            break
        }
    }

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

    $listStart = $valuesIndex + 1
    $listEnd = $blockEnd
    $listIndent = $valuesIndent + 2
    $existingValues = [System.Collections.Generic.List[string]]::new()

    for ($i = $valuesIndex + 1; $i -lt $blockEnd; $i++) {

        if ([string]::IsNullOrWhiteSpace($lines[$i])) {
            continue
        }

        $indent = [regex]::Match($lines[$i], '^\s*').Value.Length

        if ($indent -le $valuesIndent) {
            $listEnd = $i
            break
        }

        if ($lines[$i] -match '^\s*-\s*(?<value>[a-z0-9][a-z0-9-]*)\s*(?:#.*)?$') {

            if ($existingValues.Count -eq 0) {
                $listIndent = $indent
            }

            $existingValues.Add($Matches['value'])
        }
        elseif ($lines[$i] -notmatch '^\s*#') {
            throw "Unexpected content inside resourceType values list in '$YamlPath': $($lines[$i])"
        }
    }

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

    $replacement = [System.Collections.Generic.List[string]]::new()

    foreach ($value in $finalValues) {
        $replacement.Add((' ' * $listIndent) + "- $value")
    }

    $lines.RemoveRange(
        $listStart,
        $listEnd - $listStart
    )

    $lines.InsertRange(
        $listStart,
        [string[]]$replacement.ToArray()
    )

    $addedValues = @(
        $finalValues |
            Where-Object {
                -not $existingValues.Contains($_)
            }
    )

    return [PSCustomObject]@{
        Path = $YamlPath
        Content = ($lines -join "`n") + "`n"
        Added = $addedValues
    }
}

$allResourceTypes = @($discoveredResources.Keys | Sort-Object)

$buildUpdate = Update-YamlResourceList `
    -YamlPath $BuildYamlFullPath `
    -ResourceTypes $allResourceTypes

$deployUpdate = Update-YamlResourceList `
    -YamlPath $DeployYamlFullPath `
    -ResourceTypes $allResourceTypes

# ============================================================
# 8. Generate and validate repository-map.json
# ============================================================

$updatedRepositoryJson = $repositoryMap |
    ConvertTo-Json -Depth 100

try {
    $null = $updatedRepositoryJson |
        ConvertFrom-Json -ErrorAction Stop
}
catch {
    throw "Generated repository-map.json is invalid: $($_.Exception.Message)"
}

# Validate all discovered resources have the required fields.

foreach ($resource in $repositoryMap.resources) {

    if ([string]::IsNullOrWhiteSpace([string]$resource.resourceType)) {
        throw "A repository-map resource is missing resourceType."
    }

    if ([string]::IsNullOrWhiteSpace([string]$resource.sourcePath)) {
        throw "Resource '$($resource.resourceType)' is missing sourcePath."
    }

    if ([string]::IsNullOrWhiteSpace([string]$resource.githubRepository)) {
        throw "Resource '$($resource.resourceType)' is missing githubRepository."
    }

    if ([string]::IsNullOrWhiteSpace([string]$resource.azureRepository)) {
        throw "Resource '$($resource.resourceType)' is missing azureRepository."
    }

    if ($null -eq $resource.dependencies) {
        throw "Resource '$($resource.resourceType)' is missing dependencies."
    }

    if ($null -eq $resource.existingGitHubRepositories) {
        throw "Resource '$($resource.resourceType)' is missing existingGitHubRepositories."
    }
}

# ============================================================
# 9. Preview synchronization
# ============================================================

Write-Output ''
Write-Output '========== RESOURCE SYNCHRONIZATION PLAN =========='

Write-Output "Terraform resources discovered : $($discoveredResources.Count)"
Write-Output "New repository map entries     : $mapAdded"
Write-Output "Existing map entries refreshed : $mapUpdated"
Write-Output "Preserved undiscovered entries : $($staleResources.Count)"

Write-Output "Build YAML                     : $BuildYamlFullPath"
Write-Output "New build values               : $(@($buildUpdate.Added).Count)"

Write-Output "Deploy YAML                    : $DeployYamlFullPath"
Write-Output "New deploy values              : $(@($deployUpdate.Added).Count)"

Write-Output "Repository map                 : $RepositoryMapPath"

foreach ($resourceType in $allResourceTypes) {
    $entry = $resourceMap[$resourceType]

    if ($null -eq $entry) {
        $entry = $repositoryMap.resources |
            Where-Object { $_.resourceType -ceq $resourceType } |
            Select-Object -First 1
    }

    $updatedEntry = $repositoryMap.resources |
        Where-Object { $_.resourceType -ceq $resourceType } |
        Select-Object -First 1

    Write-Output (
        "[RESOURCE] {0} | GitHub: {1} | Azure: {2}" -f
        $resourceType,
        $updatedEntry.githubRepository,
        $updatedEntry.azureRepository
    )
}

Write-Output '===================================================='

if (-not $Apply) {
    Write-Output 'DRY RUN: No files were modified.'
    Write-Output 'Use -Apply to synchronize the files.'
    return
}

# ============================================================
# 10. Apply synchronization
# ============================================================

$updates = @(
    [PSCustomObject]@{
        Path = $buildUpdate.Path
        Content = $buildUpdate.Content
    },
    [PSCustomObject]@{
        Path = $deployUpdate.Path
        Content = $deployUpdate.Content
    },
    [PSCustomObject]@{
        Path = $RepositoryMapPath
        Content = $updatedRepositoryJson + "`n"
    }
)

# Ask for approval before modifying any files.

foreach ($update in $updates) {
    if (-not $PSCmdlet.ShouldProcess(
        $update.Path,
        'Update Terraform resource configuration'
    )) {
        Write-Output 'Synchronization was not applied.'
        return
    }
}

$preparedFiles = [System.Collections.Generic.List[object]]::new()
$replacedFiles = [System.Collections.Generic.List[object]]::new()

try {

    # Prepare temporary files first.

    foreach ($update in $updates) {

        $directory = Split-Path -Parent $update.Path

        $tempPath = Join-Path `
            $directory `
            ('.resource-sync-' + [guid]::NewGuid().ToString('N') + '.tmp')

        [System.IO.File]::WriteAllText(
            $tempPath,
            $update.Content,
            [System.Text.UTF8Encoding]::new($false)
        )

        $preparedFiles.Add(
            [PSCustomObject]@{
                OriginalPath = $update.Path
                TempPath = $tempPath
            }
        )
    }

    # Replace original files after all temporary files are ready.

    foreach ($file in $preparedFiles) {

        Move-Item `
            -LiteralPath $file.TempPath `
            -Destination $file.OriginalPath `
            -Force

        $replacedFiles.Add($file.OriginalPath)

        Write-Output "[UPDATED] $($file.OriginalPath)"
    }
}
catch {

    foreach ($file in $preparedFiles) {
        if (Test-Path -LiteralPath $file.TempPath) {
            Remove-Item -LiteralPath $file.TempPath -Force
        }
    }

    throw "Resource synchronization failed. Files replaced before the failure: $($replacedFiles -join ', '). Error: $($_.Exception.Message)"
}

# ============================================================
# 11. Completion
# ============================================================

Write-Output ''
Write-Output '========== SYNCHRONIZATION COMPLETED =========='

Write-Output "Discovered resources          : $($discoveredResources.Count)"
Write-Output "New repository entries        : $mapAdded"
Write-Output "Existing entries refreshed    : $mapUpdated"
Write-Output "Build YAML                    : updated"
Write-Output "Deploy YAML                   : updated"
Write-Output "Repository map                : updated"

Write-Output '==============================================='
