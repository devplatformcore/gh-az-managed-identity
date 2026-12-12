[CmdletBinding()]
param(
    [string] $ResourceType,

    [Parameter(Mandatory)]
    [string] $Organization,

    [Parameter(Mandatory)]
    [string] $Project,

    [string] $RepositoryMapPath = (Join-Path (Join-Path $PSScriptRoot '..') 'repository-map.json'),

    [switch] $CreateMissing
)

$ErrorActionPreference = 'Stop'
if (-not (Test-Path -LiteralPath $RepositoryMapPath -PathType Leaf)) {
    throw "Repository map '$RepositoryMapPath' does not exist."
}
try {
    $repositoryMap = Get-Content -LiteralPath $RepositoryMapPath -Raw | ConvertFrom-Json -ErrorAction Stop
}
catch {
    throw "Unable to read repository map '$RepositoryMapPath': $($_.Exception.Message)"
}

$resourceTypes = if ([string]::IsNullOrWhiteSpace($ResourceType)) {
    @($repositoryMap.resources | ForEach-Object { [string]$_.resourceType })
}
else {
    @($ResourceType)
}
if ($resourceTypes.Count -eq 0) {
    throw "No resources are listed in '$RepositoryMapPath'."
}

foreach ($resource in $resourceTypes) {
    $githubArguments = @{
        ResourceType = $resource
        RepositoryMapPath = $RepositoryMapPath
    }
    $azureArguments = @{
        ResourceType = $resource
        Organization = $Organization
        Project = $Project
        RepositoryMapPath = $RepositoryMapPath
    }
    if ($CreateMissing) {
        $githubArguments.CreateMissing = $true
        $azureArguments.CreateMissing = $true
    }

    & (Join-Path $PSScriptRoot 'ensure-github-repositories.ps1') `
        @githubArguments
    & (Join-Path $PSScriptRoot 'ensure-azure-repos.ps1') `
        @azureArguments
}

Write-Output "Repository checks passed for $($resourceTypes.Count) resource(s), including the common repositories."
