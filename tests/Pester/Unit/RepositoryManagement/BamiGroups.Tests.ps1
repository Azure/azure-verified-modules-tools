BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    . (Join-Path $script:root 'repository-management' 'shared' 'TestTenant.ps1')
    . (Join-Path $script:root 'repository-management' 'repository-sync' 'scripts' 'lib' 'RepositoryConfig.ps1')
    . (Join-Path $script:root 'tests' 'fixtures' 'TestTenant.ps1')
    $script:config = Get-Content -Raw (Join-Path $script:root 'repository-management' 'repository-config' 'config.json') | ConvertFrom-Json
}

Describe 'Configured repository Entra memberships' {
    It 'keeps the original eight-field source and five-field Bicep projection without group-ID staging fields' {
        $source = Get-AvmBamiSettings -Values (New-AvmTestBamiSettings)
        $source.Count | Should -Be 8
        (Get-AvmBamiSettings -Values $source -BicepOnly).Count | Should -Be 5
        @($source.Keys | Where-Object { $_ -cmatch '(ENTRA_READERS|TEST_IDENTITY_OWNERS|FABRIC_ADMINS)_GROUP_ID' }).Count |
            Should -Be 0
    }

    It 'applies the two configured defaults and adds Fabric only to the requested repository' {
        $default = @($script:config.repositoryGroups | Where-Object name -CEQ 'default')[0]
        $default.entraGroups | Should -Be @('avm-test-entra-readers', 'avm-test-management-group-owners')
        $fabric = @($script:config.repositoryGroups | Where-Object name -CEQ 'fabric')
        $fabric.Count | Should -Be 1
        $fabric[0].repositories | Should -Be @('avm-ptn-unified-data-platform')
        $fabric[0].entraGroups | Should -Be @('avm-test-entra-fabric-admins')
        $selected = Resolve-RepositorySettings -repositoryConfig $script:config -repoId 'avm-ptn-unified-data-platform'
        $selected.EntraGroups | Should -Be @('avm-test-entra-readers', 'avm-test-management-group-owners', 'avm-test-entra-fabric-admins')
        $selected.TestTenant | Should -BeExactly 'bami'
        foreach ($repository in @('unlisted', 'avm-res-fabric-capacity', 'avm-ptn-example-repo')) {
            (Resolve-RepositorySettings -repositoryConfig $script:config -repoId $repository).EntraGroups |
                Should -Be $default.entraGroups
        }

    }

    Describe 'Azure Local repository-sync inputs' {
        BeforeAll {
            $subscription = '22222222-2222-4222-8222-222222222222'
            $digest = [Convert]::ToHexString(
                [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($subscription))
            ).ToLowerInvariant()
            $script:azureLocalLock = @{
                schemaVersion = 1
                storageAccountResourceId =
                    '/subscriptions/11111111-1111-4111-8111-111111111111/resourceGroups/rg-avm-ci-state/providers/Microsoft.Storage/storageAccounts/avmreceipts'
                containerName = 'avm-azure-local-locks'
                blobName = "avm-hci-$digest"
                fixtureResourceGroupId = "/subscriptions/$subscription/resourceGroups/rg-avm-ci-azure-local-control"
            } | ConvertTo-Json -Compress
        }

        It 'normalizes the exact verified lock contract and rejects retargeting' {
            $lock = ConvertFrom-AvmAzureLocalEnvironmentLock -Json $script:azureLocalLock
            $lock.schemaVersion | Should -Be 1
            $lock.blobName | Should -Match '^avm-hci-[0-9a-f]{64}$'
            {
                ConvertFrom-AvmAzureLocalEnvironmentLock -Json (
                    $script:azureLocalLock -replace 'avm-hci-', 'avm-other-'
                )
            } | Should -Throw '*validated version 1 JSON object*'
        }

        It 'requires explicit nonempty Azure Local identity groups' {
            $groups = @(ConvertFrom-AvmAzureLocalEntraGroups -Json '["avm-test-azure-local-lock-operators","Readers"]')
            ($groups -join ',') | Should -BeExactly 'avm-test-azure-local-lock-operators,Readers'
            { ConvertFrom-AvmAzureLocalEntraGroups -Json '[]' } | Should -Throw '*at least one*'
            { ConvertFrom-AvmAzureLocalEntraGroups -Json '"not-an-array"' } | Should -Throw '*JSON array*'
        }

        It 'validates module-owned Azure Local adapter bindings' {
            $adapter = ConvertFrom-AvmAzureLocalEnvironmentAdapter -Json `
                '{"schemaVersion":1,"terraformVariables":{"custom_location_id":"customLocationResourceId","kubernetes_version":"kubernetesVersion"}}'
            $adapter.schemaVersion | Should -Be 1
            $adapter.terraformVariables.custom_location_id | Should -BeExactly 'customLocationResourceId'
            {
                ConvertFrom-AvmAzureLocalEnvironmentAdapter -Json `
                    '{"schemaVersion":1,"terraformVariables":{"bad-name":"customLocationResourceId"}}'
            } | Should -Throw '*validated version 1 JSON object*'
            {
                ConvertFrom-AvmAzureLocalEnvironmentAdapter -Json `
                    '{"schemaVersion":1,"terraformVariables":{"custom_location_id":"unknownField"}}'
            } | Should -Throw '*validated version 1 JSON object*'
        }
    }

    It 'accumulates arbitrary names in ordered groups without replacing defaults or duplicating edges' {
        $config = [pscustomobject]@{ repositoryGroups = @(
            [pscustomobject]@{ name = 'late'; order = 20; repositories = @('example'); entraGroups = @('Extra testers', 'Readers') }
            [pscustomobject]@{ name = 'default'; order = -1; repositories = @('*'); entraGroups = @('Readers', 'Owners'); testTenant = 'bami' }
            [pscustomobject]@{ name = 'early'; order = 10; repositories = @('example'); entraGroups = @('Data engineering', 'Owners') }
            [pscustomobject]@{ name = 'last'; order = 20; repositories = @('example'); entraGroups = @('Last group') }
        ) }
        $selected = Resolve-RepositorySettings -repositoryConfig $config -repoId 'example'
        $selected.EntraGroups | Should -Be @('Readers', 'Owners', 'Data engineering', 'Extra testers', 'Last group')
        $selected.TestTenant | Should -BeExactly 'bami'
        (Resolve-RepositorySettings -repositoryConfig $config -repoId 'unmatched').EntraGroups |
            Should -Be @('Readers', 'Owners')
    }

    It 'allows empty and absent lists without inventing names or overriding inherited memberships' {
        $groups = @(
            @{ name = 'default'; repositories = @('*'); entraGroups = @('Readers') }
            @{ name = 'empty'; repositories = @('example'); entraGroups = @() }
            @{ name = 'absent'; repositories = @('example') }
        )
        Resolve-AvmRepositoryEntraGroups -Groups $groups -RepositoryId 'example' | Should -Be @('Readers')
        Resolve-AvmRepositoryEntraGroups -Groups @(@{ name = 'none'; repositories = @('*') }) -RepositoryId 'example' |
            Should -BeNullOrEmpty
    }

    It 'preserves exact display names, including spaces and quotes' {
        $names = @('Data engineering testers', 'A "quoted" name', 'Readers', 'Readers')
        $actual = ConvertTo-AvmEntraGroupNames -Names $names
        ($actual -is [string[]]) | Should -BeTrue
        $actual | Should -Be @('Data engineering testers', 'A "quoted" name', 'Readers')
    }

    It 'rejects invalid names or non-flat config lists even in an unmatched group' {
        foreach ($names in @($null, 'Readers', @{ bami = @('Readers') }, @(''), @(' Readers'), @("line`nbreak"), @(42), @($true))) {
            $groups = @(@{ name = 'invalid'; repositories = @('unmatched'); entraGroups = $names })
            { Resolve-AvmRepositoryEntraGroups -Groups $groups -RepositoryId 'example' } | Should -Throw
        }
        {
            Resolve-RepositorySettings -repositoryConfig ([pscustomobject]@{ repositoryGroups = @(
                    [pscustomobject]@{ name = 'invalid-mode'; repositories = @('example'); azureLocalEnvironment = 'unknown' }
                ) }) -repoId 'example'
        } | Should -Throw '*consumer, lifecycle, or migration*'
    }

    It 'binds only subscription vending to the complete bootstrap-owned identity evidence' {
        $settings = New-AvmTestBamiSettings
        $settings.TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_RESOURCE_ID =
            '/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-avm-managed-identities/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-avm-subscription-vending'
        $settings.TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_CLIENT_ID = '10000000-0000-4000-8000-000000000006'
        $settings.TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_PRINCIPAL_ID = '10000000-0000-4000-8000-000000000007'
        $settings.TEST_BAMI_SUBSCRIPTION_VENDING_MANAGEMENT_GROUP_ID = 'avm-subscription-vending'
        $settings.TEST_BAMI_SUBSCRIPTION_VENDING_BILLING_SCOPE =
            '/providers/Microsoft.Billing/billingAccounts/account/billingProfiles/profile/invoiceSections/section'

        $vending = Resolve-RepositorySettings -repositoryConfig $script:config -repoId 'avm-ptn-alz-sub-vending'
        $vending.ExistingIdentity.name | Should -BeExactly 'id-avm-subscription-vending'
        $vending.ExistingIdentity.resourceGroupName | Should -BeExactly 'rg-avm-managed-identities'
        $vending.ExistingIdentity.manageEntraGroups | Should -BeFalse
        $vending.EntraGroups | Should -Be @(
            'avm-test-entra-readers',
            'avm-test-management-group-owners',
            'avm-test-subscription-vending-owners',
            'avm-test-management-group-iam-admins'
        )

        $resolved = Resolve-AvmSubscriptionVendingIdentity -ExistingIdentity $vending.ExistingIdentity -Values $settings
        $resolved.resource_id | Should -BeExactly $settings.TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_RESOURCE_ID
        $resolved.management_group_id | Should -BeExactly 'avm-subscription-vending'
        $resolved.billing_scope | Should -BeExactly $settings.TEST_BAMI_SUBSCRIPTION_VENDING_BILLING_SCOPE

        (Resolve-RepositorySettings -repositoryConfig $script:config -repoId 'avm-ptn-example-repo').ExistingIdentity |
            Should -BeNullOrEmpty
        $settings.TEST_BAMI_SUBSCRIPTION_VENDING_BILLING_SCOPE = '/providers/Microsoft.Billing/billingAccounts/account'
        { Resolve-AvmSubscriptionVendingIdentity -ExistingIdentity $vending.ExistingIdentity -Values $settings } |
            Should -Throw '*invoice-section*'
    }
}
