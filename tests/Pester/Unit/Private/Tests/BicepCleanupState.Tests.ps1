#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $moduleRoot = Join-Path $PSScriptRoot '..' '..' '..' '..' '..' 'src' 'Avm.Authoring'
    & (Join-Path $PSScriptRoot '..' '..' '..' 'Import-AvmTestModule.ps1') `
        -SourceManifest (Join-Path $moduleRoot 'Avm.Authoring.psd1')
    & (Get-Module Avm.Authoring) {
        function script:New-TestCleanupState {
            @{
                schemaVersion = 1
                runId = '00000000000000000000000000000010'
                tenantId = '00000000-0000-0000-0000-000000000002'
                subscriptionId = '00000000-0000-0000-0000-000000000001'
                environment = 'AzureCloud'
                status = 'Pending'
                deployments = @()
                ownedResourceGroups = @()
                resources = @()
            }
        }
        function script:New-TestCleanupResource {
            param(
                [string] $Id = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/test/providers/Microsoft.Storage/storageAccounts/account'
            )
            @{
                id = $Id
                type = (ConvertTo-AvmBicepCleanupResource -ResourceIds @($Id)).type
                removed = $false
                postProcessed = $false
                metadataCaptured = $false
                managedResourceGroupIds = @()
                originalSoftDeleteFeatureState = ''
            }
        }
        function script:Get-AzResourceGroup {
            [CmdletBinding()]
            param($Name)
            throw 'Unexpected Azure group lookup.'
        }
    }
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Bicep cleanup state validation' {
    It 'rejects an invalid root field: <Label>' -ForEach @(
        @{ Label = 'Boolean version'; Field = 'schemaVersion'; Value = $true }
        @{ Label = 'unknown version'; Field = 'schemaVersion'; Value = 2 }
        @{ Label = 'run ID'; Field = 'runId'; Value = '../run' }
        @{ Label = 'empty subscription'; Field = 'subscriptionId'; Value = '00000000-0000-0000-0000-000000000000' }
        @{ Label = 'malformed tenant'; Field = 'tenantId'; Value = 'not-a-guid' }
        @{ Label = 'missing cloud'; Field = 'environment'; Value = '' }
        @{ Label = 'status'; Field = 'status'; Value = 'Success' }
        @{ Label = 'scalar deployments'; Field = 'deployments'; Value = 'deployment' }
        @{ Label = 'scalar groups'; Field = 'ownedResourceGroups'; Value = @{} }
        @{ Label = 'missing resources'; Field = 'resources'; Value = $null }
    ) {
        InModuleScope Avm.Authoring -Parameters @{ Field = $Field; Value = $Value } {
            param($Field, $Value)
            $state = New-TestCleanupState
            $state[$Field] = $Value
            { ConvertTo-AvmBicepCleanupState -State $state } | Should -Throw
        }
    }

    It 'derives resource types from IDs and discards unapproved nested fields' {
        InModuleScope Avm.Authoring {
            $state = New-TestCleanupState
            $entry = New-TestCleanupResource
            $entry.type = 'Microsoft.Resources/resourceGroups'
            $entry.response = @{ password = 'not-for-state' }
            $state.resources = @($entry)
            $actual = ConvertTo-AvmBicepCleanupState -State $state
            $actual.resources[0].type | Should -BeExactly 'Microsoft.Storage/storageAccounts'
            $actual.resources[0].Contains('response') | Should -BeFalse
            $actual.resources[0].metadataCaptured | Should -BeFalse
        }
    }

    It 'round-trips protected cleanup targets and rejects invalid entries' {
        InModuleScope Avm.Authoring {
            $state = New-TestCleanupState
            $state.protectedResourceIds = @(
                '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/control'
                '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/images/providers/Microsoft.Compute/galleries/test/images/host/versions/1.0.0'
            )
            { ConvertTo-AvmBicepCleanupState -State $state } |
                Should -Throw '*Unsupported Bicep cleanup state version*'
            $state.schemaVersion = 3
            $actual = ConvertTo-AvmBicepCleanupState -State $state
            $actual.schemaVersion | Should -Be 3
            $actual.protectedResourceIds | Should -Be $state.protectedResourceIds
            $roundTrip = ConvertTo-AvmBicepCleanupState -State (
                $actual | ConvertTo-Json -Depth 10 | ConvertFrom-Json -AsHashtable)
            $roundTrip.protectedResourceIds | Should -Be $state.protectedResourceIds

            $state.protectedResourceIds += $state.protectedResourceIds[0].ToUpperInvariant()
            { ConvertTo-AvmBicepCleanupState -State $state } |
                Should -Throw '*distinct targets*'
            $state.protectedResourceIds = @(
                '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/foreign'
            )
            { ConvertTo-AvmBicepCleanupState -State $state } |
                Should -Throw '*recorded subscription*'
        }
    }

    It 'creates schema three state before a protected deployment starts' {
        $file = Join-Path $TestDrive 'protected-cleanup.json'
        InModuleScope Avm.Authoring -Parameters @{ File = $file } {
            param($File)
            $created = New-AvmBicepCleanupState -Path $File -Environment AzureCloud `
                -SubscriptionId '00000000-0000-0000-0000-000000000001' `
                -TenantId '00000000-0000-0000-0000-000000000002' `
                -ProtectedResourceIds @(
                    '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/control'
                ) -Confirm:$false
            $created.State.schemaVersion | Should -Be 3
            (Read-AvmBicepCleanupState -Path $File).protectedResourceIds |
                Should -Be @('/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/control')
        }
    }

    It 'rejects duplicate deployment IDs regardless of casing' {
        InModuleScope Avm.Authoring {
            $state = New-TestCleanupState
            $id = '/subscriptions/00000000-0000-0000-0000-000000000001/providers/Microsoft.Resources/deployments/attempt'
            $state.deployments = @(
                @{ id = $id; status = 'Attempted'; preflightRejected = $false }
                @{ id = $id.ToUpperInvariant(); status = 'Failed'; preflightRejected = $false }
            )
            { ConvertTo-AvmBicepCleanupState -State $state } | Should -Throw -ExpectedMessage '*distinct deployment*'
        }
    }

    It 'rejects non-deployment targets and non-Boolean rejection flags' {
        InModuleScope Avm.Authoring {
            $state = New-TestCleanupState
            $state.deployments = @(@{
                    id = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/test'
                    status = 'Succeeded'; preflightRejected = $false
                })
            { ConvertTo-AvmBicepCleanupState -State $state } | Should -Throw -ExpectedMessage '*deployment resources*'
            $state.deployments[0].preflightRejected = 'false'
            { ConvertTo-AvmBicepCleanupState -State $state } | Should -Throw -ExpectedMessage '*deployment record*'
        }
    }

    It 'rejects duplicate or invalid owned group records' {
        InModuleScope Avm.Authoring {
            $state = New-TestCleanupState
            $entry = @{
                id = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/test'
                runId = $state.runId
            }
            $state.ownedResourceGroups = @($entry, $entry)
            { ConvertTo-AvmBicepCleanupState -State $state } | Should -Throw -ExpectedMessage '*distinct resource groups*'
            $state.ownedResourceGroups = @($entry)
            $entry.id += '/providers/Microsoft.Storage/storageAccounts/account'
            { ConvertTo-AvmBicepCleanupState -State $state } | Should -Throw -ExpectedMessage '*resource groups*'
            $entry.runId = 'unverified'
            { ConvertTo-AvmBicepCleanupState -State $state } | Should -Throw -ExpectedMessage '*owned resource-group*'
        }
    }

    It 'rejects inconsistent resource completion: <Label>' -ForEach @(
        @{ Label = 'post without removal'; Removed = $false; PostProcessed = $true; MetadataCaptured = $true }
        @{ Label = 'removal without metadata'; Removed = $true; PostProcessed = $false; MetadataCaptured = $false }
        @{ Label = 'string Boolean'; Removed = 'false'; PostProcessed = $false; MetadataCaptured = $false }
    ) {
        InModuleScope Avm.Authoring -Parameters @{
            Removed = $Removed; PostProcessed = $PostProcessed; MetadataCaptured = $MetadataCaptured
        } {
            param($Removed, $PostProcessed, $MetadataCaptured)
            $state = New-TestCleanupState
            $resource = New-TestCleanupResource
            $resource.removed = $Removed
            $resource.postProcessed = $PostProcessed
            $resource.metadataCaptured = $MetadataCaptured
            $state.resources = @($resource)
            { ConvertTo-AvmBicepCleanupState -State $state } | Should -Throw -ExpectedMessage '*resource*'
        }
    }

    It 'rejects a complete outcome with unfinished resources' {
        InModuleScope Avm.Authoring {
            $state = New-TestCleanupState
            $state.resources = @(New-TestCleanupResource)
            $state.status = 'Complete'
            { ConvertTo-AvmBicepCleanupState -State $state } | Should -Throw -ExpectedMessage '*unfinished resources*'
            $state.resources[0].metadataCaptured = $true
            $state.resources[0].removed = $true
            $state.resources[0].postProcessed = $true
            (ConvertTo-AvmBicepCleanupState -State $state).status | Should -BeExactly 'Complete'
        }
    }

    It 'rejects foreign managed groups and unrelated recovery settings' {
        InModuleScope Avm.Authoring {
            $state = New-TestCleanupState
            $workspace = New-TestCleanupResource -Id '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/test/providers/Microsoft.Databricks/workspaces/workspace'
            $workspace.managedResourceGroupIds = @('/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/managed')
            $state.resources = @($workspace)
            { ConvertTo-AvmBicepCleanupState -State $state } | Should -Throw -ExpectedMessage '*Databricks managed group*'
            $workspace.managedResourceGroupIds = @()
            $workspace.originalSoftDeleteFeatureState = 'Enabled'
            { ConvertTo-AvmBicepCleanupState -State $state } | Should -Throw -ExpectedMessage '*recovery-vault setting*'
        }
    }
}

Describe 'Bicep cleanup deletion progress validation' {
    BeforeEach {
        InModuleScope Avm.Authoring {
            $script:state = New-TestCleanupState
            $script:state.status = 'CleanupPending'
            $script:state.deployments = @(@{
                    id = "/subscriptions/$($script:state.subscriptionId)/providers/Microsoft.Resources/deployments/avm-e2e-$($script:state.runId)-t1"
                    status = 'Failed'; preflightRejected = $false; recordDeletion = 'Pending'
                })
            $resource = New-TestCleanupResource
            $resource.removed = $true
            $resource.postProcessed = $true
            $resource.metadataCaptured = $true
            $script:state.resources = @($resource)
        }
    }

    It 'round-trips <Progress> without changing the version or persisting unrelated data' -ForEach @(
        @{ Progress = 'Pending' }, @{ Progress = 'Complete' }
    ) {
        InModuleScope Avm.Authoring -Parameters @{ Progress = $Progress } {
            param($Progress)
            $script:state.deployments[0].recordDeletion = $Progress
            $script:state.deployments[0].response = 'must-not-persist'
            if ($Progress -eq 'Complete') { $script:state.status = 'Complete' }
            $document = ConvertTo-AvmBicepCleanupState -State $script:state
            $roundTrip = ConvertTo-AvmBicepCleanupState -State (
                $document | ConvertTo-Json -Depth 10 | ConvertFrom-Json -AsHashtable)
            $roundTrip.schemaVersion | Should -Be 1
            $roundTrip.deployments[0].recordDeletion | Should -BeExactly $Progress
            $roundTrip.deployments[0].Contains('response') | Should -BeFalse
        }
    }

    It 'retains compatibility with version-one records without deletion progress' {
        InModuleScope Avm.Authoring {
            $script:state.deployments[0].Remove('recordDeletion')
            $actual = ConvertTo-AvmBicepCleanupState -State $script:state
            $actual.deployments[0].Contains('recordDeletion') | Should -BeFalse
        }
    }

    It 'rejects inconsistent deletion progress: <Mutation>' -ForEach @(
        @{ Mutation = 'unknown progress' }, @{ Mutation = 'array progress' }, @{ Mutation = 'succeeded deployment' }
        @{ Mutation = 'unknown deployment' }, @{ Mutation = 'unfinished resource' }, @{ Mutation = 'pending completion' }
        @{ Mutation = 'nested deployment' }
    ) {
        InModuleScope Avm.Authoring -Parameters @{ Mutation = $Mutation } {
            param($Mutation)
            switch ($Mutation) {
                'unknown progress' { $script:state.deployments[0].recordDeletion = 'Accepted' }
                'array progress' { $script:state.deployments[0].recordDeletion = @('Complete') }
                'succeeded deployment' { $script:state.deployments[0].status = 'Succeeded' }
                'unknown deployment' { $script:state.deployments[0].status = 'Unknown' }
                'unfinished resource' { $script:state.resources[0].postProcessed = $false }
                'pending completion' { $script:state.status = 'Complete' }
                'nested deployment' {
                    $script:state.case = @{
                        path = 'tests/e2e/defaults/main.test.bicep'; scope = 'sub'; resourceGroupName = ''
                        managementGroupId = ''; metadataLocation = 'westus'; sourceHash = 'a' * 64; completionStarted = $false
                    }
                    $script:state.deployments[0].id = "/subscriptions/$($script:state.subscriptionId)/resourceGroups/nested/providers/Microsoft.Resources/deployments/child"
                }
            }
            { ConvertTo-AvmBicepCleanupState -State $script:state } | Should -Throw
        }
    }
}

Describe 'Bicep cleanup metadata capture' {
    BeforeEach {
        InModuleScope Avm.Authoring {
            Mock Invoke-AvmBicepCleanupLookup { throw 'Unexpected Azure lookup.' }
            Mock Get-AzResourceGroup { throw 'Unexpected Azure group listing.' }
        }
    }

    It 'retains the actual Databricks managed group before workspace removal' {
        InModuleScope Avm.Authoring {
            $resource = New-TestCleanupResource -Id '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/test/providers/Microsoft.Databricks/workspaces/workspace'
            $managed = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/custom-managed'
            Mock Invoke-AvmBicepCleanupLookup {
                @{ Properties = @{ managedResourceGroupId = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/custom-managed' } }
            }
            Initialize-AvmBicepCleanupResource -Resource $resource
            $resource.metadataCaptured | Should -BeTrue
            $resource.managedResourceGroupIds | Should -Be @($managed)
            Should -Invoke Invoke-AvmBicepCleanupLookup -Exactly 1 -ParameterFilter {
                $Command -eq 'Get-AzResource' -and $Parameters.ExpandProperties -eq $true -and
                $Parameters.ResourceId -like '*/Microsoft.Databricks/workspaces/workspace'
            }
            Should -Invoke Get-AzResourceGroup -Exactly 0
        }
    }

    It 'recovers managed groups only from exact workspace ownership after removal' {
        InModuleScope Avm.Authoring {
            $resource = New-TestCleanupResource -Id '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/test/providers/Microsoft.Databricks/workspaces/workspace'
            $script:workspaceId = $resource.id
            Mock Invoke-AvmBicepCleanupLookup { $null }
            Mock Get-AzResourceGroup {
                @{ ResourceId = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/custom-managed'; ManagedBy = $script:workspaceId }
                @{ ResourceId = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-test-managed'; ManagedBy = "$script:workspaceId-other" }
            }
            Initialize-AvmBicepCleanupResource -Resource $resource
            $resource.managedResourceGroupIds.Count | Should -Be 1
            $resource.managedResourceGroupIds[0] | Should -BeLike '*/custom-managed'
            $resource.metadataCaptured | Should -BeTrue
        }
    }

    It 'does not acknowledge a missing or foreign Databricks managed group: <Label>' -ForEach @(
        @{ Label = 'missing ID'; Id = $null }
        @{ Label = 'another subscription'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/managed' }
        @{ Label = 'not a group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/test/providers/Microsoft.Storage/storageAccounts/account' }
    ) {
        InModuleScope Avm.Authoring -Parameters @{ Id = $Id } {
            param($Id)
            $resource = New-TestCleanupResource -Id '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/test/providers/Microsoft.Databricks/workspaces/workspace'
            $script:managedId = $Id
            Mock Invoke-AvmBicepCleanupLookup { @{ Properties = @{ managedResourceGroupId = $script:managedId } } }
            { Initialize-AvmBicepCleanupResource -Resource $resource } | Should -Throw -ExpectedMessage '*managed resource-group ID*'
            $resource.metadataCaptured | Should -BeFalse
        }
    }

    It 'retains the original vault setting with case-insensitive child IDs' {
        InModuleScope Avm.Authoring {
            $resource = New-TestCleanupResource -Id '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/test/providers/Microsoft.RecoveryServices/vaults/vault/BACKUPFABRICS/Azure/protectionContainers/container/protectedItems/item'
            Mock Invoke-AvmBicepCleanupLookup { @{ SoftDeleteFeatureState = 'Enabled' } }
            Initialize-AvmBicepCleanupResource -Resource $resource
            $resource.originalSoftDeleteFeatureState | Should -BeExactly 'Enabled'
            $resource.metadataCaptured | Should -BeTrue
            Should -Invoke Invoke-AvmBicepCleanupLookup -Exactly 1 -ParameterFilter {
                $Command -eq 'Get-AzRecoveryServicesVaultProperty' -and
                $Parameters.VaultId -ceq '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/test/providers/Microsoft.RecoveryServices/vaults/vault'
            }
            Initialize-AvmBicepCleanupResource -Resource $resource
            Should -Invoke Invoke-AvmBicepCleanupLookup -Exactly 1
        }
    }

    It 'leaves metadata pending if the vault setting is unavailable or unrecognized' {
        InModuleScope Avm.Authoring {
            $resource = New-TestCleanupResource -Id '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/test/providers/Microsoft.RecoveryServices/vaults/vault/backupFabrics/Azure/protectionContainers/container/protectedItems/item'
            Mock Invoke-AvmBicepCleanupLookup { @{ SoftDeleteFeatureState = 'unrecognized' } }
            { Initialize-AvmBicepCleanupResource -Resource $resource } | Should -Throw -ExpectedMessage '*soft-delete setting*'
            $resource.metadataCaptured | Should -BeFalse
            Mock Invoke-AvmBicepCleanupLookup { throw 'Access denied' }
            { Initialize-AvmBicepCleanupResource -Resource $resource } | Should -Throw -ExpectedMessage '*Access denied*'
            $resource.metadataCaptured | Should -BeFalse
        }
    }

    It 'acknowledges an already absent vault without fabricating its setting' {
        InModuleScope Avm.Authoring {
            $resource = New-TestCleanupResource -Id '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/test/providers/Microsoft.RecoveryServices/vaults/vault/backupFabrics/Azure/protectionContainers/container/protectedItems/item'
            Mock Invoke-AvmBicepCleanupLookup { $null }
            Initialize-AvmBicepCleanupResource -Resource $resource
            $resource.metadataCaptured | Should -BeTrue
            $resource.originalSoftDeleteFeatureState | Should -BeExactly ''
        }
    }
}

Describe 'Bicep cleanup dependency preflight' {
    BeforeEach {
        InModuleScope Avm.Authoring {
            Mock Get-AvmBicepAzureRequirement {
                [pscustomobject]@{
                    Name = 'Az.Accounts'; MinimumVersion = '5.3.4'
                    Commands = @{ 'Get-AzContext' = @() }
                }
            }
            Mock Import-Module { throw 'Unexpected module import.' }
            Mock Get-Command { throw 'Unexpected command lookup.' }
            Mock Resolve-AvmTool { throw 'Unexpected on-demand resolution.' }
        }
    }

    It 'rejects an older loaded version before attempting imports' {
        InModuleScope Avm.Authoring {
            Mock Get-Module {
                param($ListAvailable)
                if ($ListAvailable) {
                    [pscustomobject]@{ Name = 'Az.Accounts'; Version = [version]'5.3.4'; Path = 'accounts.psd1' }
                }
                else {
                    [pscustomobject]@{ Name = 'Az.Accounts'; Version = [version]'4.0.0'; Path = 'old-accounts.psd1' }
                }
            }
            { Assert-AvmBicepAzureDependency } | Should -Throw -ExpectedMessage '*fresh PowerShell session*'
            Should -Invoke Import-Module -Exactly 0
            Should -Invoke Get-Command -Exactly 0
        }
    }

    It 'does not autoload a command from a wrong module or old version: <Label>' -ForEach @(
        @{ Label = 'wrong module'; Module = 'Unrelated'; Version = '5.3.4' }
        @{ Label = 'older command'; Module = 'Az.Accounts'; Version = '4.0.0' }
    ) {
        InModuleScope Avm.Authoring -Parameters @{ Module = $Module; Version = $Version } {
            param($Module, $Version)
            $script:commandModule = $Module
            $script:commandVersion = [version]$Version
            Mock Get-Module {
                param($ListAvailable)
                if ($ListAvailable) {
                    [pscustomobject]@{ Name = 'Az.Accounts'; Version = [version]'5.3.4'; Path = 'accounts.psd1' }
                }
            }
            Mock Import-Module {}
            Mock Get-Command {
                [pscustomobject]@{ ModuleName = $script:commandModule; Version = $script:commandVersion; Parameters = @{} }
            }
            { Assert-AvmBicepAzureDependency } | Should -Throw -ExpectedMessage '*not supplied by the required*'
        }
    }

    It 'imports the newest eligible Accounts path into global scope' {
        InModuleScope Avm.Authoring {
            Mock Get-Module {
                param($ListAvailable)
                if ($ListAvailable) {
                    [pscustomobject]@{ Name = 'Az.Accounts'; Version = [version]'4.0.0'; Path = 'old.psd1' }
                    [pscustomobject]@{ Name = 'Az.Accounts'; Version = [version]'5.3.4'; Path = 'floor.psd1' }
                    [pscustomobject]@{ Name = 'Az.Accounts'; Version = [version]'5.4.0'; Path = 'newest.psd1' }
                }
            }
            Mock Import-Module {}
            Mock Get-Command {
                [pscustomobject]@{ ModuleName = 'Az.Accounts'; Version = [version]'5.4.0'; Parameters = @{} }
            }
            Assert-AvmBicepAzureDependency
            Should -Invoke Import-Module -Exactly 1 -ParameterFilter { $Name -ceq 'newest.psd1' -and $Global }
        }
    }

    It 'preserves an eligible loaded Accounts version from the authenticated session' {
        InModuleScope Avm.Authoring {
            Mock Get-Module {
                param($ListAvailable)
                if ($ListAvailable) {
                    [pscustomobject]@{ Name = 'Az.Accounts'; Version = [version]'5.4.0'; Path = 'newest.psd1' }
                }
                else {
                    [pscustomobject]@{ Name = 'Az.Accounts'; Version = [version]'5.3.4'; Path = 'loaded.psd1' }
                }
            }
            Mock Import-Module {}
            Mock Get-Command {
                [pscustomobject]@{ ModuleName = 'Az.Accounts'; Version = [version]'5.3.4'; Parameters = @{} }
            }
            Assert-AvmBicepAzureDependency
            Should -Invoke Import-Module -Exactly 1 -ParameterFilter {
                $Name -ceq 'loaded.psd1' -and $Global
            }
            Should -Invoke Resolve-AvmTool -Exactly 0
        }
    }

    It 'resolves a missing module from the verified pin before importing dependencies' {
        InModuleScope Avm.Authoring {
            Mock Get-Module {}
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'Az.Accounts'; Version = [version]'5.3.4'; Path = 'resolved-accounts.psd1'
                }
            }
            Mock Import-Module {}
            Mock Get-Command {
                [pscustomobject]@{ ModuleName = 'Az.Accounts'; Version = [version]'5.3.4'; Parameters = @{} }
            }
            Assert-AvmBicepAzureDependency
            Should -Invoke Resolve-AvmTool -Exactly 1 -ParameterFilter { $Name -ceq 'Az.Accounts' }
            Should -Invoke Import-Module -Exactly 1 -ParameterFilter {
                $Name -ceq 'resolved-accounts.psd1' -and $Global
            }
        }
    }

    It 'keeps other dependency imports local to the module' {
        InModuleScope Avm.Authoring {
            Mock Get-AvmBicepAzureRequirement {
                [pscustomobject]@{
                    Name = 'Az.Resources'; MinimumVersion = '9.0.3'
                    Commands = @{ 'Get-AzResource' = @() }
                }
            }
            Mock Get-Module {
                param($ListAvailable)
                if ($ListAvailable) {
                    [pscustomobject]@{ Name = 'Az.Resources'; Version = [version]'9.0.3'; Path = 'resources.psd1' }
                }
            }
            Mock Import-Module {}
            Mock Get-Command {
                [pscustomobject]@{ ModuleName = 'Az.Resources'; Version = [version]'9.0.3'; Parameters = @{} }
            }
            Assert-AvmBicepAzureDependency
            Should -Invoke Import-Module -Exactly 1 -ParameterFilter { $Name -ceq 'resources.psd1' -and -not $Global }
        }
    }
}

Describe 'Bicep cleanup native requirements' {
    It 'resolves a missing Subscription module alongside installed dependencies' {
        InModuleScope Avm.Authoring {
            Mock Get-AvmBicepAzureRequirement {
                [pscustomobject]@{
                    Name = 'Az.Accounts'; MinimumVersion = '5.3.4'
                    Commands = @{ 'Get-AzContext' = @() }
                }
                [pscustomobject]@{
                    Name = 'Az.Subscription'; MinimumVersion = '0.12.0'
                    Commands = @{ 'Disable-AzSubscription' = @() }
                }
            }
            Mock Get-Module {
                param($Name, $ListAvailable)
                if ($ListAvailable -and $Name -ne 'Az.Subscription') {
                    [pscustomobject]@{ Name = $Name; Version = [version]'5.3.4'; Path = "$Name.psd1" }
                }
            }
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'Az.Subscription'; Version = [version]'0.12.0'; Path = 'subscription.psd1'
                }
            }
            Mock Import-Module {}
            Mock Get-Command {
                $module = if ($Name -ceq 'Get-AzContext') { 'Az.Accounts' } else { 'Az.Subscription' }
                $version = if ($module -ceq 'Az.Accounts') { [version]'5.3.4' } else { [version]'0.12.0' }
                [pscustomobject]@{ ModuleName = $module; Version = $version; Parameters = @{} }
            }
            Assert-AvmBicepAzureDependency
            Should -Invoke Get-Module -Exactly 1 -ParameterFilter { $Name -eq 'Az.Subscription' -and $ListAvailable }
            Should -Invoke Resolve-AvmTool -Exactly 1 -ParameterFilter { $Name -eq 'Az.Subscription' }
            Should -Invoke Import-Module -Exactly 2
        }
    }
}

Describe 'Bicep cleanup workflow exclusions' {
    It 'retains selected-subscription <Suffix> without excluding another subscription' -ForEach @(
        @{ Suffix = 'resourceGroups/NetworkWatcherRG' }
        @{ Suffix = 'providers/Microsoft.Security/autoProvisioningSettings/default' }
        @{ Suffix = 'providers/Microsoft.Security/deviceSecurityGroups/default' }
        @{ Suffix = 'providers/Microsoft.Security/iotSecuritySolutions/default' }
        @{ Suffix = 'providers/Microsoft.Security/pricings/default' }
        @{ Suffix = 'providers/Microsoft.Security/securityContacts/default' }
        @{ Suffix = 'providers/Microsoft.Security/workspaceSettings/default' }
    ) {
        InModuleScope Avm.Authoring -Parameters @{ Suffix = $Suffix } {
            param($Suffix)
            $subscription = '00000000-0000-0000-0000-000000000001'
            $target = "/subscriptions/$subscription/$Suffix"
            Test-AvmBicepCleanupExclusion -ResourceId $target.ToUpperInvariant() -SubscriptionId $subscription |
                Should -BeTrue
            Test-AvmBicepCleanupExclusion -ResourceId $target -SubscriptionId '00000000-0000-0000-0000-000000000003' |
                Should -BeFalse
        }
    }

    It 'does not match names or provider types that merely start with an exclusion' {
        InModuleScope Avm.Authoring {
            $subscription = '00000000-0000-0000-0000-000000000001'
            Test-AvmBicepCleanupExclusion -SubscriptionId $subscription `
                -ResourceId "/subscriptions/$subscription/resourceGroups/NetworkWatcherRG-module" |
                Should -BeFalse
            Test-AvmBicepCleanupExclusion -SubscriptionId $subscription `
                -ResourceId "/subscriptions/$subscription/providers/Microsoft.Security/pricingsOther/default" |
                Should -BeFalse
        }
    }

    It 'protects an exact resource, its children, and its ancestors' {
        InModuleScope Avm.Authoring {
            $subscription = '00000000-0000-0000-0000-000000000001'
            $group = "/subscriptions/$subscription/resourceGroups/control"
            $resource = "$group/providers/Microsoft.Storage/storageAccounts/state"
            $child = "$resource/blobServices/default"
            foreach ($candidate in @(
                    "/subscriptions/$subscription/resourceGroups/control"
                    $resource
                    $child
                )) {
                Test-AvmBicepCleanupExclusion -SubscriptionId $subscription -ResourceId $candidate `
                    -ProtectedResourceIds @($resource) | Should -BeTrue
            }
            Test-AvmBicepCleanupExclusion -SubscriptionId $subscription `
                -ResourceId "/subscriptions/$subscription/resourceGroups/other" `
                -ProtectedResourceIds @($resource) | Should -BeFalse
        }
    }
}
