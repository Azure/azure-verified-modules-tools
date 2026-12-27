#Requires -Version 7.4

[CmdletBinding()]
param([switch] $Execute)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot '..' '..' '..' 'src' 'Avm.Authoring' 'Private' 'Tests' 'AzureLocalEnvironmentLease.ps1')

if ($Execute) {
    if ($env:GITHUB_ACTIONS -cne 'true' -or [string]::IsNullOrEmpty($env:GITHUB_OUTPUT)) {
        throw [InvalidOperationException]::new('The Azure Local lock action must run inside GitHub Actions with GITHUB_OUTPUT.')
    }
    $result = Invoke-AzureLocalEnvironmentLease `
        -Operation $env:AVM_AZURE_LOCAL_OPERATION `
        -StorageAccountResourceId $env:AVM_AZURE_LOCAL_STORAGE_ACCOUNT_RESOURCE_ID `
        -FixtureResourceGroupId $env:AVM_AZURE_LOCAL_FIXTURE_RESOURCE_GROUP_ID `
        -ContainerName $env:AVM_AZURE_LOCAL_CONTAINER_NAME `
        -BlobName $env:AVM_AZURE_LOCAL_BLOB_NAME `
        -OwnerHash $env:AVM_AZURE_LOCAL_OWNER_HASH `
        -ExpectedGeneration $env:AVM_AZURE_LOCAL_EXPECTED_GENERATION `
        -Mode $env:AVM_AZURE_LOCAL_MODE `
        -RefreshGeneration (ConvertTo-AzureLocalBoolean -Name 'refresh-generation' -Value $env:AVM_AZURE_LOCAL_REFRESH_GENERATION) `
        -AllowUninitialized (ConvertTo-AzureLocalBoolean -Name 'allow-uninitialized' -Value $env:AVM_AZURE_LOCAL_ALLOW_UNINITIALIZED) `
        -CleanupConfirmed (ConvertTo-AzureLocalBoolean -Name 'cleanup-confirmed' -Value $env:AVM_AZURE_LOCAL_CLEANUP_CONFIRMED) `
        -ExpectedOwnerHash $env:AVM_AZURE_LOCAL_EXPECTED_OWNER_HASH `
        -OwnerInactiveConfirmed (ConvertTo-AzureLocalBoolean -Name 'owner-inactive-confirmed' -Value $env:AVM_AZURE_LOCAL_OWNER_INACTIVE_CONFIRMED) `
        -RecoveryReason $env:AVM_AZURE_LOCAL_RECOVERY_REASON
    foreach ($output in @(
            @{ Name = 'state'; Value = $result.State },
            @{ Name = 'acquired'; Value = $result.Acquired.ToString().ToLowerInvariant() },
            @{ Name = 'ownerHash'; Value = $result.OwnerHash },
            @{ Name = 'generation'; Value = $result.Generation },
            @{ Name = 'updatedAtUtc'; Value = $result.UpdatedAtUtc },
            @{ Name = 'fixtureExists'; Value = $result.FixtureExists.ToString().ToLowerInvariant() },
            @{ Name = 'fixtureGeneration'; Value = $result.FixtureGeneration }
        )) {
        "$($output.Name)=$($output.Value)" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8
    }
}
