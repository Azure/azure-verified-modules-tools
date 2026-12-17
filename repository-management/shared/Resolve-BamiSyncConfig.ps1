#Requires -Version 7.4

[CmdletBinding()]
param([switch] $ExportArmEnvironment)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

$repositoryRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..'))
Import-Module (Join-Path $repositoryRoot 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force -ErrorAction Stop
. (Join-Path $PSScriptRoot 'BamiSyncSettings.ps1')

foreach ($name in @('AVM_BAMI_AVM_VARIABLE_TOKEN', 'AVM_BAMI_BICEP_VARIABLE_TOKEN', 'GITHUB_ENV')) {
    if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) {
        throw [System.InvalidOperationException]::new("$name is required to resolve BAMI sync configuration.")
    }
}
$settings = Get-AvmBamiSyncSettingsFromGitHub `
    -AvmToken $env:AVM_BAMI_AVM_VARIABLE_TOKEN `
    -BicepToken $env:AVM_BAMI_BICEP_VARIABLE_TOKEN

foreach ($name in $settings.Keys) {
    "$name=$($settings[$name])" | Add-Content -LiteralPath $env:GITHUB_ENV -Encoding utf8NoBOM
}
if ($ExportArmEnvironment) {
    @(
        "ARM_CLIENT_ID=$($settings.TEST_BAMI_CONTROLLER_CLIENT_ID)"
        "ARM_TENANT_ID=$($settings.TEST_BAMI_TENANT_ID)"
        "ARM_SUBSCRIPTION_ID=$($settings.TEST_BAMI_ADMIN_SUBSCRIPTION_ID)"
    ) | Add-Content -LiteralPath $env:GITHUB_ENV -Encoding utf8NoBOM
}
if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_OUTPUT)) {
    @(
        "tenant-id=$($settings.TEST_BAMI_TENANT_ID)"
        "subscription-id=$($settings.TEST_BAMI_ADMIN_SUBSCRIPTION_ID)"
        "client-id=$($settings.TEST_BAMI_CONTROLLER_CLIENT_ID)"
    ) | Add-Content -LiteralPath $env:GITHUB_OUTPUT -Encoding utf8NoBOM
}
