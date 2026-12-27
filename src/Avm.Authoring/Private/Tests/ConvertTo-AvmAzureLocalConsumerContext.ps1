function ConvertTo-AvmAzureLocalConsumerContext {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Context
    )

    $fields = @(
        'storageAccountResourceId', 'fixtureResourceGroupId', 'containerName', 'blobName',
        'subscriptionId', 'tenantId', 'ownerHash', 'generation', 'runIdentity',
        'modulePath', 'testPath', 'testResourceGroupId', 'imageVersionResourceId', 'contractHash'
    )
    if ($Context['schemaVersion'] -isnot [int] -and $Context['schemaVersion'] -isnot [long] -or
        $Context['schemaVersion'] -ne 1 -or
        @($Context.Keys | Where-Object { $_ -cnotin @('schemaVersion') + $fields }).Count -gt 0) {
        throw [AvmConfigurationException]::new('Unsupported Azure Local consumer context.')
    }
    $result = [ordered]@{ schemaVersion = 1 }
    foreach ($field in $fields) {
        if ($Context[$field] -isnot [string] -or [string]::IsNullOrWhiteSpace($Context[$field])) {
            throw [AvmConfigurationException]::new("Azure Local consumer context requires a string '$field'.")
        }
        $result[$field] = $Context[$field]
    }
    foreach ($field in @('subscriptionId', 'tenantId')) {
        $id = [guid]::Empty
        if (-not [guid]::TryParseExact($result[$field], 'D', [ref]$id) -or $id -eq [guid]::Empty) {
            throw [AvmConfigurationException]::new("Azure Local consumer context has an invalid '$field'.")
        }
        $result[$field] = $id.ToString('D')
    }
    $target = Get-AzureLocalLockTarget -StorageAccountResourceId $result.storageAccountResourceId `
        -FixtureResourceGroupId $result.fixtureResourceGroupId -ContainerName $result.containerName -BlobName $result.blobName
    if ($target.FixtureSubscriptionId -cne $result.subscriptionId -or
        $result.ownerHash -cnotmatch '\A[0-9a-f]{64}\z' -or
        $result.generation -cnotmatch '\A[0-9a-f]{32}\z' -or
        $result.contractHash -cnotmatch '\A[0-9a-f]{64}\z' -or
        $result.runIdentity -cnotmatch '\A[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\|[0-9]+\z' -or
        $result.modulePath -cnotmatch '\Aavm/(res|ptn|utl)/(?:[A-Za-z0-9_.-]+/)*[A-Za-z0-9_.-]+\z' -or
        $result.testPath -cnotmatch '\Atests/e2e/(?:[A-Za-z0-9_.-]+/)+main\.test\.bicep\z' -or
        @(($result.modulePath + '/' + $result.testPath).Split('/') | Where-Object { $_ -in @('.', '..') }).Count -gt 0) {
        throw [AvmConfigurationException]::new('Azure Local consumer identity, generation or case path is invalid.')
    }
    $owner = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
            [Text.Encoding]::UTF8.GetBytes("$($result.runIdentity)|$($result.modulePath)|$($result.testPath)")
        )).ToLowerInvariant()
    if ($owner -cne $result.ownerHash -or
        $result.testResourceGroupId -cne "/subscriptions/$($result.subscriptionId)/resourceGroups/dep-avm-hci-$($owner.Substring(0, 20))") {
        throw [AvmConfigurationException]::new('Azure Local consumer ownership does not match its run, case and disposable resource group.')
    }
    $image = ConvertTo-AvmBicepCleanupResource -ResourceIds @($result.imageVersionResourceId)
    if ($image.type -ine 'Microsoft.Compute/galleries/images/versions' -or
        $result.imageVersionResourceId.Split('/')[-1] -cnotmatch '\A\d+\.\d+\.\d+\z') {
        throw [AvmConfigurationException]::new('Azure Local consumers require an immutable gallery image-version resource ID.')
    }
    return $result
}
