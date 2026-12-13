
[CmdletBinding(DefaultParameterSetName = 'Plan')]
param(
    [Parameter(Mandatory)]
    [string] $TerraformDirectory,

    [ValidateSet('resource')]
    [string] $DeploymentMode = 'resource',

    [ValidateSet('dev', 'stag', 'prod')]
    [string] $Environment = 'dev',

    [Parameter(Mandatory)]
    [ValidatePattern('^[a-z0-9][a-z0-9-]*$')]
    [string] $ResourceType,

    [Parameter(Mandatory)]
    [string] $ResourceGroupName,

    [Parameter(Mandatory)]
    [string] $StorageAccountName,

    [Parameter(Mandatory)]
    [string] $ContainerName,

    [string] $RepositoryMapPath = (Join-Path (Join-Path $PSScriptRoot '..') 'repository-map.json'),

    [string] $CatalogRootPath = (Join-Path (Join-Path $PSScriptRoot '..') 'terraform'),

    [Parameter(ParameterSetName = 'Apply')]
    [switch] $Apply,

    [Parameter(ParameterSetName = 'Apply')]
    [switch] $DestroyOnApplyFailure,

    [Parameter(ParameterSetName = 'Plan')]
    [switch] $SkipPlan,

    [Parameter(ParameterSetName = 'Plan')]
    [switch] $SkipDependencyStateCheck,

    [Parameter(ParameterSetName = 'Destroy', Mandatory)]
    [switch] $Destroy
)

$ErrorActionPreference = 'Stop'

# ------------------------------------------------------------
# Helper functions
# ------------------------------------------------------------

function Read-TextFile {
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "File does not exist: '$Path'."
    }

    $content = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop

    if ($null -eq $content) {
        return ''
    }

    return [string]$content
}

function Read-JsonFile {
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    try {
        $content = Read-TextFile -Path $Path

        if ([string]::IsNullOrWhiteSpace($content)) {
            throw 'JSON file is empty.'
        }

        return ConvertFrom-Json -InputObject $content -ErrorAction Stop
    }
    catch {
        throw "Unable to read JSON file '$Path': $($_.Exception.Message)"
    }
}

function Invoke-Terraform {
    param(
        [Parameter(Mandatory)]
        [string[]] $Arguments
    )

    Write-Host ""
    Write-Host "Executing: terraform $($Arguments -join ' ')" -ForegroundColor Cyan

    & terraform @Arguments

    $exitCode = $LASTEXITCODE

    if ($exitCode -ne 0) {
        throw "Terraform command failed with exit code $exitCode. Command: terraform $($Arguments -join ' ')"
    }
}

# ------------------------------------------------------------
# Terraform CLI validation
# ------------------------------------------------------------

if (-not (Get-Command terraform -ErrorAction SilentlyContinue)) {
    throw 'Terraform CLI is required to deploy a resource.'
}

if ($SkipDependencyStateCheck -and -not $SkipPlan) {
    throw '-SkipDependencyStateCheck can only be used with -SkipPlan.'
}

# ------------------------------------------------------------
# Validate Terraform directory
# ------------------------------------------------------------

if (-not (Test-Path -LiteralPath $TerraformDirectory -PathType Container)) {
    throw "Terraform directory '$TerraformDirectory' does not exist."
}

$resolvedDirectory = (Resolve-Path -LiteralPath $TerraformDirectory).Path

$rootTerraformFiles = @(
    Get-ChildItem -LiteralPath $resolvedDirectory -Filter '*.tf' -File
)

if ($rootTerraformFiles.Count -eq 0) {
    throw "No root Terraform configuration (*.tf) exists in '$resolvedDirectory'."
}

Write-Host "Terraform directory: $resolvedDirectory" -ForegroundColor Green

# ------------------------------------------------------------
# Environment tfvars validation
# ------------------------------------------------------------

$varFilePath = Join-Path (Join-Path $resolvedDirectory 'tfvars') "$Environment.tfvars"

if (-not (Test-Path -LiteralPath $varFilePath -PathType Leaf)) {
    throw "Environment variable file '$varFilePath' is required for '$Environment' deployment."
}

$resolvedVarFile = (Resolve-Path -LiteralPath $varFilePath).Path

$tfvarsContent = Read-TextFile -Path $resolvedVarFile

if ([string]::IsNullOrWhiteSpace($tfvarsContent)) {
    throw "Environment variable file '$resolvedVarFile' is empty."
}

Write-Host "Environment: $Environment" -ForegroundColor Green
Write-Host "Variable file: $resolvedVarFile" -ForegroundColor Green

# ------------------------------------------------------------
# Repository map validation
# ------------------------------------------------------------

if (-not (Test-Path -LiteralPath $RepositoryMapPath -PathType Leaf)) {
    throw "Repository map '$RepositoryMapPath' does not exist."
}

$repositoryMap = Read-JsonFile -Path $RepositoryMapPath

$resourceEntry = @(
    $repositoryMap.resources |
        Where-Object {
            $_.resourceType -ceq $ResourceType
        }
)

if ($resourceEntry.Count -ne 1) {
    throw "Resource '$ResourceType' must have exactly one entry in '$RepositoryMapPath'."
}

# ------------------------------------------------------------
# Resource metadata validation
# ------------------------------------------------------------

$metadataPath = Join-Path $resolvedDirectory 'metadata.json'

$resourceMetadata = Read-JsonFile -Path $metadataPath

if (
    [string]$resourceMetadata.name -cne $ResourceType -or
    [string]$resourceMetadata.resourceType -cne $ResourceType -or
    [string]$resourceMetadata.name -cnotmatch '^[a-z0-9][a-z0-9-]*$'
) {
    throw "Resource metadata '$metadataPath' must identify the selected resource '$ResourceType'."
}

$stateKey = "$Environment/$($resourceMetadata.name).tfstate"

Write-Host "Resource type: $ResourceType" -ForegroundColor Green
Write-Host "Terraform state key: $stateKey" -ForegroundColor Green

# ------------------------------------------------------------
# Dependency validation
# ------------------------------------------------------------

$dependencyArguments = [System.Collections.Generic.List[string]]::new()

$dependencies = @(
    $resourceEntry[0].dependencies |
        Where-Object {
            -not [string]::IsNullOrWhiteSpace([string]$_)
        }
)

foreach ($dependencyType in $dependencies) {

    Write-Host ""
    Write-Host "Checking dependency: $dependencyType" -ForegroundColor Cyan

    $dependencyMetadataPath = Join-Path (
        Join-Path $CatalogRootPath $dependencyType
    ) 'metadata.json'

    if (-not (Test-Path -LiteralPath $dependencyMetadataPath -PathType Leaf)) {
        throw "Dependency '$dependencyType' for '$ResourceType' has no metadata file at '$dependencyMetadataPath'."
    }

    $dependencyMetadata = Read-JsonFile -Path $dependencyMetadataPath

    if ([string]$dependencyMetadata.name -cne $dependencyType) {
        throw "Dependency metadata '$dependencyMetadataPath' must identify '$dependencyType'."
    }

    $dependencyStateKey = "$Environment/$($dependencyMetadata.name).tfstate"

    if (-not $SkipDependencyStateCheck) {

        if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
            throw "Azure CLI is required to verify dependency state '$dependencyStateKey'."
        }

        $blobExistsOutput = @(
            & az storage blob exists `
                --account-name $StorageAccountName `
                --container-name $ContainerName `
                --name $dependencyStateKey `
                --auth-mode login `
                --query exists `
                --output tsv `
                --only-show-errors 2>&1
        )

        $azExitCode = $LASTEXITCODE

        if ($azExitCode -ne 0) {
            throw "Unable to check Terraform dependency state '$dependencyStateKey': $($blobExistsOutput -join [Environment]::NewLine)"
        }

        if (($blobExistsOutput -join '').Trim() -cne 'true') {
            throw "Terraform dependency '$dependencyType' is not deployed. Expected state blob '$dependencyStateKey'. Deploy this dependency before '$ResourceType'."
        }

        Write-Host "Dependency state verified: $dependencyStateKey" -ForegroundColor Green
    }
    else {
        Write-Warning "Dependency state check skipped for '$dependencyType'."
    }
}

# ------------------------------------------------------------
# Azure Storage backend configuration
# ------------------------------------------------------------

$backendArguments = @(
    "-backend-config=resource_group_name=$ResourceGroupName"
    "-backend-config=storage_account_name=$StorageAccountName"
    "-backend-config=container_name=$ContainerName"
    "-backend-config=key=$stateKey"
    '-backend-config=use_azuread_auth=true'
)

# ------------------------------------------------------------
# Terraform variable resolution
# ------------------------------------------------------------

$resolvedVariableNames = [System.Collections.Generic.HashSet[string]]::new(
    [StringComparer]::Ordinal
)

# Read active tfvars assignments.
# Null-safe before regex processing.

foreach ($assignment in [regex]::Matches(
    [string]$tfvarsContent,
    '(?m)^\s*([A-Za-z_][A-Za-z0-9_]*)\s*='
)) {
    $null = $resolvedVariableNames.Add(
        [string]$assignment.Groups[1].Value
    )
}

# Include dependency-supplied variables, if configured.

foreach ($dependencyArgument in $dependencyArguments) {

    $dependencyMatch = [regex]::Match(
        [string]$dependencyArgument,
        '^-var=([^=]+)=.+$'
    )

    if ($dependencyMatch.Success) {
        $null = $resolvedVariableNames.Add(
            [string]$dependencyMatch.Groups[1].Value
        )
    }
}

# ------------------------------------------------------------
# Find required Terraform variables
# ------------------------------------------------------------

$requiredVariableNames = [System.Collections.Generic.List[string]]::new()

$terraformFiles = @(
    Get-ChildItem `
        -LiteralPath $resolvedDirectory `
        -Filter '*.tf' `
        -File `
        -Recurse `
        -Force |
        Where-Object {
            $_.FullName -notmatch '[\\/]\.(terraform|git)[\\/]'
        }
)

foreach ($variableFile in $terraformFiles) {

    Write-Host "Scanning Terraform file: $($variableFile.FullName)" -ForegroundColor DarkGray

    $terraformContent = Read-TextFile -Path $variableFile.FullName

    if ([string]::IsNullOrWhiteSpace($terraformContent)) {
        Write-Warning "Skipping empty Terraform file: $($variableFile.FullName)"
        continue
    }

    $variableMatches = [regex]::Matches(
        [string]$terraformContent,
        '(?ms)^\s*variable\s+"([^"]+)"\s*\{(?<body>.*?)^\s*\}'
    )

    foreach ($variableMatch in $variableMatches) {

        $variableName = [string]$variableMatch.Groups[1].Value
        $variableBody = [string]$variableMatch.Groups['body'].Value

        $hasDefault = $variableBody -match '(?m)^\s*default\s*='

        if (
            -not $hasDefault -and
            -not $resolvedVariableNames.Contains($variableName)
        ) {
            $requiredVariableNames.Add($variableName)
        }
    }
}

# ------------------------------------------------------------
# Validate missing required variables
# ------------------------------------------------------------

$missingRequiredVariables = @(
    $requiredVariableNames.ToArray() |
        Sort-Object -Unique
)

if ($missingRequiredVariables.Count -gt 0) {

    throw @"
Terraform variable validation failed.

Environment: $Environment
Resource: $ResourceType
Variable file: $resolvedVarFile

Missing required variables:
$($missingRequiredVariables -join ', ')

Add the missing variables as active assignments in the selected environment tfvars file.
"@
}

Write-Host ""
Write-Host "Terraform variable validation completed successfully." -ForegroundColor Green
Write-Host "Using variable file: $resolvedVarFile"

# ------------------------------------------------------------
# Terraform execution
# ------------------------------------------------------------

$terraformVariableArguments = @(
    $dependencyArguments.ToArray()
    "-var-file=$resolvedVarFile"
)

$planPath = $null

Push-Location $resolvedDirectory

try {

    # --------------------------------------------------------
    # Terraform init
    # --------------------------------------------------------

    Write-Host ""
    Write-Host "Initializing Terraform..." -ForegroundColor Cyan

    Invoke-Terraform -Arguments (
        @('init', '-input=false') + $backendArguments
    )

    # --------------------------------------------------------
    # Terraform validate
    # --------------------------------------------------------

    Write-Host ""
    Write-Host "Validating Terraform configuration..." -ForegroundColor Cyan

    Invoke-Terraform -Arguments @(
        'validate'
        '-no-color'
    )

    # --------------------------------------------------------
    # Skip plan
    # --------------------------------------------------------

    if ($SkipPlan) {

        Write-Output "Validated Terraform configuration for '$ResourceType'; skipped plan because a dependency state is not deployed."

        return
    }

    # --------------------------------------------------------
    # Terraform destroy
    # --------------------------------------------------------

    if ($Destroy) {

        Write-Host ""
        Write-Host "Destroying Terraform deployment..." -ForegroundColor Yellow

        Invoke-Terraform -Arguments (
            @(
                'destroy'
                '-input=false'
                '-auto-approve'
                '-no-color'
            ) + $terraformVariableArguments
        )

        Write-Output "Destroyed Terraform deployment with state '$stateKey'."

        return
    }

    # --------------------------------------------------------
    # Terraform plan
    # --------------------------------------------------------

    $planPath = Join-Path (
        [IO.Path]::GetTempPath()
    ) "terraform-$([guid]::NewGuid().ToString('N')).tfplan"

    Write-Host ""
    Write-Host "Generating Terraform plan..." -ForegroundColor Cyan

    $planArguments = @(
        'plan'
        '-input=false'
        '-no-color'
        "-out=$planPath"
    ) + $terraformVariableArguments

    Invoke-Terraform -Arguments $planArguments

    Write-Host ""
    Write-Host "Terraform plan generated successfully." -ForegroundColor Green

    # --------------------------------------------------------
    # Terraform apply
    # --------------------------------------------------------

    if ($Apply) {

        Write-Host ""
        Write-Host "Applying Terraform plan..." -ForegroundColor Cyan

        & terraform apply `
            -input=false `
            -no-color `
            $planPath

        $applyExitCode = $LASTEXITCODE

        if ($applyExitCode -ne 0) {

            if ($DestroyOnApplyFailure) {

                Write-Warning "Terraform apply failed. Automatic destroy was requested."

                & terraform destroy `
                    -input=false `
                    -auto-approve `
                    -no-color `
                    @terraformVariableArguments

                $destroyExitCode = $LASTEXITCODE

                if ($destroyExitCode -ne 0) {

                    throw "Terraform apply failed with exit code $applyExitCode and automatic Terraform destroy also failed with exit code $destroyExitCode."
                }

                throw "Terraform apply failed with exit code $applyExitCode; automatic Terraform destroy completed successfully."
            }

            throw "Terraform apply failed with exit code $applyExitCode."
        }

        Write-Host ""
        Write-Host "Terraform apply completed successfully." -ForegroundColor Green
    }
    else {

        Write-Host ""
        Write-Host "Terraform plan completed successfully. Apply was not requested." -ForegroundColor Green
    }
}
finally {

    # --------------------------------------------------------
    # Cleanup temporary plan
    # --------------------------------------------------------

    if (
        $planPath -and
        (Test-Path -LiteralPath $planPath -PathType Leaf)
    ) {

        Remove-Item `
            -LiteralPath $planPath `
            -Force `
            -ErrorAction SilentlyContinue

        Write-Host "Temporary Terraform plan cleaned up." -ForegroundColor DarkGray
    }

    Pop-Location
}
