
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string] $ResourceType,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $RepositoryMapPath = (Join-Path $PSScriptRoot '..\repository-map.json'),

    [Parameter()]
    [string] $GitHubOwner,

    [Parameter()]
    [string] $GitHubToken = $env:GITHUB_TOKEN,

    [Parameter()]
    [ValidateSet('private', 'public', 'internal')]
    [string] $Visibility = 'private',

    [Parameter()]
    [switch] $CreateMissing
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Helper functions
# ---------------------------------------------------------------------------

function Get-RequiredProperty {
    param(
        [Parameter(Mandatory)] [object] $Object,
        [Parameter(Mandatory)] [string] $PropertyName,
        [Parameter(Mandatory)] [string] $Description
    )

    $property = $Object.PSObject.Properties[$PropertyName]

    if ($null -eq $property -or
        [string]::IsNullOrWhiteSpace([string]$property.Value)) {
        throw "$Description is missing or empty in repository-map.json."
    }

    return [string]$property.Value
}

function Get-GitHubHeaders {
    param([Parameter(Mandatory)][string] $Token)

    return @{
        Authorization          = "Bearer $Token"
        Accept                 = 'application/vnd.github+json'
        'X-GitHub-Api-Version' = '2022-11-28'
        'User-Agent'           = 'Terraform-Repository-Automation'
    }
}

function Invoke-GitHubApi {
    param(
        [Parameter(Mandatory)]
        [ValidateSet('GET', 'POST')]
        [string] $Method,

        [Parameter(Mandatory)]
        [string] $Uri,

        [object] $Body
    )

    $parameters = @{
        Method      = $Method
        Uri         = $Uri
        Headers     = $script:GitHubHeaders
        ErrorAction = 'Stop'
    }

    if ($null -ne $Body) {
        $parameters.ContentType = 'application/json'
        $parameters.Body = ConvertTo-Json -InputObject $Body -Depth 20
    }

    try {
        return Invoke-RestMethod @parameters
    }
    catch {
        $statusCode = $null

        if ($_.Exception.Response) {
            try {
                $statusCode = [int]$_.Exception.Response.StatusCode
            }
            catch {
                $statusCode = $null
            }
        }

        if ($statusCode -eq 404) {
            return $null
        }

        $message = $_.ErrorDetails.Message

        if ([string]::IsNullOrWhiteSpace($message)) {
            $message = $_.Exception.Message
        }

        throw "GitHub API request failed: $Method $Uri. $message"
    }
}

function Get-GitHubRepository {
    param(
        [Parameter(Mandatory)][string] $Owner,
        [Parameter(Mandatory)][string] $RepositoryName
    )

    $uri = "https://api.github.com/repos/$Owner/$RepositoryName"
    return Invoke-GitHubApi -Method GET -Uri $uri
}

function New-GitHubRepository {
    param(
        [Parameter(Mandatory)][string] $Owner,
        [Parameter(Mandatory)][string] $RepositoryName,

        [Parameter(Mandatory)]
        [ValidateSet('User', 'Organization')]
        [string] $OwnerType,

        [Parameter(Mandatory)]
        [ValidateSet('private', 'public', 'internal')]
        [string] $RepositoryVisibility
    )

    $body = @{
        name        = $RepositoryName
        description = "Terraform infrastructure repository: $RepositoryName"
        private     = ($RepositoryVisibility -eq 'private')
        auto_init   = $true
    }

    if ($RepositoryVisibility -eq 'internal') {
        $body.private = $false
        $body.visibility = 'internal'
    }

    if ($OwnerType -eq 'Organization') {
        $uri = "https://api.github.com/orgs/$Owner/repos"
    }
    else {
        $uri = 'https://api.github.com/user/repos'
    }

    Write-Host "Creating GitHub repository '$Owner/$RepositoryName'..."

    return Invoke-GitHubApi -Method POST -Uri $uri -Body $body
}

function Ensure-GitHubRepository {
    param(
        [Parameter(Mandatory)][string] $Owner,
        [Parameter(Mandatory)][string] $RepositoryName,

        [Parameter(Mandatory)]
        [ValidateSet('User', 'Organization')]
        [string] $OwnerType,

        [Parameter(Mandatory)]
        [ValidateSet('private', 'public', 'internal')]
        [string] $RepositoryVisibility,

        [Parameter(Mandatory)]
        [bool] $AllowCreate
    )

    $repository = Get-GitHubRepository `
        -Owner $Owner `
        -RepositoryName $RepositoryName

    if ($null -ne $repository) {
        Write-Host "Repository already exists: $Owner/$RepositoryName"
        return $repository
    }

    Write-Warning "Repository does not exist: $Owner/$RepositoryName"

    if (-not $AllowCreate) {
        Write-Warning "Creation is disabled. Re-run with -CreateMissing to create it."
        return $null
    }

    if (-not $PSCmdlet.ShouldProcess(
        "$Owner/$RepositoryName",
        'Create GitHub repository'
    )) {
        return $null
    }

    return New-GitHubRepository `
        -Owner $Owner `
        -RepositoryName $RepositoryName `
        -OwnerType $OwnerType `
        -RepositoryVisibility $RepositoryVisibility
}

# ---------------------------------------------------------------------------
# Validate inputs
# ---------------------------------------------------------------------------

if (-not (Test-Path -LiteralPath $RepositoryMapPath -PathType Leaf)) {
    throw "Repository map file not found: $RepositoryMapPath"
}

if ([string]::IsNullOrWhiteSpace($GitHubToken)) {
    throw @'
GitHub token is missing.
Pass -GitHubToken or define the GITHUB_TOKEN environment variable.
'@
}

$RepositoryMapPath = (Resolve-Path -LiteralPath $RepositoryMapPath).Path

Write-Host "Reading repository map: $RepositoryMapPath"

try {
    $repositoryMap = Get-Content -LiteralPath $RepositoryMapPath -Raw |
        ConvertFrom-Json
}
catch {
    throw "Unable to parse repository-map.json. $($_.Exception.Message)"
}

if ($null -eq $repositoryMap.centralRepository) {
    throw "The 'centralRepository' object is missing from repository-map.json."
}

if ($null -eq $repositoryMap.centralRepository.github) {
    throw "The 'centralRepository.github' object is missing from repository-map.json."
}

if ($null -eq $repositoryMap.resources) {
    throw "The 'resources' array is missing from repository-map.json."
}

# ---------------------------------------------------------------------------
# Resolve central repository
# ---------------------------------------------------------------------------

$centralName = Get-RequiredProperty `
    -Object $repositoryMap.centralRepository.github `
    -PropertyName 'name' `
    -Description 'centralRepository.github.name'

$mappedOwner = [string]$repositoryMap.centralRepository.github.owner

if ([string]::IsNullOrWhiteSpace($GitHubOwner)) {
    $GitHubOwner = $mappedOwner
}

if ([string]::IsNullOrWhiteSpace($GitHubOwner)) {
    throw "GitHub owner is missing. Set centralRepository.github.owner or pass -GitHubOwner."
}

# ---------------------------------------------------------------------------
# Resolve resource repository
# ---------------------------------------------------------------------------

$resourceEntries = @(
    $repositoryMap.resources |
        Where-Object {
            [string]$_.resourceType -eq $ResourceType
        }
)

if ($resourceEntries.Count -eq 0) {
    throw "Resource '$ResourceType' was not found in repository-map.json."
}

if ($resourceEntries.Count -gt 1) {
    throw "Duplicate resourceType '$ResourceType' entries found in repository-map.json."
}

$resourceEntry = $resourceEntries[0]

$resourceName = Get-RequiredProperty `
    -Object $resourceEntry `
    -PropertyName 'githubRepository' `
    -Description "resources[$ResourceType].githubRepository"

# ---------------------------------------------------------------------------
# Initialize GitHub API
# ---------------------------------------------------------------------------

$script:GitHubHeaders = Get-GitHubHeaders -Token $GitHubToken

Write-Host "Validating GitHub owner '$GitHubOwner'..."

$ownerResponse = Invoke-GitHubApi `
    -Method GET `
    -Uri "https://api.github.com/users/$GitHubOwner"

if ($null -eq $ownerResponse) {
    throw "GitHub owner '$GitHubOwner' was not found or is not accessible."
}

$ownerType = if ($ownerResponse.type -eq 'Organization') {
    'Organization'
}
else {
    'User'
}

if ($Visibility -eq 'internal' -and $ownerType -ne 'Organization') {
    throw "GitHub internal visibility is supported only for organization repositories."
}

Write-Host "GitHub owner type: $ownerType"
Write-Host "Central repository: $GitHubOwner/$centralName"
Write-Host "Resource repository: $GitHubOwner/$resourceName"
Write-Host "Create missing repositories: $([bool]$CreateMissing)"

# ---------------------------------------------------------------------------
# Ensure central repository
# ---------------------------------------------------------------------------

$centralRepository = Ensure-GitHubRepository `
    -Owner $GitHubOwner `
    -RepositoryName $centralName `
    -OwnerType $ownerType `
    -RepositoryVisibility $Visibility `
    -AllowCreate ([bool]$CreateMissing)

# ---------------------------------------------------------------------------
# Ensure resource repository
# ---------------------------------------------------------------------------

$resourceRepository = Ensure-GitHubRepository `
    -Owner $GitHubOwner `
    -RepositoryName $resourceName `
    -OwnerType $ownerType `
    -RepositoryVisibility $Visibility `
    -AllowCreate ([bool]$CreateMissing)

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

Write-Host ''
Write-Host 'GitHub repository validation completed.'
Write-Host "Resource type: $ResourceType"
Write-Host "GitHub owner: $GitHubOwner"
Write-Host "Central repository: $centralName"
Write-Host "Resource repository: $resourceName"

if ($null -eq $centralRepository) {
    Write-Warning "Central repository '$GitHubOwner/$centralName' is not available."
}

if ($null -eq $resourceRepository) {
    Write-Warning "Resource repository '$GitHubOwner/$resourceName' is not available."
}

if ($null -eq $centralRepository -or $null -eq $resourceRepository) {
    throw 'One or more required GitHub repositories are missing. No repository was created unless -CreateMissing was specified.'
}
