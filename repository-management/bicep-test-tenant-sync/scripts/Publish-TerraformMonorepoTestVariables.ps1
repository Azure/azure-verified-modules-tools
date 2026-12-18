#Requires -Version 7.4

[CmdletBinding(DefaultParameterSetName = 'Verify')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Verify')] [switch] $VerifyTarget,
    [Parameter(Mandatory, ParameterSetName = 'Publish')] [string] $MappingPath
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
$management = Join-Path $PSScriptRoot '..' '..'
Import-Module (Join-Path $management '..' 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -ErrorAction Stop
. (Join-Path $management 'shared' 'TestTenant.ps1')
. (Join-Path $management 'repository-sync' 'scripts' 'lib' 'RetryHelpers.ps1')
. (Join-Path $PSScriptRoot 'lib' 'ModuleConfig.ps1')
. (Join-Path $PSScriptRoot 'lib' 'TerraformTestVariables.ps1')

Assert-AvmTerraformMonorepoApplyContext
$settings = @{}
foreach ($variable in Get-ChildItem Env:TEST_BAMI_*) { $settings[$variable.Name] = $variable.Value }
if ($VerifyTarget) {
    $projection = Get-AvmTerraformMonorepoVariableProjection -Settings $settings
    Assert-AvmTerraformMonorepoVariableTarget `
        -TenantId $projection.ARM_TENANT_ID -SubscriptionIds $projection.TEST_SUBSCRIPTION_IDS
}
else {
    Publish-AvmTerraformMonorepoTestVariables -Settings $settings -ModuleClientIds ([IO.File]::ReadAllText($MappingPath))
}
