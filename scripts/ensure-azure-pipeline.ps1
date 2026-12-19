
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
    [string] $GitHubServiceConnection = 'SPN-GITHUB-PLATFORMCORE-01',

    # Optional: GUID is preferable to name in production.
    [Parameter()]
    [string] $GitHubServiceConnectionId = '1288c300-5ca6-463e-a2cc-2cc09b835c52'
)

$ErrorActionPreference = 'Stop'

# ============================================================
# 1. HELPER FUNCTIONS
# ============================================================

function Write-Section {
    param([string] $Message)

    Write-Host ''
    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host " $Message" -ForegroundColor Cyan
    Write-Host "============================================================" -ForegroundColor Cyan
}

function Invoke-Az {

    param(
        [Parameter(Mandatory)]
        [string[]] $Arguments,

        [Parameter(Mandatory)]
        [string] $ErrorMessage
    )

    $output = @(& az @Arguments 2>&1)
    $exitCode = $LASTEXITCODE

    $outputText = ($output | ForEach-Object {
        $_.ToString()
    }) -join [Environment]::NewLine

    if ($exitCode -ne 0) {
        throw @"
$ErrorMessage

Azure CLI exit code: $exitCode

$outputText
"@
    }

    return $outputText
}

function Convert-AzJson {

    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Json,

        [Parameter(Mandatory)]
        [string] $Description
    )

    if ([string]::IsNullOrWhiteSpace($Json)) {
        throw "Empty Azure CLI response: $Description"
    }

    try {
        return ConvertFrom-Json -InputObject $Json -ErrorAction Stop
    }
    catch {
        throw "Invalid JSON returned for ${Description}: $($_.Exception.Message)"
    }
}

function Normalize-Repository {

    param([string] $Repository)

    $value = $Repository.Trim().TrimEnd('/')

    $value = $value -replace '^https://github\.com/', ''
    $value = $value -replace '^git@github\.com:', ''

    if ($value.EndsWith('.git', [StringComparison]::OrdinalIgnoreCase)) {
        $value = $value.Substring(0, $value.Length - 4)
    }

    if ($value -notmatch '^[^/]+/[^/]+$') {
        throw "Invalid GitHub repository '$value'. Expected OWNER/REPOSITORY."
    }

    return $value
}

# ============================================================
# 2. NORMALIZE INPUTS
# ============================================================

$Organization = $Organization.Trim().TrimEnd('/')
$Project = $Project.Trim()
$PipelineName = $PipelineName.Trim()
$Branch = $Branch.Trim()
$YamlPath = $YamlPath.Trim().Replace('\', '/')
$GitHubServiceConnection = $GitHubServiceConnection.Trim()
$GitHubServiceConnectionId = $GitHubServiceConnectionId.Trim()

if ($Organization -notmatch '^https://dev\.azure\.com/[^/]+$') {
    throw "Invalid Azure DevOps organization URL: '$Organization'."
}

if ($YamlPath.StartsWith('/')) {
    throw "YAML path must be relative to the repository root."
}

if ($YamlPath -match '(^|/)\.\.(/|$)') {
    throw "YAML path must not contain parent-directory traversal."
}

if ($YamlPath -notmatch '\.ya?ml$') {
    throw "Invalid YAML file path: '$YamlPath'."
}

$GitHubRepository = Normalize-Repository $GitHubRepository

# Normalize Git branch references.
$Branch = $Branch -replace '^refs/heads/', ''

if ([string]::IsNullOrWhiteSpace($Branch)) {
    throw 'Branch cannot be empty.'
}

# ============================================================
# 3. DISPLAY CONFIGURATION
# ============================================================

Write-Section 'AZURE DEVOPS PIPELINE REGISTRATION'

Write-Host "Organization           : $Organization"
Write-Host "Project                : $Project"
Write-Host "Pipeline               : $PipelineName"
Write-Host "GitHub repository      : $GitHubRepository"
Write-Host "Branch                 : $Branch"
Write-Host "YAML                   : $YamlPath"
Write-Host "GitHub service connect.: $GitHubServiceConnection"

if (-not [string]::IsNullOrWhiteSpace($GitHubServiceConnectionId)) {
    Write-Host "Service connection ID  : $GitHubServiceConnectionId"
}

# ============================================================
# 4. VALIDATE PREREQUISITES
# ============================================================

Write-Section 'VALIDATING PREREQUISITES'

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw 'Azure CLI is not installed or unavailable in PATH.'
}

if ([string]::IsNullOrWhiteSpace($env:AZURE_DEVOPS_EXT_PAT)) {
    throw 'AZURE_DEVOPS_EXT_PAT environment variable is missing.'
}

$extensionOutput = @(
    & az extension show --name azure-devops --output json --only-show-errors 2>&1
)

if ($LASTEXITCODE -ne 0) {

    Write-Host 'Installing Azure DevOps CLI extension...' -ForegroundColor Yellow

    & az extension add --name azure-devops --only-show-errors

    if ($LASTEXITCODE -ne 0) {
        throw 'Unable to install Azure DevOps CLI extension.'
    }
}

Write-Host 'Azure CLI available.' -ForegroundColor Green
Write-Host 'Azure DevOps PAT detected.' -ForegroundColor Green
Write-Host 'Azure DevOps CLI extension available.' -ForegroundColor Green

# ============================================================
# 5. CONFIGURE AZURE DEVOPS CONTEXT
# ============================================================

Write-Section 'CONFIGURING AZURE DEVOPS'

Invoke-Az `
    -Arguments @(
        'devops'
        'configure'
        '--defaults'
        "organization=$Organization"
        "project=$Project"
        '--only-show-errors'
    ) `
    -ErrorMessage 'Unable to configure Azure DevOps context.' |
    Out-Null

Write-Host "Organization and project configured." -ForegroundColor Green

# ============================================================
# 6. CHECK EXISTING PIPELINE
# ============================================================

Write-Section 'CHECKING EXISTING PIPELINE'

$pipelineOutput = Invoke-Az `
    -Arguments @(
        'pipelines'
        'list'
        '--organization', $Organization
        '--project', $Project
        '--output', 'json'
        '--only-show-errors'
    ) `
    -ErrorMessage 'Unable to list Azure DevOps pipelines.'

$pipelines = @(Convert-AzJson `
    -Json $pipelineOutput `
    -Description 'pipeline list')

$existingPipelines = @(
    $pipelines | Where-Object {
        [string]$_.name -ieq $PipelineName
    }
)

if ($existingPipelines.Count -gt 1) {
    throw "Multiple pipelines named '$PipelineName' exist."
}

if ($existingPipelines.Count -eq 1) {

    $existingPipeline = $existingPipelines[0]

    Write-Host "Pipeline already exists." -ForegroundColor Green
    Write-Host "Pipeline ID: $($existingPipeline.id)"

    $detailsOutput = Invoke-Az `
        -Arguments @(
            'pipelines'
            'show'
            '--id', ([string]$existingPipeline.id)
            '--organization', $Organization
            '--project', $Project
            '--output', 'json'
            '--only-show-errors'
        ) `
        -ErrorMessage 'Unable to inspect existing pipeline.'

    $details = Convert-AzJson `
        -Json $detailsOutput `
        -Description 'pipeline details'

    $existingRepository = ''

    if ($details.configuration.repository.name) {
        $existingRepository = [string]$details.configuration.repository.name
    }
    elseif ($details.repository.name) {
        $existingRepository = [string]$details.repository.name
    }

    if (
        -not [string]::IsNullOrWhiteSpace($existingRepository) -and
        $existingRepository.TrimEnd('/') -ine $GitHubRepository
    ) {
        throw @"
Existing pipeline references a different repository.

Expected: $GitHubRepository
Actual:   $existingRepository
"@
    }

    Write-Host 'Existing pipeline is already registered.' -ForegroundColor Green
    Write-Host 'Skipping pipeline creation.'
    return
}

Write-Host "Pipeline does not exist. Continuing." -ForegroundColor Yellow

# ============================================================
# 7. DISCOVER GITHUB SERVICE CONNECTIONS USING AZ CLI
# ============================================================

Write-Section 'DISCOVERING GITHUB SERVICE CONNECTION'

Write-Host "Target project: $Project"
Write-Host "Requested connection: $GitHubServiceConnection"

$endpointOutput = Invoke-Az `
    -Arguments @(
        'devops'
        'service-endpoint'
        'list'
        '--organization', $Organization
        '--project', $Project
        '--output', 'json'
        '--only-show-errors'
    ) `
    -ErrorMessage @"
Unable to retrieve service connections.

Check:
- PAT validity and expiry.
- PAT service endpoint read scope.
- Identity permissions to view service connections.
- Organization and project access.
"@

$serviceConnections = @(
    Convert-AzJson `
        -Json $endpointOutput `
        -Description 'service connection list'
)

Write-Host "Service connections returned: $($serviceConnections.Count)"

if ($serviceConnections.Count -eq 0) {
    throw @"
Azure DevOps returned zero service connections for this project.

Organization: $Organization
Project: $Project

The requested connection cannot be validated.

Please check:

1. Open Project Settings -> Service connections.
2. Confirm SPN-GITHUB-PLATFORMCORE-01 exists in this project.
3. If shared, confirm the connection is shared with this project.
4. Check the PAT identity's View service connections permission.
5. Check that AZURE_DEVOPS_EXT_PAT belongs to the intended identity.

No pipeline was created.
"@
}

Write-Host ''
Write-Host 'Available service connections:' -ForegroundColor Cyan

foreach ($connection in $serviceConnections) {
    Write-Host (
        "Name: {0} | Type: {1} | ID: {2} | Ready: {3}" -f
        $connection.name,
        $connection.type,
        $connection.id,
        $connection.isReady
    )
}

# ============================================================
# 8. MATCH SERVICE CONNECTION
# ============================================================

if (-not [string]::IsNullOrWhiteSpace($GitHubServiceConnectionId)) {

    $matchedConnections = @(
        $serviceConnections | Where-Object {
            [string]$_.id -ieq $GitHubServiceConnectionId
        }
    )

    if ($matchedConnections.Count -eq 0) {
        throw "Service connection GUID '$GitHubServiceConnectionId' was not found in project '$Project'."
    }
}
else {

    $matchedConnections = @(
        $serviceConnections | Where-Object {
            [string]$_.name -ieq $GitHubServiceConnection -or
            [string]$_.id -ieq $GitHubServiceConnection
        }
    )
}

if ($matchedConnections.Count -eq 0) {
    throw @"
GitHub service connection '$GitHubServiceConnection' was not found.

Connections were successfully retrieved, but no exact match exists.

Check the connection name or provide its GUID.
"@
}

if ($matchedConnections.Count -gt 1) {
    throw "Multiple service connections matched. Supply GitHubServiceConnectionId."
}

$serviceConnection = $matchedConnections[0]

# ============================================================
# 9. VALIDATE SERVICE CONNECTION
# ============================================================

Write-Section 'VALIDATING GITHUB SERVICE CONNECTION'

if ([string]$serviceConnection.type -ine 'github') {
    throw @"
Incorrect service connection type.

Name: $($serviceConnection.name)
Type: $($serviceConnection.type)
Expected: github
"@
}

if ($serviceConnection.isReady -ne $true) {
    throw "GitHub service connection '$($serviceConnection.name)' is not ready."
}

$serviceConnectionId = [string]$serviceConnection.id

if ([string]::IsNullOrWhiteSpace($serviceConnectionId)) {
    throw 'Service connection ID is empty.'
}

if ($serviceConnectionId -notmatch '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') {
    throw "Invalid service connection GUID: '$serviceConnectionId'."
}

if (
    -not [string]::IsNullOrWhiteSpace([string]$serviceConnection.url) -and
    [string]$serviceConnection.url -notmatch 'github\.com'
) {
    throw "Selected service connection does not reference GitHub."
}

Write-Host 'GitHub service connection validated.' -ForegroundColor Green
Write-Host "Connection name: $($serviceConnection.name)"
Write-Host "Connection ID: $serviceConnectionId"
Write-Host "Connection type: $($serviceConnection.type)"

# ============================================================
# 10. CREATE AZURE DEVOPS PIPELINE
# ============================================================

Write-Section 'CREATING AZURE DEVOPS PIPELINE'

Write-Host "Pipeline: $PipelineName"
Write-Host "Repository: $GitHubRepository"
Write-Host "Branch: $Branch"
Write-Host "YAML: $YamlPath"
Write-Host "Service connection ID: $serviceConnectionId"

$createOutput = Invoke-Az `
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
        '--organization', $Organization
        '--project', $Project
        '--output', 'json'
        '--only-show-errors'
    ) `
    -ErrorMessage @"
Azure DevOps pipeline creation failed.

Pipeline: $PipelineName
Repository: $GitHubRepository
Branch: $Branch
YAML: $YamlPath
Service connection: $($serviceConnection.name)

Check:
- GitHub repository exists.
- Branch exists.
- YAML file exists on the specified branch.
- GitHub service connection can access the repository.
- Pipeline creation permissions.
- Service connection authorization.
"@

# ============================================================
# 11. VALIDATE CREATION RESPONSE
# ============================================================

$createdPipeline = Convert-AzJson `
    -Json $createOutput `
    -Description 'pipeline creation response'

if ($null -eq $createdPipeline.id) {
    throw 'Pipeline creation response did not contain a pipeline ID.'
}

# ============================================================
# 12. COMPLETION
# ============================================================

Write-Section 'AZURE PIPELINE CREATED SUCCESSFULLY'

Write-Host "Pipeline name            : $($createdPipeline.name)" -ForegroundColor Green
Write-Host "Pipeline ID              : $($createdPipeline.id)"
Write-Host "GitHub repository        : $GitHubRepository"
Write-Host "GitHub service connection: $($serviceConnection.name)"
Write-Host "Service connection ID    : $serviceConnectionId"
Write-Host "Branch                   : $Branch"
Write-Host "YAML                     : $YamlPath"
Write-Host "First run                : Skipped"
Write-Host ''
Write-Host 'Pipeline registration completed successfully.' -ForegroundColor Green
