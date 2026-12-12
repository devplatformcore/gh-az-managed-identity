[CmdletBinding()]
param(
    [string] $ResourceRoot = (Join-Path (Join-Path $PSScriptRoot '..') 'terraform'),

    [string] $RepositoryMapPath = (Join-Path (Join-Path $PSScriptRoot '..') 'repository-map.json')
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
if (-not $repositoryMap.resources) {
    throw "Repository map '$RepositoryMapPath' must define resources."
}

$repositoryRoot = Split-Path -Parent (Resolve-Path -LiteralPath $RepositoryMapPath).Path
if ([IO.Path]::IsPathRooted($ResourceRoot)) {
    $resourceRootPath = (Resolve-Path -LiteralPath $ResourceRoot).Path
}
else {
    $resourceRootPath = (Resolve-Path -LiteralPath (Join-Path $repositoryRoot $ResourceRoot)).Path
}
$moduleEntries = @{}
$resourceEntries = @($repositoryMap.resources | Sort-Object resourceType)
foreach ($resource in $resourceEntries) {
    $resourceType = [string]$resource.resourceType
    if ($resourceType -cnotmatch '^[a-z0-9][a-z0-9-]*$') {
        throw "Resource type '$resourceType' cannot be used in the common Terraform root."
    }

    $sourcePath = [string]$resource.sourcePath
    if ([string]::IsNullOrWhiteSpace($sourcePath)) {
        $sourcePath = "terraform/$resourceType"
    }
    if ($sourcePath -cne "terraform/$resourceType") {
        throw "Resource '$resourceType' must use sourcePath 'terraform/$resourceType'."
    }
    $resourcePath = Join-Path $resourceRootPath $resourceType
    if (Test-Path -LiteralPath (Join-Path $resourcePath 'modules') -PathType Container) {
        throw "Resource '$resourceType' must not contain a modules folder; common modules belong under 'terraform/modules/$resourceType'."
    }
    $modulePath = Join-Path (Join-Path $resourceRootPath 'modules') $resourceType
    if (-not (Test-Path -LiteralPath (Join-Path $modulePath 'main.tf') -PathType Leaf) -or
        -not (Test-Path -LiteralPath (Join-Path $modulePath 'variables.tf') -PathType Leaf) -or
        -not (Test-Path -LiteralPath (Join-Path $modulePath 'outputs.tf') -PathType Leaf)) {
        throw "Resource '$resourceType' must provide terraform/modules/$resourceType/{main.tf,variables.tf,outputs.tf} for common-root composition."
    }
    $moduleVariables = Get-Content -LiteralPath (Join-Path $modulePath 'variables.tf') -Raw
    if ($moduleVariables -notmatch '(?m)^\s*variable\s+"inputs"\s*\{' -or
        $moduleVariables -notmatch '(?m)^\s*variable\s+"dependencies"\s*\{') {
        throw "Resource '$resourceType' common module must declare inputs and dependencies variables."
    }
    $moduleOutputs = Get-Content -LiteralPath (Join-Path $modulePath 'outputs.tf') -Raw
    if ($moduleOutputs -notmatch '(?m)^\s*output\s+"result"\s*\{') {
        throw "Resource '$resourceType' common module must expose an output named result."
    }

    $identifier = "resource_$($resourceType.Replace('-', '_'))"
    if ($moduleEntries.ContainsKey($resourceType)) {
        throw "Repository map contains duplicate resource type '$resourceType'."
    }
    $moduleEntries[$resourceType] = $identifier
}

$hcl = [System.Collections.Generic.List[string]]::new()
foreach ($resource in $resourceEntries) {
    $resourceType = [string]$resource.resourceType
    $identifier = $moduleEntries[$resourceType]
    $dependencies = @($resource.dependencies | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    foreach ($dependency in $dependencies) {
        if (-not $moduleEntries.ContainsKey([string]$dependency)) {
            throw "Resource '$resourceType' depends on unmapped resource '$dependency'."
        }
        if ([string]$dependency -ceq $resourceType) {
            throw "Resource '$resourceType' cannot depend on itself."
        }
    }

    $hcl.Add("module `"$identifier`" {")
    $hcl.Add("  source = `"./modules/$resourceType`"")
    $hcl.Add('')
    $hcl.Add("  inputs = merge(var.resource_inputs[`"$resourceType`"], {")
    $hcl.Add('    resource_group_name = azurerm_resource_group.common.name')
    $hcl.Add('    location            = azurerm_resource_group.common.location')
    $hcl.Add('    tags                = var.tags')
    $hcl.Add('  })')
    if ($dependencies.Count -eq 0) {
        $hcl.Add('  dependencies = {}')
    }
    else {
        $hcl.Add('  dependencies = {')
        foreach ($dependency in $dependencies) {
            $hcl.Add("    `"$dependency`" = module.$($moduleEntries[[string]$dependency]).result")
        }
        $hcl.Add('  }')
        $dependencyModules = @($dependencies | ForEach-Object { "module.$($moduleEntries[[string]$_])" })
        $hcl.Add("  depends_on = [$($dependencyModules -join ', ')]")
    }
    $hcl.Add('}')
    $hcl.Add('')
}

$hcl.Add('output "resource_outputs" {')
$hcl.Add('  value = {')
foreach ($resource in $resourceEntries) {
    $resourceType = [string]$resource.resourceType
    $hcl.Add("    `"$resourceType`" = module.$($moduleEntries[$resourceType]).result")
}
$hcl.Add('  }')
$hcl.Add('}')

$generatedPath = Join-Path $resourceRootPath 'common-resources.generated.tf'
$content = ($hcl -join [Environment]::NewLine) + [Environment]::NewLine
$changed = $true
if (Test-Path -LiteralPath $generatedPath -PathType Leaf) {
    $existingContent = Get-Content -LiteralPath $generatedPath -Raw
    if ($existingContent -ceq $content) {
        $changed = $false
    }
}
if ($changed) {
    Set-Content -LiteralPath $generatedPath -Value $content -Encoding utf8 -NoNewline
}

[pscustomobject]@{
    changed = $changed
    path    = [IO.Path]::GetRelativePath($repositoryRoot, $generatedPath).Replace('\', '/')
} | ConvertTo-Json -Compress
