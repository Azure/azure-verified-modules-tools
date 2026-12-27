function Assert-AvmAzureLocalConsumer {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Context,
        [Parameter(Mandatory)] [string[]] $ProtectedResourceIds
    )

    $consumer = ConvertTo-AvmAzureLocalConsumerContext -Context $Context
    if ($env:GITHUB_ACTIONS -cne 'true' -or
        $consumer.runIdentity -cne "$($env:GITHUB_REPOSITORY)|$($env:GITHUB_RUN_ID)") {
        throw [AvmConfigurationException]::new('Azure Local consumer execution requires the owning GitHub Actions run.')
    }
    Assert-AzureLocalEnvironmentLease -StorageAccountResourceId $consumer.storageAccountResourceId `
        -FixtureResourceGroupId $consumer.fixtureResourceGroupId -ContainerName $consumer.containerName `
        -BlobName $consumer.blobName -OwnerHash $consumer.ownerHash -ExpectedGeneration $consumer.generation
    $tags = Invoke-AzureLocalJsonRead -ProcessInvoker ${function:Invoke-AzureLocalProcess} -Arguments @(
        'group', 'show', '--name', $consumer.fixtureResourceGroupId.Split('/')[-1],
        '--subscription', $consumer.subscriptionId, '--query', 'tags', '--output', 'json', '--only-show-errors'
    ) -Description 'Azure Local consumer ownership verification'
    $expected = @{
        lifecycle          = 'tenant-persistent'
        'avm-owner'        = 'Azure/bicep-registry-modules'
        'avm-environment'  = 'azure-local'
        'avm-tenant'       = $consumer.tenantId
        'avm-subscription' = $consumer.subscriptionId
        'avm-contract'     = $consumer.contractHash
        'avm-state'        = 'InUse'
        'avm-active-owner' = $consumer.ownerHash
        'avm-generation'   = $consumer.generation
        'avm-image-state'  = 'Ready'
        'avm-image-key'    = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
                [Text.Encoding]::UTF8.GetBytes($consumer.imageVersionResourceId.ToLowerInvariant())
            )).ToLowerInvariant()
    }
    if ($tags -isnot [System.Collections.IDictionary] -or
        @($expected.Keys | Where-Object { $tags[$_] -cne $expected[$_] }).Count -gt 0 -or
        $tags['avm-owned-groups'] -isnot [string] -or [string]::IsNullOrWhiteSpace($tags['avm-owned-groups'])) {
        throw [AvmConfigurationException]::new('Azure Local fixture ownership or prepared-environment identity changed.')
    }
    $required = @($consumer.fixtureResourceGroupId, $consumer.imageVersionResourceId)
    foreach ($name in $tags['avm-owned-groups'].Split(';')) {
        if ($name -cnotmatch '\A[A-Za-z0-9_().-]{1,90}\z' -or $name.EndsWith('.')) {
            throw [AvmConfigurationException]::new('Azure Local fixture ownership contains an invalid resource-group name.')
        }
        $required += "/subscriptions/$($consumer.subscriptionId)/resourceGroups/$name"
    }
    if (@($required | Where-Object { $_ -inotin $ProtectedResourceIds }).Count -gt 0 -or
        $consumer.testResourceGroupId -iin $required -or $consumer.testResourceGroupId -iin $ProtectedResourceIds) {
        throw [AvmConfigurationException]::new('Azure Local cleanup must protect every fixture resource and exclude the disposable group from protection.')
    }
}
