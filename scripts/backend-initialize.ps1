[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    [Parameter()]
    [string] $SubscriptionId,

    [Parameter(Mandatory)]
    [ValidatePattern('^[a-zA-Z0-9._()-]{1,90}$')]
    [string] $ResourceGroupName,

    [Parameter(Mandatory)]
    [ValidatePattern('^[a-z0-9]{3,24}$')]
    [string] $StorageAccountName,

    [Parameter(Mandatory)]
    [ValidatePattern('^[a-z0-9-]{3,63}$')]
    [string] $ContainerName,

    [Parameter(Mandatory)]
    [string] $TerraformRoot,

    [Parameter(Mandatory)]
    [ValidateSet('dev', 'stag', 'prod')]
    [string] $Environment,

    [string] $ResourceType,

    [Parameter()]
    [switch] $Force
)

$null = Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-Step {
    param([string] $Message)

    Write-Host "`n==> $Message" -ForegroundColor Cyan
}

function Invoke-Az {
    param([string[]] $Arguments)

    & az @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "Azure CLI command failed with exit code $LASTEXITCODE. Command: az $($Arguments -join ' ')"
    }
}

if ($ResourceGroupName -cne 'rg-tf-backend-platformcore') {
    throw "Terraform backend resource group must be 'rg-tf-backend-platformcore'."
}
if ($StorageAccountName -cne 'platformcorestgbackend') {
    throw "Terraform state storage account must be 'platformcorestgbackend'."
}
if ($ContainerName -cne 'tfstate') {
    throw "Terraform state container must be 'tfstate'."
}
if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw 'Azure CLI (az) is required to initialize the Terraform state backend.'
}

$tfvarsDirectories = if ([string]::IsNullOrWhiteSpace($ResourceType)) {
    Get-ChildItem -LiteralPath $TerraformRoot -Directory |
        ForEach-Object { Join-Path $_.FullName 'tfvars' }
}
else {
    @((Join-Path (Join-Path $TerraformRoot $ResourceType) 'tfvars'))
}

$locations = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
foreach ($tfvarsDirectory in $tfvarsDirectories) {
    $tfvarsPath = Join-Path $tfvarsDirectory "$Environment.tfvars"
    if (-not (Test-Path -LiteralPath $tfvarsPath -PathType Leaf)) {
        continue
    }

    $match = [regex]::Match(
        (Get-Content -LiteralPath $tfvarsPath -Raw),
        '(?m)^\s*location\s*=\s*"([^"]+)"\s*$'
    )
    if ($match.Success) {
        $null = $locations.Add($match.Groups[1].Value.Trim())
    }
}

if ($locations.Count -eq 0) {
    throw "No active location value was found in $Environment tfvars files under '$TerraformRoot'."
}
if ($locations.Count -gt 1) {
    throw "Inconsistent location values were found in $Environment tfvars files: $($locations -join ', ')."
}

$Location = $locations | Select-Object -First 1

Write-Step 'Validating Azure session'
$accountJson = az account show --query '{subscriptionId:id,name:name,user:user.name}' --output json --only-show-errors
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($accountJson)) {
    throw 'Unable to verify the authenticated Azure subscription.'
}
$account = $accountJson | ConvertFrom-Json
if ([string]::IsNullOrWhiteSpace($SubscriptionId)) {
    $SubscriptionId = [string]$account.subscriptionId
}
elseif ([string]$account.subscriptionId -cne $SubscriptionId) {
    throw "The Azure CLI session subscription '$($account.subscriptionId)' does not match '$SubscriptionId'."
}

Write-Host "Subscription : $($account.name) ($($account.subscriptionId))"
Write-Host "User         : $($account.user)"
Write-Host "Environment  : $Environment"
Write-Host "Location     : $Location"
Write-Host "Resource group: $ResourceGroupName"
Write-Host "Storage account: $StorageAccountName"
Write-Host "Container      : $ContainerName"

$target = "$ResourceGroupName / $StorageAccountName / $ContainerName"
if ($WhatIfPreference) {
    $null = $PSCmdlet.ShouldProcess(
        $target,
        "Initialize Terraform state backend in subscription $SubscriptionId"
    )
    return
}
$confirmed = $Force -or $PSCmdlet.ShouldProcess(
    $target,
    "Initialize Terraform state backend in subscription $SubscriptionId"
)
if (-not $confirmed) {
    Write-Warning 'Operation cancelled. No Azure resources were changed.'
    return
}

Write-Step 'Ensuring resource group'
Invoke-Az -Arguments @(
    'group', 'create',
    '--name', $ResourceGroupName,
    '--location', $Location,
    '--only-show-errors'
)

Write-Step 'Ensuring storage account'
Invoke-Az -Arguments @(
    'storage', 'account', 'create',
    '--name', $StorageAccountName,
    '--resource-group', $ResourceGroupName,
    '--location', $Location,
    '--sku', 'Standard_LRS',
    '--kind', 'StorageV2',
    '--min-tls-version', 'TLS1_2',
    '--allow-blob-public-access', 'false',
    '--https-only', 'true',
    '--only-show-errors'
)

Write-Step 'Ensuring state container'
Invoke-Az -Arguments @(
    'storage', 'container', 'create',
    '--name', $ContainerName,
    '--account-name', $StorageAccountName,
    '--auth-mode', 'login',
    '--only-show-errors'
)

Write-Step 'Applying storage safeguards'
Invoke-Az -Arguments @(
    'storage', 'account', 'blob-service-properties', 'update',
    '--account-name', $StorageAccountName,
    '--resource-group', $ResourceGroupName,
    '--enable-versioning', 'true',
    '--enable-delete-retention', 'true',
    '--delete-retention-days', '30',
    '--only-show-errors'
)

Write-Host "`nTerraform state backend '$StorageAccountName/$ContainerName' is ready." -ForegroundColor Green