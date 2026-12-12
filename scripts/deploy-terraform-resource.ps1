[CmdletBinding(DefaultParameterSetName = 'Plan')]
param(
    [Parameter(Mandatory)]
    [string] $TerraformDirectory,

    [ValidateSet('resource')]
    [string] $DeploymentMode = 'resource',

    [ValidateSet('dev', 'stag', 'prod')]
    [string] $Environment = 'dev',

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
if (-not (Get-Command terraform -ErrorAction SilentlyContinue)) {
    throw 'Terraform CLI is required to deploy a resource.'
}
if ($SkipDependencyStateCheck -and -not $SkipPlan) {
    throw '-SkipDependencyStateCheck can only be used with -SkipPlan.'
}

$resolvedDirectory = (Resolve-Path -LiteralPath $TerraformDirectory).Path
if (-not (Get-ChildItem -LiteralPath $resolvedDirectory -Filter '*.tf' -File)) {
    throw "No root Terraform configuration (*.tf) exists in '$resolvedDirectory'."
}
$varFilePath = Join-Path (Join-Path $resolvedDirectory 'tfvars') "$Environment.tfvars"
if (-not (Test-Path -LiteralPath $varFilePath -PathType Leaf)) {
    throw "Environment variable file '$varFilePath' is required for '$Environment' deployment."
}

if (-not (Test-Path -LiteralPath $RepositoryMapPath -PathType Leaf)) {
    throw "Repository map '$RepositoryMapPath' does not exist."
}
try {
    $repositoryMap = Get-Content -LiteralPath $RepositoryMapPath -Raw | ConvertFrom-Json -ErrorAction Stop
}
catch {
    throw "Unable to read repository map '$RepositoryMapPath': $($_.Exception.Message)"
}

$dependencyArguments = [System.Collections.Generic.List[string]]::new()
$metadataPath = Join-Path $resolvedDirectory 'metadata.json'
if (-not (Test-Path -LiteralPath $metadataPath -PathType Leaf)) {
    throw "Resource metadata was not found at '$metadataPath'."
}
try {
    $resourceMetadata = Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json -ErrorAction Stop
}
catch {
    throw "Unable to read resource metadata '$metadataPath': $($_.Exception.Message)"
}
if ([string]$resourceMetadata.name -cne $ResourceType -or
    [string]$resourceMetadata.resourceType -cne $ResourceType -or
    [string]$resourceMetadata.name -cnotmatch '^[a-z0-9][a-z0-9-]*$') {
    throw "Resource metadata '$metadataPath' must identify the selected resource '$ResourceType'."
}
$stateKey = "$Environment/$($resourceMetadata.name).tfstate"

$resourceEntry = @($repositoryMap.resources | Where-Object { $_.resourceType -ceq $ResourceType })
if ($resourceEntry.Count -ne 1) {
    throw "Resource '$ResourceType' must have exactly one entry in '$RepositoryMapPath'."
}
$dependencies = @($resourceEntry[0].dependencies | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
foreach ($dependencyType in $dependencies) {
    $dependencyMetadataPath = Join-Path (Join-Path $CatalogRootPath $dependencyType) 'metadata.json'
    if (-not (Test-Path -LiteralPath $dependencyMetadataPath -PathType Leaf)) {
        throw "Dependency '$dependencyType' for '$ResourceType' has no metadata file at '$dependencyMetadataPath'."
    }
    try {
        $dependencyMetadata = Get-Content -LiteralPath $dependencyMetadataPath -Raw | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "Unable to read dependency metadata '$dependencyMetadataPath': $($_.Exception.Message)"
    }
    if ([string]$dependencyMetadata.name -cne $dependencyType) {
        throw "Dependency metadata '$dependencyMetadataPath' must identify '$dependencyType'."
    }

    $dependencyStateKey = "$Environment/$($dependencyMetadata.name).tfstate"
    if (-not $SkipDependencyStateCheck) {
        if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
            throw "Azure CLI is required to verify dependency state '$dependencyStateKey'."
        }
        $blobExistsOutput = @(& az storage blob exists `
            --account-name $StorageAccountName `
            --container-name $ContainerName `
            --name $dependencyStateKey `
            --auth-mode login `
            --query exists `
            --output tsv `
            --only-show-errors 2>&1)
        if ($LASTEXITCODE -ne 0) {
            throw "Unable to check Terraform dependency state '$dependencyStateKey': $($blobExistsOutput -join [Environment]::NewLine)"
        }
        if (($blobExistsOutput -join '').Trim() -cne 'true') {
            throw "Terraform dependency '$dependencyType' is not deployed; expected state blob '$dependencyStateKey'. Deploy this dependency before '$ResourceType'."
        }
    }

    $dependencyVariable = switch ($dependencyType) {
        'az-managed-identity' { 'managed_identity_state_key' }
        'az-virtual-network' { 'virtual_network_state_key' }
        default { $null }
    }
    if (-not $dependencyVariable) {
        throw "No Terraform remote-state variable mapping exists for dependency '$dependencyType'."
    }
    $dependencyArguments.Add("-var=$dependencyVariable=$dependencyStateKey")
}

if ($dependencies.Count -gt 0) {
    $dependencyArguments.Add("-var=state_resource_group_name=$ResourceGroupName")
    $dependencyArguments.Add("-var=state_storage_account_name=$StorageAccountName")
    $dependencyArguments.Add("-var=state_container_name=$ContainerName")
}

$backendArguments = @(
    "-backend-config=resource_group_name=$ResourceGroupName",
    "-backend-config=storage_account_name=$StorageAccountName",
    "-backend-config=container_name=$ContainerName",
    "-backend-config=key=$stateKey",
    '-backend-config=use_azuread_auth=true'
)

$resolvedVarFile = (Resolve-Path -LiteralPath $varFilePath).Path
$terraformVariableArguments = @($dependencyArguments.ToArray()) + "-var-file=$resolvedVarFile"

$resolvedVariableNames = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$tfvarsContent = Get-Content -LiteralPath $resolvedVarFile -Raw
foreach ($assignment in [regex]::Matches($tfvarsContent, '(?m)^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=')) {
    $null = $resolvedVariableNames.Add([string]$assignment.Groups[1].Value)
}
foreach ($dependencyArgument in $dependencyArguments) {
    $dependencyMatch = [regex]::Match([string]$dependencyArgument, '^-var=([^=]+)=.+$')
    if ($dependencyMatch.Success) {
        $null = $resolvedVariableNames.Add([string]$dependencyMatch.Groups[1].Value)
    }
}

$requiredVariableNames = [System.Collections.Generic.List[string]]::new()
foreach ($variableFile in Get-ChildItem -LiteralPath $resolvedDirectory -Filter '*.tf' -File -Recurse -Force |
    Where-Object { $_.FullName -notmatch '[\\/]\.(terraform|git)[\\/]' }) {
    $terraformContent = Get-Content -LiteralPath $variableFile.FullName -Raw
    foreach ($variableMatch in [regex]::Matches(
        $terraformContent,
        '(?ms)^variable\s+"([^"]+)"\s*\{(?<body>.*?)^\}'
    )) {
        $variableName = [string]$variableMatch.Groups[1].Value
        $variableBody = [string]$variableMatch.Groups['body'].Value
        if ($variableBody -notmatch '(?m)^\s*default\s*=' -and
            -not $resolvedVariableNames.Contains($variableName)) {
            $requiredVariableNames.Add($variableName)
        }
    }
}
$missingRequiredVariables = @($requiredVariableNames.ToArray() | Sort-Object -Unique)
if ($missingRequiredVariables.Count -gt 0) {
    throw "Terraform variable file '$resolvedVarFile' is missing required values: $($missingRequiredVariables -join ', '). Add them as active assignments (not commented out) in the selected environment tfvars file."
}

Write-Host "Using Terraform variable file '$resolvedVarFile' for environment '$Environment'."

$planPath = $null
Push-Location $resolvedDirectory
try {
    & terraform init -input=false @backendArguments
    if ($LASTEXITCODE -ne 0) {
        throw "terraform init failed with exit code $LASTEXITCODE."
    }

    & terraform validate -no-color
    if ($LASTEXITCODE -ne 0) {
        throw "terraform validate failed with exit code $LASTEXITCODE."
    }

    if ($SkipPlan) {
        Write-Output "Validated Terraform configuration for '$ResourceType'; skipped plan because a dependency state is not deployed."
        return
    }

    if ($Destroy) {
        & terraform destroy -input=false -auto-approve -no-color @terraformVariableArguments
        if ($LASTEXITCODE -ne 0) {
            throw "terraform destroy failed with exit code $LASTEXITCODE."
        }
        Write-Output "Destroyed Terraform deployment with state '$stateKey'."
        return
    }

    $planPath = Join-Path ([IO.Path]::GetTempPath()) "terraform-$([guid]::NewGuid().ToString('N')).tfplan"
    $planArguments = @('plan', '-input=false', '-no-color', "-out=$planPath") + $terraformVariableArguments
    & terraform @planArguments
    if ($LASTEXITCODE -ne 0) {
        throw "terraform plan failed with exit code $LASTEXITCODE."
    }

    if ($Apply) {
        & terraform apply -input=false -no-color $planPath
        $applyExitCode = $LASTEXITCODE
        if ($applyExitCode -ne 0) {
            if ($DestroyOnApplyFailure) {
                & terraform destroy -input=false -auto-approve -no-color @terraformVariableArguments
                $destroyExitCode = $LASTEXITCODE
                if ($destroyExitCode -ne 0) {
                    throw "terraform apply failed with exit code $applyExitCode and automatic terraform destroy also failed with exit code $destroyExitCode."
                }
                throw "terraform apply failed with exit code $applyExitCode; automatic terraform destroy completed successfully."
            }
            throw "terraform apply failed with exit code $applyExitCode."
        }
    }
}
finally {
    if ($planPath -and (Test-Path -LiteralPath $planPath)) {
        Remove-Item -LiteralPath $planPath -Force
    }
    Pop-Location
}
