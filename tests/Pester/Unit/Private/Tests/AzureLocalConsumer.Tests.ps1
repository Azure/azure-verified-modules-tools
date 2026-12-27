#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..' '..')).Path
    & (Join-Path $root 'tests' 'Pester' 'Import-AvmTestModule.ps1') `
        -SourceManifest (Join-Path $root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1')
    . (Join-Path $root 'tests' 'Pester' 'Helpers' 'BicepNativeWorkflow.ps1')
}

AfterAll { Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue }

Describe 'Azure Local verified consumer context' {
    BeforeEach {
        $script:consumer = New-NativeAzureLocalConsumerContext
        $script:saved = @{}
        foreach ($name in @('GITHUB_ACTIONS', 'GITHUB_REPOSITORY', 'GITHUB_RUN_ID')) {
            $script:saved[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        $env:GITHUB_ACTIONS = 'true'
        $env:GITHUB_REPOSITORY = 'Azure/bicep-registry-modules'
        $env:GITHUB_RUN_ID = '123'
    }
    AfterEach {
        foreach ($name in $script:saved.Keys) {
            [Environment]::SetEnvironmentVariable($name, $script:saved[$name])
        }
    }

    It 'rejects a context with a changed <Field> before verifying live ownership' -ForEach @(
        @{ Field = 'ownerHash'; Value = ('e' * 64) }
        @{ Field = 'testResourceGroupId'; Value = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/control' }
        @{ Field = 'generation'; Value = 'stale' }
        @{ Field = 'testPath'; Value = 'tests/e2e/../defaults/main.test.bicep' }
        @{ Field = 'schemaVersion'; Value = '1' }
        @{ Field = 'subscriptionId'; Value = '00000000-0000-0000-0000-000000000003' }
        @{ Field = 'imageVersionResourceId'; Value = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/image/providers/Microsoft.Compute/galleries/test/images/host/versions/latest' }
    ) {
        $script:consumer[$Field] = $Value
        InModuleScope Avm.Authoring -Parameters @{ C = $script:consumer } {
            param($C)
            Mock Assert-AzureLocalEnvironmentLease { throw 'Unexpected network access.' }
            { ConvertTo-AvmAzureLocalConsumerContext -Context $C } | Should -Throw
            Should -Invoke Assert-AzureLocalEnvironmentLease -Exactly 0
        }
    }

    It 'requires both live lease and fixture ownership, including every protected group (<Case>)' -ForEach @(
        @{ Case = 'valid' }
        @{ Case = 'lost-lease' }
        @{ Case = 'changed-fixture-owner' }
        @{ Case = 'changed-fixture-generation' }
        @{ Case = 'missing-protection' }
        @{ Case = 'different-run' }
    ) {
        InModuleScope Avm.Authoring -Parameters @{ C = $script:consumer; Case = $Case } {
            param($C, $Case)
            $script:leaseLost = $Case -ceq 'lost-lease'
            $script:tags = @{
                lifecycle = 'tenant-persistent'; 'avm-owner' = 'Azure/bicep-registry-modules'
                'avm-environment' = 'azure-local'; 'avm-tenant' = $C.tenantId
                'avm-subscription' = $C.subscriptionId; 'avm-contract' = $C.contractHash
                'avm-state' = 'InUse'; 'avm-active-owner' = $C.ownerHash
                'avm-generation' = $C.generation; 'avm-image-state' = 'Ready'
                'avm-owned-groups' = 'image;foundation'
                'avm-image-key' = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
                        [Text.Encoding]::UTF8.GetBytes($C.imageVersionResourceId.ToLowerInvariant())
                    )).ToLowerInvariant()
            }
            $protected = @(
                $C.fixtureResourceGroupId, $C.imageVersionResourceId
                "/subscriptions/$($C.subscriptionId)/resourceGroups/image"
                "/subscriptions/$($C.subscriptionId)/resourceGroups/foundation"
            )
            switch ($Case) {
                'changed-fixture-owner' { $script:tags['avm-active-owner'] = 'e' * 64 }
                'changed-fixture-generation' { $script:tags['avm-generation'] = 'e' * 32 }
                'missing-protection' { $protected = @($C.fixtureResourceGroupId, $C.imageVersionResourceId) }
                'different-run' { $env:GITHUB_RUN_ID = '124' }
            }
            Mock Assert-AzureLocalEnvironmentLease {
                if ($script:leaseLost) { throw [InvalidOperationException]::new('Lease lost.') }
            }
            Mock Invoke-AzureLocalJsonRead { $script:tags }
            if ($Case -ceq 'valid') {
                { Assert-AvmAzureLocalConsumer -Context $C -ProtectedResourceIds $protected } | Should -Not -Throw
                Should -Invoke Assert-AzureLocalEnvironmentLease -Exactly 1 -ParameterFilter {
                    $OwnerHash -ceq $C.ownerHash -and $ExpectedGeneration -ceq $C.generation
                }
            }
            else {
                { Assert-AvmAzureLocalConsumer -Context $C -ProtectedResourceIds $protected } | Should -Throw
            }
        }
    }

    It 'constrains cleanup to the exact disposable group rather than its name prefix' {
        InModuleScope Avm.Authoring -Parameters @{ C = $script:consumer } {
            param($C)
            $state = [ordered]@{
                subscriptionId = $C.subscriptionId; tenantId = $C.tenantId
                azureLocalConsumer = $C; case = @{ scope = 'sub' }
                ownedResourceGroups = @(); deployments = @(); protectedResourceIds = @($C.fixtureResourceGroupId)
                resources = @(@{ id = "$($C.testResourceGroupId)/providers/Microsoft.Storage/storageAccounts/test" })
            }
            { Assert-AvmAzureLocalCleanupBoundary -State $state } | Should -Not -Throw
            $state.resources = @(@{ id = "$($C.testResourceGroupId)-foreign/providers/Microsoft.Storage/storageAccounts/test" })
            { Assert-AvmAzureLocalCleanupBoundary -State $state } | Should -Throw '*outside the exact disposable group*'
        }
    }
}
