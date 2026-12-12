[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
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

    [Parameter()]
    [switch] $Force
)

Set-StrictMode -Version Latest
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

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw 'Azure CLI (az) is required to clean up the Terraform state backend.'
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
Write-Host "Resource group: $ResourceGroupName"
Write-Host "Storage account: $StorageAccountName"
Write-Host "Container      : $ContainerName"

$null = az storage account show `
    --name $StorageAccountName `
    --resource-group $ResourceGroupName `
    --only-show-errors `
    2>$null
if ($LASTEXITCODE -eq 0) {
    $containerExists = az storage container exists `
        --name $ContainerName `
        --account-name $StorageAccountName `
        --auth-mode login `
        --only-show-errors `
        | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0) {
        throw "Unable to check Terraform state container '$ContainerName'."
    }

    $target = "$ResourceGroupName / $StorageAccountName / $ContainerName"
    if ($WhatIfPreference) {
        $null = $PSCmdlet.ShouldProcess(
            $target,
            "Delete Terraform state container and storage account in subscription $SubscriptionId"
        )
        return
    }
    $confirmed = $Force -or $PSCmdlet.ShouldProcess(
        $target,
        "Delete Terraform state container and storage account in subscription $SubscriptionId"
    )
    if (-not $confirmed) {
        Write-Warning 'Operation cancelled. No Azure resources were changed.'
        return
    }

    if ($containerExists.exists) {
        Write-Step "Deleting state container: $ContainerName"
        Invoke-Az -Arguments @(
            'storage', 'container', 'delete',
            '--name', $ContainerName,
            '--account-name', $StorageAccountName,
            '--auth-mode', 'login',
            '--only-show-errors'
        )
    }

    Write-Step "Deleting storage account: $StorageAccountName"
    Invoke-Az -Arguments @(
        'storage', 'account', 'delete',
        '--name', $StorageAccountName,
        '--resource-group', $ResourceGroupName,
        '--yes',
        '--only-show-errors'
    )
}
else {
    Write-Host "Terraform backend resources were not found. Nothing to delete." -ForegroundColor Yellow
    return
}

Write-Host "`nTerraform state backend '$StorageAccountName/$ContainerName' cleanup is complete." -ForegroundColor Green
