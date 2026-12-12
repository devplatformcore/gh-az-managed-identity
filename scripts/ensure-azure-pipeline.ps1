[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $Organization,

    [Parameter(Mandatory)]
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
if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw 'Azure CLI with the azure-devops extension is required to manage pipeline definitions.'
}
if ([string]::IsNullOrWhiteSpace($env:AZURE_DEVOPS_EXT_PAT)) {
    throw 'Set AZURE_DEVOPS_EXT_PAT to a token with permission to create and inspect Azure Pipelines.'
}

$listOutput = @(& az pipelines list `
    --org $Organization `
    --project $Project `
    --output json `
    --only-show-errors 2>&1)
if ($LASTEXITCODE -ne 0) {
    throw "Unable to list pipelines in '$Project': $($listOutput -join [Environment]::NewLine)"
}
try {
    $pipelines = (($listOutput | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine) |
        ConvertFrom-Json -ErrorAction Stop
}
catch {
    throw "Azure CLI returned invalid pipeline-list JSON: $($_.Exception.Message)"
}

$existing = @($pipelines | Where-Object { [string]$_.name -ceq $PipelineName })
if ($existing.Count -gt 1) {
    throw "More than one Azure Pipeline is named '$PipelineName' in '$Project'."
}
if ($existing.Count -eq 1) {
    Write-Output "Azure Pipeline '$PipelineName' already exists."
    return
}

$createOutput = @(& az pipelines create `
    --name $PipelineName `
    --repository $GitHubRepository `
    --repository-type github `
    --branch $Branch `
    --yaml-path $YamlPath `
    --service-connection $GitHubServiceConnection `
    --skip-first-run true `
    --org $Organization `
    --project $Project `
    --output json `
    --only-show-errors 2>&1)
if ($LASTEXITCODE -ne 0) {
    throw "Unable to create Azure Pipeline '$PipelineName' for '$GitHubRepository': $($createOutput -join [Environment]::NewLine)"
}

Write-Output "Created Azure Pipeline '$PipelineName' for '$GitHubRepository' on '$Branch'."
