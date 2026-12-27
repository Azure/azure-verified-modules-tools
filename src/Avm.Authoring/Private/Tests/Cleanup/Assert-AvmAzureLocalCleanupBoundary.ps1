function Assert-AvmAzureLocalCleanupBoundary {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [System.Collections.IDictionary] $State
    )

    $consumer = ConvertTo-AvmAzureLocalConsumerContext -Context $State['azureLocalConsumer']
    if ($consumer.subscriptionId -ine $State['subscriptionId'] -or $consumer.tenantId -ine $State['tenantId'] -or
        -not $State.Contains('case') -or $State['case']['scope'] -cne 'sub' -or
        $State['ownedResourceGroups'].Count -ne 0) {
        throw [AvmConfigurationException]::new('Azure Local cleanup requires the recorded subscription-scoped consumer case.')
    }
    foreach ($deployment in $State['deployments']) {
        $id = [string]$deployment['id']
        $prefix = "/subscriptions/$($consumer.subscriptionId)/providers/Microsoft.Resources/deployments/"
        if (-not $id.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -or
            $id.Substring($prefix.Length).Contains('/')) {
            throw [AvmConfigurationException]::new('Azure Local cleanup contains an unexpected root deployment.')
        }
    }
    foreach ($resource in $State['resources']) {
        $id = [string]$resource['id']
        $protected = Test-AvmBicepCleanupExclusion -ResourceId $id -SubscriptionId $State['subscriptionId'] `
            -ProtectedResourceIds $State['protectedResourceIds']
        if (-not $protected -and $id -ine $consumer.testResourceGroupId -and
            -not $id.StartsWith($consumer.testResourceGroupId + '/', [StringComparison]::OrdinalIgnoreCase)) {
            throw [AvmConfigurationException]::new('Azure Local cleanup contains a resource outside the exact disposable group.')
        }
    }
}
