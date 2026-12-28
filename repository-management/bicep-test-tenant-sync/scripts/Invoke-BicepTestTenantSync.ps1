#Requires -Version 7.4

[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Plan')]
param(
    [ValidateNotNullOrEmpty()] [string] $ModuleClientIdPath,
    [ValidateNotNullOrEmpty()] [string] $IdentityMigrationPath,
    [Parameter(ParameterSetName = 'Plan')] [switch] $PlanOnly = $true,
    [Parameter(Mandatory, ParameterSetName = 'Apply')] [switch] $Apply
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

$repositoryRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..' '..'))
Import-Module (Join-Path $repositoryRoot 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force -ErrorAction Stop
. (Join-Path $repositoryRoot 'repository-management' 'shared' 'TestTenant.ps1')
. (Join-Path $repositoryRoot 'repository-management' 'repository-sync' 'scripts' 'lib' 'RetryHelpers.ps1')
. (Join-Path $PSScriptRoot 'lib' 'GitHubVariables.ps1')
. (Join-Path $PSScriptRoot 'lib' 'TestTenantSync.ps1')

$values = [ordered]@{
    TEST_BAMI_TENANT_ID = $env:TEST_BAMI_TENANT_ID
    TEST_BAMI_CONTROLLER_CLIENT_ID = $env:TEST_BAMI_CONTROLLER_CLIENT_ID
    TEST_BAMI_ADMIN_SUBSCRIPTION_ID = $env:TEST_BAMI_ADMIN_SUBSCRIPTION_ID
    TEST_BAMI_SUBSCRIPTION_IDS = $env:TEST_BAMI_SUBSCRIPTION_IDS
    TEST_BAMI_MANAGEMENT_GROUP_ID = $env:TEST_BAMI_MANAGEMENT_GROUP_ID
    TEST_BAMI_IDENTITY_RESOURCE_GROUP_NAME = $env:TEST_BAMI_IDENTITY_RESOURCE_GROUP_NAME
    TEST_BAMI_BICEP_CLIENT_ID = $env:TEST_BAMI_BICEP_CLIENT_ID
    TEST_BAMI_PERSISTENT_SUBSCRIPTION_ID = $env:TEST_BAMI_PERSISTENT_SUBSCRIPTION_ID
    TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_RESOURCE_ID = $env:TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_RESOURCE_ID
    TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_CLIENT_ID = $env:TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_CLIENT_ID
    TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_PRINCIPAL_ID = $env:TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_PRINCIPAL_ID
    TEST_BAMI_SUBSCRIPTION_VENDING_MANAGEMENT_GROUP_ID = $env:TEST_BAMI_SUBSCRIPTION_VENDING_MANAGEMENT_GROUP_ID
    TEST_BAMI_SUBSCRIPTION_VENDING_BILLING_SCOPE = $env:TEST_BAMI_SUBSCRIPTION_VENDING_BILLING_SCOPE
}
$options = if ($PSCmdlet.ParameterSetName -ceq 'Apply') { @{ Apply = $Apply } } else { @{ PlanOnly = $PlanOnly } }
if ($ModuleClientIdPath) {
    $options.ModuleClientIds = ConvertFrom-AvmTestTenantJson -Json (Get-Content -LiteralPath $ModuleClientIdPath -Raw -ErrorAction Stop)
}
if ($IdentityMigrationPath) {
    $options.IdentityMigration = ConvertFrom-AvmTestTenantJson -Json (Get-Content -LiteralPath $IdentityMigrationPath -Raw -ErrorAction Stop)
}
$configuration = ConvertFrom-AvmTestTenantJson -Json (
    Get-Content -LiteralPath (Join-Path $repositoryRoot 'repository-management' 'repository-config' 'config.json') -Raw -ErrorAction Stop
)
$options.BillingScopes = Resolve-AvmBicepSubscriptionVendingBillingScopes -Configuration $configuration -Values $values
$options.SubscriptionCleanupManagementGroups = Resolve-AvmBicepSubscriptionCleanupManagementGroups -Configuration $configuration -Values $values
$options.ExistingIdentityClientIds = Resolve-AvmBicepExistingIdentityClientIds -Configuration $configuration -Values $values
Invoke-AvmBicepTestTenantSync -Values $values @options | ConvertTo-Json -Depth 5
$global:LASTEXITCODE = 0
