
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
# Validate prerequisites
# ------------------------------------------------------------

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw 'Azure CLI with the azure-devops extension is required.'
}

if ([string]::IsNullOrWhiteSpace($env:AZURE_DEVOPS_EXT_PAT)) {
    throw 'AZURE_DEVOPS_EXT_PAT must contain a valid Azure DevOps PAT.'
}

# Normalize repository name.

$GitHubRepository = $GitHubRepository.Trim().TrimEnd('/')

if ($GitHubRepository -match '^https://github\.com/') {
    $GitHubRepository = $GitHubRepository -replace '^https://github\.com/', ''
}

if ($GitHubRepository.EndsWith('.git')) {
    $GitHubRepository = $GitHubRepository.Substring(
        0,
        $GitHubRepository.Length - 4
    )
}

if ($GitHubRepository -notmatch '^[^/]+/[^/]+$') {
    throw "Invalid GitHub repository '$GitHubRepository'. Expected OWNER/REPOSITORY."
}

# ------------------------------------------------------------
# Helper function: execute Azure CLI safely
# ------------------------------------------------------------

function Invoke-AzDevOps {
    param(
        [Parameter(Mandatory)]
        [string[]] $Arguments,

        [Parameter(Mandatory)]
        [string] $ErrorMessage
    )

    $output = @(& az @Arguments 2>&1)
    $exitCode = $LASTEXITCODE

    $outputText = (
        $output | ForEach-Object { $_.ToString() }
    ) -join [Environment]::NewLine

    if ($exitCode -ne 0) {
        throw "$ErrorMessage`nAzure CLI exit code: $exitCode`n$outputText"
    }

    return $outputText
}

function ConvertFrom-AzJson {
    param(
        [Parameter(Mandatory)]
        [string] $Json,

        [Parameter(Mandatory)]
        [string] $Description
    )

    try {
        return ConvertFrom-Json -InputObject $Json -ErrorAction Stop
    }
    catch {
        throw "Unable to parse Azure CLI $Description JSON: $($_.Exception.Message)"
    }
}

# ------------------------------------------------------------
# Resolve GitHub service connection
# ------------------------------------------------------------

Write-Output "Checking GitHub service connection '$GitHubServiceConnection'."

$serviceConnectionOutput = Invoke-AzDevOps `
    -Arguments @(
        'devops',
        'service-endpoint',
        'list',
        '--org', $Organization,
        '--project', $Project,
        '--output', 'json',
        '--only-show-errors'
    ) `
    -ErrorMessage "Unable to list service connections in project '$Project'."

$serviceConnections = @(
    ConvertFrom-AzJson `
        -Json $serviceConnectionOutput `
        -Description 'service connection list'
)

# Accept either a service connection name or its GUID.

$matchedConnections = @(
    $serviceConnections | Where-Object {
        ([string]$_.name -ceq $GitHubServiceConnection) -or
        ([string]$_.id -ceq $GitHubServiceConnection)
    }
)

if ($matchedConnections.Count -eq 0) {
    throw @"
GitHub service connection '$GitHubServiceConnection' was not found.

Create or verify the connection under:

Project Settings -> Service connections

Project: $Project
Organization: $Organization

Ensure that the connection is created in this project, not another project.
"@
}

if ($matchedConnections.Count -gt 1) {
    throw "Multiple service connections matched '$GitHubServiceConnection'. Supply the exact service connection GUID."
}

$serviceConnection = $matchedConnections[0]

# Verify connection type.

if ([string]$serviceConnection.type -ine 'github') {
    throw @"
Service connection '$($serviceConnection.name)' is not a GitHub service connection.

Expected type: github
Actual type: $($serviceConnection.type)

Create a GitHub service connection instead of a generic or Azure Resource Manager connection.
"@
}

# Verify connection readiness.

if ($serviceConnection.isReady -ne $true) {
    throw @"
GitHub service connection '$($serviceConnection.name)' is not ready.

Check its authentication and authorization under:

Project Settings -> Service connections -> $($serviceConnection.name)

Reauthorize the GitHub connection if necessary.
"@
}

$serviceConnectionId = [string]$serviceConnection.id

if ([string]::IsNullOrWhiteSpace($serviceConnectionId)) {
    throw "GitHub service connection '$($serviceConnection.name)' does not contain a valid ID."
}

Write-Output "GitHub service connection verified."
Write-Output "Service connection name: $($serviceConnection.name)"
Write-Output "Service connection ID: $serviceConnectionId"

# ------------------------------------------------------------
# Verify repository authorization information
# ------------------------------------------------------------

Write-Output "Checking GitHub repository configuration: $GitHubRepository"

if ($serviceConnection.url -and
    ([string]$serviceConnection.url -notmatch 'github\.com')) {

    throw @"
The selected service connection does not reference GitHub.

Service connection: $($serviceConnection.name)
URL: $($serviceConnection.url)
Repository: $GitHubRepository
"@
}

# ------------------------------------------------------------
# Check whether pipeline already exists
# ------------------------------------------------------------

Write-Output "Checking whether pipeline '$PipelineName' already exists."

$pipelineOutput = Invoke-AzDevOps `
    -Arguments @(
        'pipelines',
        'list',
        '--org', $Organization,
        '--project', $Project,
        '--output', 'json',
        '--only-show-errors'
    ) `
    -ErrorMessage "Unable to list pipelines in '$Project'."

$pipelines = @(
    ConvertFrom-AzJson `
        -Json $pipelineOutput `
        -Description 'pipeline list'
)

$existingPipelines = @(
    $pipelines | Where-Object {
        [string]$_.name -ceq $PipelineName
    }
)

if ($existingPipelines.Count -gt 1) {
    throw "Multiple pipelines named '$PipelineName' exist in '$Project'."
}

if ($existingPipelines.Count -eq 1) {

    $existingPipeline = $existingPipelines[0]

    Write-Output "Pipeline '$PipelineName' already exists."
    Write-Output "Pipeline ID: $($existingPipeline.id)"

    # Verify that the existing pipeline is associated with
    # the expected GitHub repository.

    $existingRepository = [string]$existingPipeline.repository.name

    if (-not [string]::IsNullOrWhiteSpace($existingRepository) -and
        $existingRepository.TrimEnd('/') -ine $GitHubRepository) {

        throw @"
Pipeline '$PipelineName' already exists but references a different repository.

Expected: $GitHubRepository
Actual: $existingRepository

Update or recreate the pipeline with the correct repository.
"@
    }

    Write-Output "Existing pipeline configuration is valid."
    return
}

# ------------------------------------------------------------
# Create Azure Pipeline
# ------------------------------------------------------------

Write-Output "Creating Azure Pipeline '$PipelineName'."

Write-Output "Repository: $GitHubRepository"
Write-Output "Branch: $Branch"
Write-Output "YAML: $YamlPath"
Write-Output "Service connection ID: $serviceConnectionId"

$createOutput = Invoke-AzDevOps `
    -Arguments @(
        'pipelines',
        'create',
        '--name', $PipelineName,
        '--repository', $GitHubRepository,
        '--repository-type', 'github',
        '--branch', $Branch,
        '--yaml-path', $YamlPath,
        '--service-connection', $serviceConnectionId,
        '--skip-first-run', 'true',
        '--org', $Organization,
        '--project', $Project,
        '--output', 'json',
        '--only-show-errors'
    ) `
    -ErrorMessage @"
Unable to create Azure Pipeline '$PipelineName'.

Repository: $GitHubRepository
Project: $Project
Service connection: $($serviceConnection.name)
Service connection ID: $serviceConnectionId

Verify that the GitHub service connection has permission to access this repository and create repository webhooks.
"@

# ------------------------------------------------------------
# Validate creation response
# ------------------------------------------------------------

$createdPipeline = ConvertFrom-AzJson `
    -Json $createOutput `
    -Description 'pipeline creation'

if ($null -eq $createdPipeline.id) {
    throw "Azure CLI reported success but did not return a pipeline ID for '$PipelineName'."
}

Write-Output '------------------------------------------------------------'
Write-Output 'Azure Pipeline created successfully.'
Write-Output "Pipeline name: $($createdPipeline.name)"
Write-Output "Pipeline ID: $($createdPipeline.id)"
Write-Output "Repository: $GitHubRepository"
Write-Output "Branch: $Branch"
Write-Output '------------------------------------------------------------'
