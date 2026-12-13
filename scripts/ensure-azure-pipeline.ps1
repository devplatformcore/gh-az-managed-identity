
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string] $Organization,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string] $Project,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string] $PipelineName,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string] $GitHubRepository,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string] $Branch,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string] $YamlPath,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string] $GitHubServiceConnection
)

$ErrorActionPreference = 'Stop'

# ------------------------------------------------------------
# 1. Validate prerequisites
# ------------------------------------------------------------

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw 'Azure CLI is not installed or is not available in PATH.'
}

if ([string]::IsNullOrWhiteSpace($env:AZURE_DEVOPS_EXT_PAT)) {
    throw 'AZURE_DEVOPS_EXT_PAT must contain a valid Azure DevOps access token.'
}

$extensionOutput = @(
    & az extension show --name azure-devops --output json --only-show-errors 2>&1
)

if ($LASTEXITCODE -ne 0) {

    Write-Host 'Installing Azure DevOps CLI extension...' -ForegroundColor Yellow

    & az extension add --name azure-devops --only-show-errors

    if ($LASTEXITCODE -ne 0) {
        throw 'Unable to install the Azure DevOps CLI extension.'
    }
}

# Configure Azure DevOps CLI context.
& az devops configure `
    --defaults `
    organization=$Organization `
    project=$Project `
    --only-show-errors

if ($LASTEXITCODE -ne 0) {
    throw 'Unable to configure Azure DevOps CLI defaults.'
}

# ------------------------------------------------------------
# 2. Normalize input
# ------------------------------------------------------------

$Organization = $Organization.Trim().TrimEnd('/')
$Project = $Project.Trim()
$PipelineName = $PipelineName.Trim()
$Branch = $Branch.Trim()
$YamlPath = $YamlPath.Trim().Replace('\', '/')
$GitHubServiceConnection = $GitHubServiceConnection.Trim()

$GitHubRepository = $GitHubRepository.Trim().TrimEnd('/')

if ($GitHubRepository -match '^https://github\.com/') {
    $GitHubRepository = $GitHubRepository -replace '^https://github\.com/', ''
}

if ($GitHubRepository.EndsWith('.git', [StringComparison]::OrdinalIgnoreCase)) {
    $GitHubRepository = $GitHubRepository.Substring(
        0,
        $GitHubRepository.Length - 4
    )
}

if ($GitHubRepository -notmatch '^[^/]+/[^/]+$') {
    throw "Invalid GitHub repository '$GitHubRepository'. Expected OWNER/REPOSITORY."
}

if ($YamlPath.StartsWith('/')) {
    throw "YAML path must be relative to the repository root: '$YamlPath'."
}

Write-Host ''
Write-Host '============================================================' -ForegroundColor Cyan
Write-Host ' AZURE DEVOPS PIPELINE REGISTRATION' -ForegroundColor Cyan
Write-Host '============================================================' -ForegroundColor Cyan
Write-Host "Organization           : $Organization"
Write-Host "Project                : $Project"
Write-Host "Pipeline               : $PipelineName"
Write-Host "GitHub repository      : $GitHubRepository"
Write-Host "Branch                 : $Branch"
Write-Host "YAML                   : $YamlPath"
Write-Host "GitHub service connect.: $GitHubServiceConnection"
Write-Host '============================================================' -ForegroundColor Cyan

# ------------------------------------------------------------
# 3. Azure CLI execution helper
# ------------------------------------------------------------

function Invoke-AzDevOps {

    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]] $Arguments,

        [Parameter(Mandatory)]
        [string] $ErrorMessage
    )

    $output = @(
        & az @Arguments 2>&1
    )

    $exitCode = $LASTEXITCODE

    $outputText = (
        $output | ForEach-Object {
            $_.ToString()
        }
    ) -join [Environment]::NewLine

    if ($exitCode -ne 0) {

        throw @"
$ErrorMessage

Azure CLI exit code: $exitCode

$outputText
"@
    }

    return $outputText
}

# ------------------------------------------------------------
# 4. JSON conversion helper
# ------------------------------------------------------------

function ConvertFrom-AzJson {

    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Json,

        [Parameter(Mandatory)]
        [string] $Description
    )

    if ([string]::IsNullOrWhiteSpace($Json)) {
        throw "Azure CLI returned empty JSON for $Description."
    }

    try {
        return ConvertFrom-Json -InputObject $Json -ErrorAction Stop
    }
    catch {
        throw "Unable to parse Azure CLI $Description JSON: $($_.Exception.Message)"
    }
}

# ------------------------------------------------------------
# 5. Check whether pipeline already exists
# ------------------------------------------------------------

Write-Host ''
Write-Host "Checking pipeline '$PipelineName'..." -ForegroundColor Cyan

$pipelineOutput = Invoke-AzDevOps `
    -Arguments @(
        'pipelines'
        'list'
        '--org', $Organization
        '--project', $Project
        '--output', 'json'
        '--only-show-errors'
    ) `
    -ErrorMessage "Unable to list pipelines in project '$Project'."

$pipelines = @(
    ConvertFrom-AzJson `
        -Json $pipelineOutput `
        -Description 'pipeline list'
)

$existingPipelines = @(
    $pipelines | Where-Object {
        [string]$_.name -ieq $PipelineName
    }
)

if ($existingPipelines.Count -gt 1) {
    throw "Multiple pipelines named '$PipelineName' exist in '$Project'."
}

if ($existingPipelines.Count -eq 1) {

    $existingPipeline = $existingPipelines[0]

    Write-Host ''
    Write-Host "Pipeline '$PipelineName' already exists." -ForegroundColor Green
    Write-Host "Pipeline ID: $($existingPipeline.id)"

    # Retrieve detailed configuration where available.
    $pipelineDetailsOutput = Invoke-AzDevOps `
        -Arguments @(
            'pipelines'
            'show'
            '--id', ([string]$existingPipeline.id)
            '--org', $Organization
            '--project', $Project
            '--output', 'json'
            '--only-show-errors'
        ) `
        -ErrorMessage "Unable to inspect existing pipeline '$PipelineName'."

    $pipelineDetails = ConvertFrom-AzJson `
        -Json $pipelineDetailsOutput `
        -Description 'existing pipeline details'

    $existingRepository = ''

    if ($pipelineDetails.configuration -and
        $pipelineDetails.configuration.repository) {

        $existingRepository = [string]$pipelineDetails.configuration.repository.name
    }

    if ([string]::IsNullOrWhiteSpace($existingRepository) -and
        $pipelineDetails.repository) {

        $existingRepository = [string]$pipelineDetails.repository.name
    }

    if (
        -not [string]::IsNullOrWhiteSpace($existingRepository) -and
        $existingRepository.TrimEnd('/') -ine $GitHubRepository
    ) {
        throw @"
Pipeline '$PipelineName' already exists but references a different repository.

Expected: $GitHubRepository
Actual:   $existingRepository

Update or recreate the existing pipeline.
"@
    }

    Write-Host 'Existing pipeline found. Skipping creation.' -ForegroundColor Green
    Write-Host 'No GitHub service connection validation is needed for an existing pipeline.'
    return
}

Write-Host "Pipeline '$PipelineName' does not exist. Preparing creation." -ForegroundColor Yellow

# ------------------------------------------------------------
# 6. Resolve GitHub service connection
# ------------------------------------------------------------

Write-Host ''
Write-Host "Checking GitHub service connection '$GitHubServiceConnection'..." -ForegroundColor Cyan

$serviceConnectionOutput = Invoke-AzDevOps `
    -Arguments @(
        'devops'
        'service-endpoint'
        'list'
        '--org', $Organization
        '--project', $Project
        '--output', 'json'
        '--only-show-errors'
    ) `
    -ErrorMessage "Unable to list service connections in project '$Project'."

$serviceConnections = @(
    ConvertFrom-AzJson `
        -Json $serviceConnectionOutput `
        -Description 'service connection list'
)

# Accept either the exact connection name or its GUID.
$matchedConnections = @(
    $serviceConnections | Where-Object {

        ([string]$_.name -ieq $GitHubServiceConnection) -or
        ([string]$_.id -ieq $GitHubServiceConnection)
    }
)

if ($matchedConnections.Count -eq 0) {

    $availableConnections = @(
        $serviceConnections | ForEach-Object {

            $connectionName = [string]$_.name
            $connectionType = [string]$_.type
            $connectionId = [string]$_.id

            "Name: $connectionName | Type: $connectionType | ID: $connectionId"
        }
    )

    if ($availableConnections.Count -eq 0) {
        $availableConnectionsText = 'No service connections were returned for this project.'
    }
    else {
        $availableConnectionsText = $availableConnections -join [Environment]::NewLine
    }

    throw @"
GitHub service connection '$GitHubServiceConnection' was not found.

Organization:
$Organization

Project:
$Project

Available service connections:
$availableConnectionsText

Required action:

1. Open Azure DevOps.
2. Navigate to Project Settings.
3. Open Service connections.
4. Locate an existing GitHub service connection or create one.
5. Supply its exact name or GUID to this script.

The connection must have type 'github' and must be authorized for pipeline use.
"@
}

if ($matchedConnections.Count -gt 1) {
    throw "Multiple service connections matched '$GitHubServiceConnection'. Supply the exact service connection GUID."
}

$serviceConnection = $matchedConnections[0]

# ------------------------------------------------------------
# 7. Validate connection type
# ------------------------------------------------------------

if ([string]$serviceConnection.type -ine 'github') {

    throw @"
The selected service connection is not a GitHub connection.

Connection name: $($serviceConnection.name)
Connection ID:   $($serviceConnection.id)
Expected type:   github
Actual type:     $($serviceConnection.type)

Create or select a GitHub service connection.
"@
}

# ------------------------------------------------------------
# 8. Validate connection readiness
# ------------------------------------------------------------

if ($serviceConnection.isReady -ne $true) {

    throw @"
GitHub service connection '$($serviceConnection.name)' is not ready.

Connection ID:
$($serviceConnection.id)

Open:
Project Settings -> Service connections -> $($serviceConnection.name)

Check its authentication and reauthorize it if necessary.
"@
}

$serviceConnectionId = [string]$serviceConnection.id

if ([string]::IsNullOrWhiteSpace($serviceConnectionId)) {
    throw "GitHub service connection '$($serviceConnection.name)' does not contain a valid ID."
}

Write-Host ''
Write-Host 'GitHub service connection validated.' -ForegroundColor Green
Write-Host "Connection name: $($serviceConnection.name)"
Write-Host "Connection ID:   $serviceConnectionId"
Write-Host "Connection type: $($serviceConnection.type)"
Write-Host "Connection URL:  $($serviceConnection.url)"

# ------------------------------------------------------------
# 9. Validate GitHub URL
# ------------------------------------------------------------

if (
    -not [string]::IsNullOrWhiteSpace([string]$serviceConnection.url) -and
    [string]$serviceConnection.url -notmatch 'github\.com'
) {
    throw @"
The selected service connection does not reference GitHub.

Connection: $($serviceConnection.name)
URL:        $($serviceConnection.url)
Repository: $GitHubRepository
"@
}

# ------------------------------------------------------------
# 10. Create Azure Pipeline
# ------------------------------------------------------------

Write-Host ''
Write-Host "Creating Azure Pipeline '$PipelineName'..." -ForegroundColor Cyan

$createOutput = Invoke-AzDevOps `
    -Arguments @(
        'pipelines'
        'create'
        '--name', $PipelineName
        '--repository', $GitHubRepository
        '--repository-type', 'github'
        '--branch', $Branch
        '--yaml-path', $YamlPath
        '--service-connection', $serviceConnectionId
        '--skip-first-run', 'true'
        '--org', $Organization
        '--project', $Project
        '--output', 'json'
        '--only-show-errors'
    ) `
    -ErrorMessage @"
Unable to create Azure Pipeline '$PipelineName'.

Repository: $GitHubRepository
Project: $Project
Service connection: $($serviceConnection.name)
Service connection ID: $serviceConnectionId

Verify:
- The GitHub repository exists.
- The branch exists.
- The YAML file exists in the repository.
- The GitHub service connection has access to the repository.
- The service connection is authorized for pipeline use.
- The Build Service identity can create pipelines.
"@

# ------------------------------------------------------------
# 11. Validate creation response
# ------------------------------------------------------------

$createdPipeline = ConvertFrom-AzJson `
    -Json $createOutput `
    -Description 'pipeline creation'

if ($null -eq $createdPipeline.id) {
    throw "Azure CLI reported success but did not return a pipeline ID for '$PipelineName'."
}

# ------------------------------------------------------------
# 12. Completion
# ------------------------------------------------------------

Write-Host ''
Write-Host '============================================================' -ForegroundColor Green
Write-Host ' AZURE PIPELINE CREATED SUCCESSFULLY' -ForegroundColor Green
Write-Host '============================================================' -ForegroundColor Green
Write-Host "Pipeline name          : $($createdPipeline.name)"
Write-Host "Pipeline ID            : $($createdPipeline.id)"
Write-Host "GitHub repository      : $GitHubRepository"
Write-Host "Branch                 : $Branch"
Write-Host "YAML                   : $YamlPath"
Write-Host "Service connection     : $($serviceConnection.name)"
Write-Host "Service connection ID  : $serviceConnectionId"
Write-Host 'First run              : Skipped'
Write-Host '============================================================' -ForegroundColor Green
