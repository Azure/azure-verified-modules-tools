#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    & (Join-Path $PSScriptRoot '..' 'Import-AvmTestModule.ps1') `
        -SourceManifest (Join-Path $repoRoot 'src' 'Avm.Authoring' 'Avm.Authoring.psd1')
    . (Join-Path $PSScriptRoot '..' 'Helpers' 'BicepNativeWorkflow.ps1')
}
AfterAll { Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue }

Describe 'Component: Bicep native workflow CI and parameter inputs' -Tag Component {
    BeforeEach {
        $script:fixture = New-NativeBicepWorkflowFixture -TestRoot $TestDrive
        $script:options = Get-NativeBicepWorkflowOptions -Fixture $script:fixture
        $script:environment = @{}
        foreach ($name in @('AVM_CI_VARIABLES', 'AVM_CI_SECRETS', 'CI_KEY_VAULT_NAME',
                'TOKEN_NAMEPREFIX', 'localToken_workflowExample', 'VALIDATE_SUBSCRIPTION_ID',
                'VALIDATE_TENANT_ID', 'VALIDATE_SUBSCRIPTION_IDS', 'TEST_SUBSCRIPTION_IDS')) {
            $script:environment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
            [Environment]::SetEnvironmentVariable($name, [NullString]::Value, 'Process')
        }
    }
    AfterEach {
        foreach ($name in $script:environment.psbase.Keys) {
            $value = $script:environment[$name]
            if ($null -eq $value) { $value = [NullString]::Value }
            [Environment]::SetEnvironmentVariable($name, $value, 'Process')
        }
        Remove-NativeBicepWorkflowFixture -Fixture $script:fixture
    }

    It 'ignores ambient CI inputs unless explicitly enabled and never echoes malformed secret JSON' {
        $env:AVM_CI_SECRETS = 'invalid-do-not-echo-secret'
        (Invoke-AvmTestE2e @script:options).Status | Should -Be 'pass'
        $script:fixture.Calls.Clear()
        $failure = $null
        try { Invoke-AvmTestE2e @script:options -UseCiInputs } catch { $failure = $_ }
        $failure | Should -Not -BeNullOrEmpty
        $failure.Exception.Message | Should -Match 'AVM_CI_SECRETS must contain a JSON object'
        $failure.Exception.Message | Should -Not -Match 'do-not-echo-secret'
        $script:fixture.Calls.Count | Should -Be 0
    }

    It 'merges typed secret winners, literal CI names, secure values, keys and count without persisting values' {
        $script:fixture.Parameters['keys'] = @{ type = 'array' }
        $script:fixture.Parameters['count'] = @{ type = 'int' }
        $script:fixture.Parameters['is_enabled'] = @{ type = 'bool' }
        $script:fixture.Parameters['secretValue'] = @{ type = 'secureString' }
        $script:fixture.Parameters['settings'] = @{ '$ref' = '#/definitions/settings' }
        $script:fixture.Definitions['settings'] = @{ type = 'object' }
        $env:AVM_CI_VARIABLES = @{
            CI_COUNT = 'invalid-unused-integer'; CI_KEYS = '["one"]'
            CI__is_enabled = 'false'; CI_SETTINGS = '{"keys":["#_subscriptionId_#"],"region":"#_resourceLocation_#"}'
        } | ConvertTo-Json -Compress
        $env:AVM_CI_SECRETS = @{ CI_COUNT = '0'; CI_SECRET_VALUE = 'do-not-persist-secret' } | ConvertTo-Json -Compress
        $result = Invoke-AvmTestE2e @script:options -UseCiInputs
        $result.Status | Should -Be 'pass'
        foreach ($inputRecord in $script:fixture.NativeInputs) {
            ($inputRecord.Parameters['keys'] -is [object[]]) | Should -BeTrue
            $inputRecord.Parameters['keys'].Count | Should -Be 1
            $inputRecord.Parameters['keys'][0] | Should -BeExactly 'one'
            $inputRecord.Parameters['count'] | Should -Be 0
            $inputRecord.Parameters['is_enabled'] | Should -BeFalse
            $inputRecord.Parameters['secretValue'] | Should -BeOfType ([Security.SecureString])
            $inputRecord.Parameters['settings']['keys'][0] | Should -Be $script:options.SubscriptionId
            $inputRecord.Parameters['settings']['region'] | Should -Be 'eastus'
        }
        (Get-Content -LiteralPath $script:fixture.StatePath -Raw) |
            Should -Not -Match 'do-not-persist-secret|invalid-unused-integer|secretValue|settings'
        ($result | ConvertTo-Json -Depth 20) | Should -Not -Match 'do-not-persist-secret'
    }

    It 'selects explicit parameters before trying to convert unused CI values' {
        $script:fixture.Parameters['count'] = @{ type = 'int' }
        $env:AVM_CI_VARIABLES = '{"CI_COUNT":"invalid-unused-integer"}'
        $script:options.Parameters = @{ count = 0 }
        (Invoke-AvmTestE2e @script:options -UseCiInputs).Status | Should -Be 'pass'
        $script:fixture.NativeInputs[-1].Parameters['count'] | Should -Be 0
    }

    It 'preserves file vault references separately from ordinary objects containing reference keys' {
        $script:fixture.Parameters['password'] = @{ type = 'secureString' }
        $script:fixture.Parameters['settings'] = @{ type = 'object' }
        $script:fixture.Parameters['count'] = @{ type = 'int' }
        $path = Join-Path $script:fixture.Root 'parameters.json'
        $json = @{
            parameters = @{
                password = @{ reference = @{
                        keyVault = @{ id = '/subscriptions/#_subscriptionId_#/resourceGroups/test/providers/Microsoft.KeyVault/vaults/source' }
                        secretName = 'test-password'
                    } }
                settings = @{ value = @{ reference = 'literal-object-member'; keys = @(); nested = @(, @('#_resourceLocation_#')) } }
                count = @{ value = 0 }
            }
        } | ConvertTo-Json -Depth 20
        [IO.File]::WriteAllText($path, $json)
        $before = [IO.File]::ReadAllBytes($path)
        $env:AVM_CI_VARIABLES = '{"CI_COUNT":"invalid-unused-integer","CI_SETTINGS":"invalid-unused-object"}'
        $script:options.ParameterFile = $path
        (Invoke-AvmTestE2e @script:options -UseCiInputs).Status | Should -Be 'pass'
        $parameters = $script:fixture.NativeInputs[-1].Parameters
        $parameters['password'] | Should -BeOfType ([hashtable])
        $parameters['password']['reference']['keyVault']['id'] |
            Should -Be "/subscriptions/$($script:options.SubscriptionId)/resourceGroups/test/providers/Microsoft.KeyVault/vaults/source"
        $parameters['settings'] | Should -BeOfType ([Collections.Specialized.OrderedDictionary])
        $parameters['settings']['reference'] | Should -BeExactly 'literal-object-member'
        ($parameters['settings']['keys'] -is [object[]]) | Should -BeTrue
        $parameters['settings']['keys'].Count | Should -Be 0
        ($parameters['settings']['nested'][0] -is [object[]]) | Should -BeTrue
        $parameters['settings']['nested'][0][0] | Should -Be 'eastus'
        [IO.File]::ReadAllBytes($path) | Should -Be $before
    }

    It 'uses CI tokens in temporary templates and nested parameters without rewriting source' {
        $env:TOKEN_NAMEPREFIX = 'workflow-prefix'
        $env:localToken_workflowExample = 'from-local-token'
        $script:options.Parameters = @{
            nested = @{ keys = @('#_workflowExample_#'); name = '#_namePrefix_#'; region = '#_resourceLocation_#' }
        }
        (Invoke-AvmTestE2e @script:options -UseCiInputs).Status | Should -Be 'pass'
        $inputRecord = $script:fixture.NativeInputs[-1]
        ($inputRecord.Content | ConvertFrom-Json).resources[0].name | Should -BeExactly 'workflow-prefix'
        $inputRecord.Parameters['nested']['keys'][0] | Should -BeExactly 'from-local-token'
        $inputRecord.Parameters['nested']['name'] | Should -BeExactly 'workflow-prefix'
        $inputRecord.Parameters['nested']['region'] | Should -BeExactly 'eastus'
        (Get-Content -LiteralPath (Join-Path $script:fixture.Directory 'main.test.bicep') -Raw) |
            Should -Match '#_namePrefix_#'
    }

    It 'chooses an eligible unpinned group region and uses it consistently for the group and deployment' {
        $script:options.Remove('ResourceLocation')
        (Invoke-AvmTestE2e @script:options).Status | Should -Be 'pass'
        @($script:fixture.GroupLocations) | Should -Be @('eastus')
        $script:fixture.GroupAbsenceChecks | Should -BeGreaterThan 0
        @($script:fixture.NativeInputs | ForEach-Object { $_.Parameters['resourceLocation'] } |
            Select-Object -Unique) | Should -Be @('eastus')
    }

    It 'rejects conflicting location pins before creating a group or submitting a deployment' {
        $script:options.Parameters = @{ resourceLocation = 'centralus' }
        $result = Invoke-AvmTestE2e @script:options
        $result.Status | Should -Be 'fail'
        ($result.Issues.Message -join ' ') | Should -Match 'Conflicting resource locations'
        $script:fixture.Calls | Should -Not -Contain 'group-create'
        $script:fixture.Calls | Should -Not -Contain 'create'
    }

    It 'uses explicit identity instead of an ambient CI pool' {
        $env:VALIDATE_SUBSCRIPTION_ID = '00000000-0000-0000-0000-000000000003'
        $env:VALIDATE_TENANT_ID = '00000000-0000-0000-0000-000000000004'
        $env:TEST_SUBSCRIPTION_IDS = '[{"id":"00000000-0000-0000-0000-000000000005","name":"ambient"}]'
        (Invoke-AvmTestE2e @script:options -UseCiInputs).Status | Should -Be 'pass'
        @($script:fixture.NativeInputs | ForEach-Object SubscriptionId | Select-Object -Unique) |
            Should -Be @($script:options.SubscriptionId)
    }

    It 'balances multiple cases over the opted-in subscription pool and retains one state file per case' {
        foreach ($name in @('second', 'third', 'fourth')) {
            $directory = Join-Path $script:fixture.Root 'tests' 'e2e' $name
            $null = New-Item -ItemType Directory -Path $directory
            Set-Content -LiteralPath (Join-Path $directory 'main.test.bicep') -Value 'param name string'
        }
        $script:fixture.StatePath = ''
        $script:options.Remove('CleanupStatePath')
        $script:options.Remove('SubscriptionId')
        $script:options.Remove('TenantId')
        $env:VALIDATE_TENANT_ID = '00000000-0000-0000-0000-000000000002'
        $env:TEST_SUBSCRIPTION_IDS = '[{"id":"00000000-0000-0000-0000-000000000003","name":"second"},{"id":"00000000-0000-0000-0000-000000000001","name":"first"}]'
        $result = Invoke-AvmTestE2e @script:options -UseCiInputs -SubscriptionSelectionSeed 42
        $result.Status | Should -Be 'pass'
        $result.CleanupStatePaths.Count | Should -Be 4
        $selected = @($script:fixture.NativeInputs | Where-Object Operation -EQ 'Create' | Group-Object SubscriptionId)
        $selected.Count | Should -Be 2
        @($selected | ForEach-Object Count | Sort-Object -Unique) | Should -Be @(2)
        foreach ($path in $result.CleanupStatePaths) {
            (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).status | Should -Be 'Complete'
        }
    }

    It 'rejects a whitespace-only subscription pool before tool or Azure activity' {
        { Invoke-AvmTestE2e @script:options -TestSubscriptionIds ' ' } | Should -Throw -ExpectedMessage '*subscription pool*'
        $script:fixture.Calls.Count | Should -Be 0
    }

    It 'uses the canonical variable bundle and only General entries ahead of legacy pool aliases' {
        $script:options.Remove('SubscriptionId')
        $script:options.Remove('TenantId')
        $pool = @(
            @{ id = '00000000-0000-0000-0000-000000000001'; name = 'reserved'; tag = 'Azure Local' }
            @{ id = '00000000-0000-0000-0000-000000000003'; name = 'ordinary'; tag = 'General' }
        )
        $env:AVM_CI_VARIABLES = @{
            VALIDATE_SUBSCRIPTION_IDS = (ConvertTo-Json -InputObject $pool -Compress)
            VALIDATE_TENANT_ID = '00000000-0000-0000-0000-000000000002'
            TEST_SUBSCRIPTION_IDS = 'invalid-unused-legacy-pool'
        } | ConvertTo-Json -Compress
        $env:AVM_CI_SECRETS = '{"VALIDATE_SUBSCRIPTION_IDS":"invalid-unused-secret-pool","VALIDATE_TENANT_ID":"unused-old-tenant"}'
        $env:TEST_SUBSCRIPTION_IDS = 'invalid-unused-environment-pool'
        (Invoke-AvmTestE2e @script:options -UseCiInputs).Status | Should -Be 'pass'
        @($script:fixture.NativeInputs | ForEach-Object SubscriptionId | Select-Object -Unique) |
            Should -Be @('00000000-0000-0000-0000-000000000003')
    }

    It 'rejects an entirely reserved canonical pool without using the legacy singleton' {
        $script:options.Remove('SubscriptionId')
        $env:VALIDATE_SUBSCRIPTION_IDS = '[{"id":"00000000-0000-0000-0000-000000000001","name":"reserved","tag":"Azure Local"}]'
        $env:VALIDATE_SUBSCRIPTION_ID = '00000000-0000-0000-0000-000000000001'
        { Invoke-AvmTestE2e @script:options -UseCiInputs } | Should -Throw "*no 'General'*"
        $script:fixture.Calls.Count | Should -Be 0
    }
}

Describe 'Component: Bicep native reserved execution boundary' -Tag Component {
    BeforeEach {
        $script:registry = Join-Path $TestDrive ('registry-' + [guid]::NewGuid().ToString('N'))
        $parent = Join-Path $script:registry 'avm' 'res' 'test'
        $null = New-Item -ItemType Directory -Path $parent -Force
        [IO.File]::WriteAllText((Join-Path $script:registry 'bicepconfig.json'), '{}')
        $script:fixture = New-NativeBicepWorkflowFixture -TestRoot $parent
        $script:options = Get-NativeBicepWorkflowOptions -Fixture $script:fixture
        $script:modulePath = 'avm/res/test/' + (Split-Path -Leaf $script:fixture.Root)
        $script:mapPath = Join-Path $script:registry '.reserved-test-subscriptions.json'
        [IO.File]::WriteAllText($script:mapPath, '{}')
    }

    Describe 'Component: Bicep native CI management-group target' -Tag Component {
        BeforeEach {
            $script:fixture = New-NativeBicepWorkflowFixture -TestRoot $TestDrive
            $script:fixture.Schema = 'managementGroupDeploymentTemplate'
            $script:options = Get-NativeBicepWorkflowOptions -Fixture $script:fixture
            $script:environment = @{}
            foreach ($name in @('AVM_CI_VARIABLES', 'AVM_CI_SECRETS', 'VALIDATE_MANAGEMENT_GROUP_ID', 'ARM_MGMTGROUP_ID')) {
                $script:environment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
                [Environment]::SetEnvironmentVariable($name, [NullString]::Value, 'Process')
            }
        }
        AfterEach {
            foreach ($name in $script:environment.Keys) {
                $value = if ($null -eq $script:environment[$name]) { [NullString]::Value } else { $script:environment[$name] }
                [Environment]::SetEnvironmentVariable($name, $value, 'Process')
            }
            Remove-NativeBicepWorkflowFixture -Fixture $script:fixture
        }

        It 'uses the opted-in canonical variable target ahead of aliases, secrets and environment' {
            $env:AVM_CI_VARIABLES = '{"VALIDATE_MANAGEMENT_GROUP_ID":"ci-target","ARM_MGMTGROUP_ID":"legacy-variable"}'
            $env:AVM_CI_SECRETS = '{"VALIDATE_MANAGEMENT_GROUP_ID":"secret-target"}'
            $env:VALIDATE_MANAGEMENT_GROUP_ID = 'environment-target'

            (Invoke-AvmTestE2e @script:options -UseCiInputs).Status | Should -Be 'pass'

            $state = Get-Content -LiteralPath $script:fixture.StatePath -Raw | ConvertFrom-Json
            $state.case.managementGroupId | Should -BeExactly 'ci-target'
            $state.deployments[0].id | Should -BeLike '/providers/Microsoft.Management/managementGroups/ci-target/providers/Microsoft.Resources/deployments/*'
        }

        It 'uses an opted-in <Source> legacy target without duplicating alias resolution' -ForEach @(
            @{ Source = 'variable' }
            @{ Source = 'environment' }
        ) {
            if ($Source -eq 'variable') {
                $env:AVM_CI_VARIABLES = '{"ARM_MGMTGROUP_ID":"legacy-target"}'
                $env:AVM_CI_SECRETS = '{"VALIDATE_MANAGEMENT_GROUP_ID":"secret-target"}'
            }
            else { $env:ARM_MGMTGROUP_ID = 'legacy-target' }

            (Invoke-AvmTestE2e @script:options -UseCiInputs).Status | Should -Be 'pass'
            (Get-Content -LiteralPath $script:fixture.StatePath -Raw | ConvertFrom-Json).case.managementGroupId |
                Should -BeExactly 'legacy-target'
        }

        It 'retains a valid explicit target instead of a different invalid CI target' {
            $script:options.ManagementGroupId = 'explicit-target'
            $env:AVM_CI_VARIABLES = '{"VALIDATE_MANAGEMENT_GROUP_ID":"invalid/ci/target"}'

            (Invoke-AvmTestE2e @script:options -UseCiInputs).Status | Should -Be 'pass'
            (Get-Content -LiteralPath $script:fixture.StatePath -Raw | ConvertFrom-Json).case.managementGroupId |
                Should -BeExactly 'explicit-target'
        }

        It 'does not replace an invalid explicit target with valid CI: <Target>' -ForEach @(
            @{ Target = 'invalid/explicit' }
            @{ Target = '../group' }
            @{ Target = ' ' }
            @{ Target = '' }
        ) {
            $script:options.ManagementGroupId = $Target
            $env:AVM_CI_VARIABLES = '{"VALIDATE_MANAGEMENT_GROUP_ID":"ci-target"}'

            { Invoke-AvmTestE2e @script:options -UseCiInputs } | Should -Throw
            InModuleScope Avm.Authoring { Should -Invoke Invoke-AvmBicepAzureContext -Exactly 0 }
            $script:fixture.NativeInputs.Count | Should -Be 0
            Test-Path -LiteralPath $script:fixture.StatePath | Should -BeFalse
        }

        It 'rejects <Case> before authenticated execution or deployment' -ForEach @(
            @{ Case = 'a CI target without opt-in'; Json = '{"VALIDATE_MANAGEMENT_GROUP_ID":"ci-target"}'; Enabled = $false }
            @{ Case = 'a missing opted-in target'; Json = '{}'; Enabled = $true }
            @{ Case = 'an invalid opted-in target'; Json = '{"VALIDATE_MANAGEMENT_GROUP_ID":"invalid/ci"}'; Enabled = $true }
            @{ Case = 'a nonstring opted-in target'; Json = '{"VALIDATE_MANAGEMENT_GROUP_ID":42}'; Enabled = $true }
        ) {
            $env:AVM_CI_VARIABLES = $Json

            { Invoke-AvmTestE2e @script:options -UseCiInputs:$Enabled } | Should -Throw
            InModuleScope Avm.Authoring { Should -Invoke Invoke-AvmBicepAzureContext -Exactly 0 }
            $script:fixture.NativeInputs.Count | Should -Be 0
            Test-Path -LiteralPath $script:fixture.StatePath | Should -BeFalse
        }

        It 'does not require a management-group target for <Scope> scope' -ForEach @(
            @{ Scope = 'subscription'; Schema = 'subscriptionDeploymentTemplate' }
            @{ Scope = 'tenant'; Schema = 'tenantDeploymentTemplate' }
        ) {
            $script:fixture.Schema = $Schema
            $env:AVM_CI_VARIABLES = '{}'

            (Invoke-AvmTestE2e @script:options -UseCiInputs).Status | Should -Be 'pass'
            (Get-Content -LiteralPath $script:fixture.StatePath -Raw | ConvertFrom-Json).case.managementGroupId |
                Should -BeNullOrEmpty
        }
    }
    AfterEach { Remove-NativeBicepWorkflowFixture -Fixture $script:fixture }

    It 'rejects a reserved <Phase> before compilation, features, preparation or deployment' -ForEach @(
        @{ Phase = 'All' }
        @{ Phase = 'Deploy' }
    ) {
        [IO.File]::WriteAllText($script:mapPath, (ConvertTo-Json -InputObject @{ $script:modulePath = 'Azure Local' } -Compress))
        { Invoke-AvmTestE2e @script:options -Phase $Phase } |
            Should -Throw '*verified whole-lifecycle lease context is required*No registry fallback is invoked*'
        $script:fixture.Calls | Should -HaveCount 0
        InModuleScope Avm.Authoring {
            Should -Invoke Resolve-AvmTool -Exactly 0
            Should -Invoke Assert-AvmBicepAzureDependency -Exactly 0
        }
    }

    It 'requires the exact root reservation map even for an ordinary registry module' {
        Remove-Item -LiteralPath $script:mapPath -Force
        { Invoke-AvmTestE2e @script:options } | Should -Throw '*root .reserved-test-subscriptions.json*'
        $script:fixture.Calls | Should -HaveCount 0
    }

    It 'permits a separately invoked unmapped child rather than inheriting its parent reservation' {
        [IO.File]::WriteAllText($script:mapPath, (ConvertTo-Json -InputObject @{ $script:modulePath = 'Azure Local' } -Compress))
        $child = Join-Path $script:fixture.Root 'child'
        $directory = Join-Path $child 'tests' 'e2e' 'defaults'
        $null = New-Item -ItemType Directory -Path $directory -Force
        [IO.File]::WriteAllText((Join-Path $child 'main.bicep'), 'param name string')
        [IO.File]::WriteAllText((Join-Path $directory 'main.test.bicep'), 'param name string')
        $script:options.Path = $child
        (Invoke-AvmTestE2e @script:options).Status | Should -Be 'pass'
    }

    It 'checks all recursively selected modules before deploying any ordinary case' {
        [IO.File]::WriteAllText($script:mapPath, (ConvertTo-Json -InputObject @{ ($script:modulePath + '/child') = 'Azure Local' } -Compress))
        $child = Join-Path $script:fixture.Root 'child'
        $directory = Join-Path $child 'tests' 'e2e' 'defaults'
        $null = New-Item -ItemType Directory -Path $directory -Force
        [IO.File]::WriteAllText((Join-Path $child 'main.bicep'), 'param name string')
        [IO.File]::WriteAllText((Join-Path $directory 'main.test.bicep'), 'param name string')
        $script:options.Remove('CleanupStatePath')
        { Invoke-AvmTestE2e @script:options -Recurse } |
            Should -Throw '*verified whole-lifecycle lease context is required*No registry fallback is invoked*'
        $script:fixture.Calls | Should -HaveCount 0
    }

    It 'does not resume reserved case completion through an unprotected native route' {
        (Invoke-AvmTestE2e @script:options -Phase Deploy).Status | Should -Be 'pass'
        [IO.File]::WriteAllText($script:mapPath, (ConvertTo-Json -InputObject @{ $script:modulePath = 'Azure Local' } -Compress))
        $script:fixture.Calls.Clear()
        $script:options.Remove('ResourceLocation')
        $script:options.Remove('ResourceGroupPrefix')
        { Invoke-AvmTestE2e @script:options -Phase Complete } |
            Should -Throw '*verified whole-lifecycle lease context is required*No registry fallback is invoked*'
        $script:fixture.Calls | Should -HaveCount 0
    }

    Describe 'Verified Azure Local consumer execution' {
        BeforeEach {
            $script:consumerEnvironment = @{}
            foreach ($name in @('AVM_AZURE_LOCAL_CONSUMER_CONTEXT', 'AVM_CI_VARIABLES', 'AVM_CI_SECRETS')) {
                $script:consumerEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
                [Environment]::SetEnvironmentVariable($name, [NullString]::Value)
            }
            $script:consumer = New-NativeAzureLocalConsumerContext -ModulePath $script:modulePath
            [IO.File]::WriteAllText($script:mapPath, (ConvertTo-Json -InputObject @{ $script:modulePath = 'Azure Local' }))
            $env:AVM_AZURE_LOCAL_CONSUMER_CONTEXT = Join-Path $TestDrive 'consumer.json'
            $script:consumer | ConvertTo-Json | Set-Content -LiteralPath $env:AVM_AZURE_LOCAL_CONSUMER_CONTEXT
            $script:options.UseCiInputs = $true
            $script:options.TestSubscriptionIds = '[{"id":"00000000-0000-0000-0000-000000000001","name":"reserved","tag":"Azure Local"}]'
            $script:options.ProtectedResourceIds = @($script:consumer.fixtureResourceGroupId, $script:consumer.imageVersionResourceId)
            $script:options.Parameters = @{ resourceGroupName = $script:consumer.testResourceGroupId.Split('/')[-1] }
            $script:fixture.Parameters['resourceGroupName'] = @{ type = 'string' }
            $script:fixture.Schema = 'subscriptionDeploymentTemplate'
            $script:fixture.Resources = @()
            $script:fixture.RootResourceType = 'Microsoft.Storage/storageAccounts'
            $script:fixture.RootResourceId = "$($script:consumer.testResourceGroupId)/providers/Microsoft.Storage/storageAccounts/test"
            $script:fixture.AdditionalRootResources = @($script:consumer.testResourceGroupId)
            InModuleScope Avm.Authoring {
                Mock Assert-AvmAzureLocalConsumer {}
            }
        }
        AfterEach {
            foreach ($name in $script:consumerEnvironment.Keys) {
                [Environment]::SetEnvironmentVariable($name, $script:consumerEnvironment[$name])
            }
        }

        It 'persists verified ownership in a new cleanup schema before submitting a reserved case' {
            (Invoke-AvmTestE2e @script:options -Phase Deploy).Status | Should -Be 'pass'
            $saved = Get-Content -LiteralPath $script:fixture.StatePath -Raw | ConvertFrom-Json -AsHashtable
            $saved.schemaVersion | Should -Be 4
            $saved.azureLocalConsumer.ownerHash | Should -BeExactly $script:consumer.ownerHash
            InModuleScope Avm.Authoring {
                Should -Invoke Assert-AvmAzureLocalConsumer -Exactly 3
            }
        }

        It 'refuses a lost lease before compilation or deployment' {
            InModuleScope Avm.Authoring {
                Mock Assert-AvmAzureLocalConsumer { throw [InvalidOperationException]::new('Lease lost.') }
            }
            { Invoke-AvmTestE2e @script:options -Phase Deploy } | Should -Throw '*Lease lost*'
            $script:fixture.Calls | Should -HaveCount 0
        }

        It 'does not inherit an unrelated CI management-group target when explicitly subscription-scoped' {
            $env:AVM_CI_SECRETS = '{"VALIDATE_MANAGEMENT_GROUP_ID":"/providers/Microsoft.Management/managementGroups/other"}'
            $parameterFile = Join-Path $TestDrive 'subscription-parameters.json'
            @{ parameters = @{ resourceGroupName = @{ value = $script:options.Parameters.resourceGroupName } } } |
                ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $parameterFile
            $protected = ConvertTo-Json -InputObject $script:options.ProtectedResourceIds -Compress
            $result = avm -SkipModuleVersionCheck test e2e --path $script:options.Path --ecosystem bicep `
                --subscription-id $script:options.SubscriptionId --tenant-id $script:options.TenantId `
                --location $script:options.Location --resource-location $script:options.ResourceLocation `
                --resource-group-prefix $script:options.ResourceGroupPrefix `
                --cleanup-state-path $script:options.CleanupStatePath --parameter-file $parameterFile `
                --protected-resource-ids $protected --test-subscription-ids $script:options.TestSubscriptionIds `
                --use-ci-inputs --management-group-id= --phase Deploy --confirm=false --passthru
            $result.Status | Should -Be 'pass'
            $saved = Get-Content -LiteralPath $script:fixture.StatePath -Raw | ConvertFrom-Json -AsHashtable
            $saved.case.managementGroupId | Should -BeNullOrEmpty
        }

        It 'refuses a context for another selected case' {
            $script:consumer.modulePath = 'avm/res/test/other'
            $script:consumer | ConvertTo-Json | Set-Content -LiteralPath $env:AVM_AZURE_LOCAL_CONSUMER_CONTEXT
            { Invoke-AvmTestE2e @script:options -Phase Deploy } | Should -Throw '*ownership does not match*'
            $script:fixture.Calls | Should -HaveCount 0
        }

        It 'retains the guard for other reserved subscription tags' {
            [IO.File]::WriteAllText($script:mapPath, (ConvertTo-Json -InputObject @{ $script:modulePath = 'Dedicated' }))
            { Invoke-AvmTestE2e @script:options -Phase Deploy } | Should -Throw "*rejects reserved tag 'Dedicated'*"
            $script:fixture.Calls | Should -HaveCount 0
        }

        It 'rejects a deployment override outside the consumer disposable group' {
            $script:options.Parameters.resourceGroupName = 'foreign'
            { Invoke-AvmTestE2e @script:options -Phase Deploy } | Should -Throw '*exact disposable group*'
            $script:fixture.NativeInputs | Should -HaveCount 0
        }

        It 'revalidates persisted ownership before completion and cleanup (<LoseLease>)' -ForEach @(
            @{ LoseLease = $false }
            @{ LoseLease = $true }
        ) {
            (Invoke-AvmTestE2e @script:options -Phase Deploy).Status | Should -Be 'pass'
            foreach ($name in @('UseCiInputs', 'TestSubscriptionIds', 'Parameters', 'ProtectedResourceIds',
                    'ResourceLocation', 'ResourceGroupPrefix')) {
                $script:options.Remove($name)
            }
            if ($LoseLease) {
                InModuleScope Avm.Authoring {
                    Mock Assert-AvmAzureLocalConsumer { throw [InvalidOperationException]::new('Lease lost.') }
                }
                { Invoke-AvmTestE2e @script:options -Phase Complete } | Should -Throw '*Lease lost*'
                {
                    Invoke-AvmTestCleanup -StatePath $script:fixture.StatePath `
                        -SubscriptionId $script:options.SubscriptionId -TenantId $script:options.TenantId `
                        -SkipModuleVersionCheck -Confirm:$false
                } | Should -Throw '*Lease lost*'
            }
            else {
                (Invoke-AvmTestE2e @script:options -Phase Complete).Status | Should -Be 'pass'
                $saved = Get-Content -LiteralPath $script:fixture.StatePath -Raw | ConvertFrom-Json -AsHashtable
                $saved.status | Should -BeExactly 'Complete'
                $saved.azureLocalConsumer.ownerHash | Should -BeExactly $script:consumer.ownerHash
            }
        }
    }
}
