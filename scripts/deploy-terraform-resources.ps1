[CmdletBinding(DefaultParameterSetName = 'Plan')]
param(
    [Parameter(Mandatory)]
    [string] $TerraformRoot,

    [ValidateSet('dev', 'stag', 'prod')]
    [string] $Environment = 'dev',

    [Parameter(Mandatory)]
    [string] $ResourceGroupName,

    [Parameter(Mandatory)]
    [string] $StorageAccountName,

    [Parameter(Mandatory)]
    [string] $ContainerName,

    [string] $RepositoryMapPath = (Join-Path (Join-Path $PSScriptRoot '..') 'repository-map.json'),

    [Parameter(ParameterSetName = 'Apply')]
    [switch] $Apply,

    [Parameter(ParameterSetName = 'Apply')]
    [switch] $DestroyOnApplyFailure,

    [Parameter(ParameterSetName = 'Destroy', Mandatory)]
    [switch] $Destroy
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
if (@($repositoryMap.resources).Count -eq 0) {
    throw "Repository map '$RepositoryMapPath' must define at least one resource."
}

$repositoryRoot = (Resolve-Path -LiteralPath (Split-Path -Parent $RepositoryMapPath)).Path
$terraformRootPath = if ([IO.Path]::IsPathRooted($TerraformRoot)) {
    (Resolve-Path -LiteralPath $TerraformRoot).Path
}
else {
    (Resolve-Path -LiteralPath (Join-Path $repositoryRoot $TerraformRoot)).Path
}

$resourceByType = @{}
foreach ($resource in @($repositoryMap.resources)) {
    $resourceType = [string]$resource.resourceType
    if ($resourceType -cnotmatch '^[a-z0-9][a-z0-9-]*$' -or $resourceByType.ContainsKey($resourceType)) {
        throw "Repository map '$RepositoryMapPath' contains an invalid or duplicate resource type '$resourceType'."
    }

    $resourceDirectory = Join-Path $terraformRootPath $resourceType
    if (-not (Test-Path -LiteralPath $resourceDirectory -PathType Container)) {
        throw "Terraform root for '$resourceType' was not found at '$resourceDirectory'."
    }
    if (-not (Get-ChildItem -LiteralPath $resourceDirectory -Filter '*.tf' -File)) {
        throw "Terraform root for '$resourceType' has no root-level .tf configuration."
    }
    $metadataPath = Join-Path $resourceDirectory 'metadata.json'
    if (-not (Test-Path -LiteralPath $metadataPath -PathType Leaf)) {
        throw "Terraform root for '$resourceType' has no metadata file at '$metadataPath'."
    }
    $variableFilePath = Join-Path (Join-Path $resourceDirectory 'tfvars') "$Environment.tfvars"
    if (-not (Test-Path -LiteralPath $variableFilePath -PathType Leaf)) {
        throw "Terraform environment file '$variableFilePath' is required for all-resource deployment."
    }
    $resourceByType[$resourceType] = $resource
}

$unmappedResourceDirectories = @(
    Get-ChildItem -LiteralPath $terraformRootPath -Directory |
        Where-Object {
            (Test-Path -LiteralPath (Join-Path $_.FullName 'metadata.json') -PathType Leaf) -and
            -not $resourceByType.ContainsKey($_.Name)
        } |
        Select-Object -ExpandProperty Name
)
if ($unmappedResourceDirectories.Count -gt 0) {
    throw "Terraform resource folders are missing from '$RepositoryMapPath': $($unmappedResourceDirectories -join ', ')."
}

function Add-ResourceInDependencyOrder {
    param(
        [Parameter(Mandatory)]
        [string] $ResourceType,

        [Parameter(Mandatory)]
        [hashtable] $Resources,

        [Parameter(Mandatory)]
        [hashtable] $VisitState,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[string]] $OrderedResources
    )

    if ($VisitState[$ResourceType] -eq 2) {
        return
    }
    if ($VisitState[$ResourceType] -eq 1) {
        throw "Terraform resource dependencies contain a cycle at '$ResourceType'."
    }

    $VisitState[$ResourceType] = 1
    $dependencies = @(
        $Resources[$ResourceType].dependencies |
            Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } |
            Sort-Object -Unique
    )
    foreach ($dependency in $dependencies) {
        $dependencyType = [string]$dependency
        if (-not $Resources.ContainsKey($dependencyType)) {
            throw "Terraform resource '$ResourceType' depends on unmapped resource '$dependencyType'."
        }
        Add-ResourceInDependencyOrder `
            -ResourceType $dependencyType `
            -Resources $Resources `
            -VisitState $VisitState `
            -OrderedResources $OrderedResources
    }

    $VisitState[$ResourceType] = 2
    $OrderedResources.Add($ResourceType)
}

$visitState = @{}
$resourceOrder = [System.Collections.Generic.List[string]]::new()
foreach ($resourceType in @($resourceByType.Keys | Sort-Object)) {
    Add-ResourceInDependencyOrder `
        -ResourceType $resourceType `
        -Resources $resourceByType `
        -VisitState $visitState `
        -OrderedResources $resourceOrder
}

$isDestroy = $PSCmdlet.ParameterSetName -eq 'Destroy'
if ($isDestroy) {
    $resourceOrder.Reverse()
}

function Test-DependencyStates {
    param(
        [Parameter(Mandatory)]
        [string] $ResourceType
    )

    $dependencies = @(
        $resourceByType[$ResourceType].dependencies |
            Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }
    )
    if ($dependencies.Count -gt 0 -and -not (Get-Command az -ErrorAction SilentlyContinue)) {
        throw 'Azure CLI is required to check Terraform dependency states during all-resource planning.'
    }

    foreach ($dependencyType in $dependencies) {
        $dependencyMetadataPath = Join-Path (Join-Path $terraformRootPath ([string]$dependencyType)) 'metadata.json'
        if (-not (Test-Path -LiteralPath $dependencyMetadataPath -PathType Leaf)) {
            throw "Dependency '$dependencyType' for '$ResourceType' has no metadata file at '$dependencyMetadataPath'."
        }
        try {
            $dependencyMetadata = Get-Content -LiteralPath $dependencyMetadataPath -Raw | ConvertFrom-Json -ErrorAction Stop
        }
        catch {
            throw "Unable to read dependency metadata '$dependencyMetadataPath': $($_.Exception.Message)"
        }
        $stateKey = "$Environment/$([string]$dependencyMetadata.name).tfstate"
        $stateOutput = @(& az storage blob exists `
            --account-name $StorageAccountName `
            --container-name $ContainerName `
            --name $stateKey `
            --auth-mode login `
            --query exists `
            --output tsv `
            --only-show-errors 2>&1)
        if ($LASTEXITCODE -ne 0) {
            throw "Unable to check Terraform dependency state '$stateKey': $($stateOutput -join [Environment]::NewLine)"
        }
        if (($stateOutput -join '').Trim() -cne 'true') {
            return $false
        }
    }

    return $true
}

foreach ($resourceType in $resourceOrder) {
    $deployArguments = @{
        TerraformDirectory = Join-Path $terraformRootPath $resourceType
        DeploymentMode = 'resource'
        Environment = $Environment
        ResourceType = $resourceType
        ResourceGroupName = $ResourceGroupName
        StorageAccountName = $StorageAccountName
        ContainerName = $ContainerName
        RepositoryMapPath = $RepositoryMapPath
        CatalogRootPath = $terraformRootPath
    }

    if ($PSCmdlet.ParameterSetName -eq 'Apply') {
        $deployArguments.Apply = $true
        if ($DestroyOnApplyFailure) {
            $deployArguments.DestroyOnApplyFailure = $true
        }
    }
    elseif ($isDestroy) {
        $deployArguments.Destroy = $true
    }
    elseif (@($resourceByType[$resourceType].dependencies).Count -gt 0 -and
        -not (Test-DependencyStates -ResourceType $resourceType)) {
        $deployArguments.SkipPlan = $true
        $deployArguments.SkipDependencyStateCheck = $true
        Write-Output "Terraform plan for '$resourceType' is deferred until its dependency state is deployed."
    }

    & (Join-Path $PSScriptRoot 'deploy-terraform-resource.ps1') @deployArguments
}

if ($isDestroy) {
    Write-Output "Destroyed all mapped Terraform resources in reverse dependency order for environment '$Environment'."
}
elseif ($PSCmdlet.ParameterSetName -eq 'Apply') {
    Write-Output "Applied all mapped Terraform resources in dependency order for environment '$Environment'."
}
else {
    Write-Output "Initialized, validated, and planned all eligible Terraform resources for environment '$Environment'."
}
