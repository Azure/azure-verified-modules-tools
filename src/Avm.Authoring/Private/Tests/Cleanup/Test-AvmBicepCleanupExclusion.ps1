function Test-AvmBicepCleanupExclusion {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceId,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [AllowEmptyCollection()]
        [string[]] $ProtectedResourceIds = @()
    )

    foreach ($protectedId in $ProtectedResourceIds) {
        $candidate = $ResourceId.TrimEnd('/')
        $protected = $protectedId.TrimEnd('/')
        if ($candidate -ieq $protected -or
            $candidate.StartsWith("$protected/", [System.StringComparison]::OrdinalIgnoreCase) -or
            $protected.StartsWith("$candidate/", [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    $prefix = "/subscriptions/$SubscriptionId"
    if ($ResourceId -ieq "$prefix/resourceGroups/NetworkWatcherRG") {
        return $true
    }
    foreach ($type in @(
            'autoProvisioningSettings', 'deviceSecurityGroups', 'iotSecuritySolutions',
            'pricings', 'securityContacts', 'workspaceSettings'
        )) {
        if ($ResourceId.StartsWith(
                "$prefix/providers/Microsoft.Security/$type/",
                [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    return $false
}
