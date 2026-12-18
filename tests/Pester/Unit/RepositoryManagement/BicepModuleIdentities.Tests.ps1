BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    . (Join-Path $script:root 'repository-management' 'repository-sync' 'scripts' 'lib' 'TestTenant.ps1')
    . (Join-Path $script:root 'repository-management' 'bicep-test-tenant-sync' 'scripts' 'lib' 'ModuleConfig.ps1')
    . (Join-Path $script:root 'repository-management' 'bicep-test-tenant-sync' 'scripts' 'lib' 'ModuleIdentitySync.ps1')
    . (Join-Path $script:root 'tests' 'fixtures' 'TestTenant.ps1')
    . (Join-Path $script:root 'tests' 'fixtures' 'BicepIdentities.ps1')
    $script:configuration = New-AvmTestBicepIdentityConfiguration
}

Describe 'Bounded exact Bicep caller federation' {
    It 'accepts the longest published caller and every admitted 68-character module path' {
        foreach ($path in @(
            'avm/res/network/application-gateway-web-application-firewall-policy'
            ('avm/res/a/' + ('b' * 58))
        )) {
            $workflowRef = "Azure/bicep-registry-modules/.github/workflows/$($path.Replace('/', '.')).yml@refs/heads/main"
            $expression = Get-AvmBamiModuleFederationExpression -RepositoryOwnerId '6844498' `
                -RepositoryId '447791597' -Environment 'avm-validation' `
                -JobWorkflowPath 'Azure/bicep-registry-modules/.github/workflows/avm.template.module.deployment.yml' -WorkflowRef $workflowRef
            $clauses = @($expression -split ' and ')
            $clauses.Count | Should -Be 5
            foreach ($clause in $clauses) {
                $comparand = [regex]::Match($clause, " (?:matches|eq) '([^']+)'$").Groups[1].Value
                $comparand.Length | Should -BeLessOrEqual 128
            }
            $clauses[2] | Should -BeExactly "claims['sub'] matches '*:workflow_ref:Azure/bicep-registry-modules/.github/workflows/*'"
            $clauses[3] | Should -BeExactly "claims['sub'] matches '*:workflow_ref:*/.github/workflows/$($path.Replace('/', '.')).yml@refs/heads/main'"
        }
    }

    It 'accepts a 128-character caller comparand and rejects 129 without truncating the filename' {
        $arguments = @{
            RepositoryOwnerId = '6844498'; RepositoryId = '447791597'; Environment = 'avm-validation'
            JobWorkflowPath = 'Azure/tools/.github/workflows/bicep.yml'
        }
        $workflow = 'Azure/bicep-registry-modules/.github/workflows/' + ('a' * 73) + '.yml@refs/heads/main'
        $expression = Get-AvmBamiModuleFederationExpression @arguments -WorkflowRef $workflow
        [regex]::Match(($expression -split ' and ')[3], "matches '([^']+)'").Groups[1].Value.Length | Should -Be 128
        { Get-AvmBamiModuleFederationExpression @arguments -WorkflowRef $workflow.Replace('.yml', 'a.yml') } | Should -Throw '*128*'
    }

    It 'rejects expression injection, caller filename wildcards, nested paths and non-main refs: <Suffix>' -ForEach @(
        @{ Suffix = "*.yml@refs/heads/main" }
        @{ Suffix = "module?.yml@refs/heads/main" }
        @{ Suffix = "module'.yml@refs/heads/main" }
        @{ Suffix = "nested/module.yml@refs/heads/main" }
        @{ Suffix = "module.yml@refs/heads/feature" }
        @{ Suffix = "module.yml@refs/tags/main" }
    ) {
        { Get-AvmBamiModuleFederationExpression -RepositoryOwnerId '6844498' -RepositoryId '447791597' `
            -Environment 'avm-validation' -JobWorkflowPath 'Azure/tools/.github/workflows/bicep.yml' `
            -WorkflowRef "Azure/bicep-registry-modules/.github/workflows/$Suffix" } | Should -Throw '*exact*'
    }

    It 'matches only the exact caller, IDs, environment and reusable path: <Case>' -ForEach @(
        @{ Case = 'trusted SHA-pinned reusable workflow'; Field = ''; From = ''; To = ''; Accepted = $true }
        @{ Case = 'another owner ID'; Field = 'sub'; From = 'repository_owner_id:6844498'; To = 'repository_owner_id:999'; Accepted = $false }
        @{ Case = 'another repository ID'; Field = 'repository_id'; From = '447791597'; To = '999'; Accepted = $false }
        @{ Case = 'another subject repository'; Field = 'sub'; From = 'repository_id:447791597'; To = 'repository_id:999'; Accepted = $false }
        @{ Case = 'another environment'; Field = 'sub'; From = 'environment:avm-validation'; To = 'environment:no-approval'; Accepted = $false }
        @{ Case = 'another caller repository'; Field = 'sub'; From = 'workflow_ref:Azure/bicep-registry-modules/'; To = 'workflow_ref:Azure/other/'; Accepted = $false }
        @{ Case = 'another repository with the trusted filename and ref'; Field = 'sub'; From = 'workflow_ref:Azure/bicep-registry-modules/'; To = 'workflow_ref:Other/bicep-registry-modules/'; Accepted = $false }
        @{ Case = 'another caller branch'; Field = 'sub'; From = '@refs/heads/main'; To = '@refs/heads/feature'; Accepted = $false }
        @{ Case = 'trusted repository and filename on a different main-like ref'; Field = 'sub'; From = '@refs/heads/main'; To = '@refs/heads/main-other'; Accepted = $false }
        @{ Case = 'another caller filename prefix'; Field = 'sub'; From = '/avm.res.network.'; To = '/other-avm.res.network.'; Accepted = $false }
        @{ Case = 'another caller filename suffix'; Field = 'sub'; From = 'firewall-policy.yml'; To = 'firewall-policy-other.yml'; Accepted = $false }
        @{ Case = 'another reusable workflow'; Field = 'job_workflow_ref'; From = 'avm.template.module.deployment.yml'; To = 'other.yml'; Accepted = $false }
    ) {
        $caller = 'Azure/bicep-registry-modules/.github/workflows/avm.res.network.application-gateway-web-application-firewall-policy.yml@refs/heads/main'
        $jobPath = 'Azure/bicep-registry-modules/.github/workflows/avm.template.module.deployment.yml'
        $job = "$jobPath@0123456789012345678901234567890123456789"
        $claims = @{
            sub = "repository_owner_id:6844498:repository_id:447791597:environment:avm-validation:job_workflow_ref:${job}:workflow_ref:$caller"
            repository_id = '447791597'; repository_owner_id = '6844498'; job_workflow_ref = $job
        }
        if ($Field) { $claims[$Field] = $claims[$Field].Replace($From, $To) }
        if ($Case -eq 'another owner ID') { $claims.repository_owner_id = '999' }
        $expression = Get-AvmBamiModuleFederationExpression -RepositoryOwnerId '6844498' -RepositoryId '447791597' `
            -Environment 'avm-validation' -JobWorkflowPath $jobPath -WorkflowRef $caller
        $matched = @(
            foreach ($clause in $expression -split ' and ') {
                $parts = [regex]::Match($clause, "\Aclaims\['([^']+)'\] (matches|eq) '([^']+)'\z")
                $parts.Success | Should -BeTrue
                $actual = $claims[$parts.Groups[1].Value]
                if ($parts.Groups[2].Value -ceq 'eq') { $actual -ceq $parts.Groups[3].Value }
                else { $actual -clike $parts.Groups[3].Value }
            }
        )
        if ($Case -eq 'another repository with the trusted filename and ref') {
            $matched[2] | Should -BeFalse
            $matched[3] | Should -BeTrue
        }
        if ($Case -eq 'trusted repository and filename on a different main-like ref') {
            $matched[2] | Should -BeTrue
            $matched[3] | Should -BeFalse
        }
        ($matched -notcontains $false) | Should -Be $Accepted
    }
}

Describe 'Bicep sync trusted run context' {
    BeforeEach {
        $script:originalBicepSyncEnvironment = @{}
        foreach ($name in @(
                'GITHUB_ACTIONS', 'GITHUB_REPOSITORY', 'GITHUB_EVENT_NAME', 'GITHUB_REF', 'GITHUB_WORKFLOW_REF',
                'GITHUB_REPOSITORY_ID', 'GITHUB_RUN_ID', 'GITHUB_RUN_ATTEMPT', 'GITHUB_SHA'
            )) {
            $script:originalBicepSyncEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        $env:GITHUB_ACTIONS = 'true'
        $env:GITHUB_REPOSITORY = 'Azure/azure-verified-modules-tools'
        $env:GITHUB_EVENT_NAME = 'schedule'
        $env:GITHUB_REF = 'refs/heads/main'
        $env:GITHUB_WORKFLOW_REF =
            'Azure/azure-verified-modules-tools/.github/workflows/repository-management-monorepo-identities.yml@refs/heads/main'
        $env:GITHUB_REPOSITORY_ID = '1239632211'
        $env:GITHUB_RUN_ID = '123456789'
        $env:GITHUB_RUN_ATTEMPT = '1'
        $env:GITHUB_SHA = '0123456789012345678901234567890123456789'
    }

    AfterEach {
        foreach ($name in $script:originalBicepSyncEnvironment.Keys) {
            $value = if ($null -eq $script:originalBicepSyncEnvironment[$name]) {
                [NullString]::Value
            }
            else {
                $script:originalBicepSyncEnvironment[$name]
            }
            [Environment]::SetEnvironmentVariable($name, $value)
        }
    }

    It 'accepts scheduled main with exact workflow evidence' {
        $context = Resolve-AvmBicepSyncRunContext
        $context.WorkflowRef |
            Should -BeExactly 'Azure/azure-verified-modules-tools/.github/workflows/repository-management-monorepo-identities.yml@refs/heads/main'
        $context.IsManualBranch | Should -BeFalse
    }

    It 'accepts a manually dispatched branch only when its workflow evidence matches' {
        $env:GITHUB_EVENT_NAME = 'workflow_dispatch'
        $env:GITHUB_REF = 'refs/heads/jaredholgate-microsoft-subscription-vending-identity-sync'
        $env:GITHUB_WORKFLOW_REF =
            'Azure/azure-verified-modules-tools/.github/workflows/repository-management-monorepo-identities.yml@refs/heads/jaredholgate-microsoft-subscription-vending-identity-sync'

        $context = Resolve-AvmBicepSyncRunContext
        $context.IsManualBranch | Should -BeTrue
        (Get-AvmBicepIdentityPublicationContext).workflowRef | Should -BeExactly $env:GITHUB_WORKFLOW_REF
    }

    It 'rejects scheduled branch runs, tags, and mismatched workflow evidence: <Case>' -ForEach @(
        @{ Case = 'scheduled branch'; Event = 'schedule'; Ref = 'refs/heads/feature'; WorkflowRef = 'refs/heads/feature' }
        @{ Case = 'tag'; Event = 'workflow_dispatch'; Ref = 'refs/tags/v1'; WorkflowRef = 'refs/tags/v1' }
        @{ Case = 'mismatched workflow'; Event = 'workflow_dispatch'; Ref = 'refs/heads/feature'; WorkflowRef = 'refs/heads/main' }
    ) {
        $env:GITHUB_EVENT_NAME = $Event
        $env:GITHUB_REF = $Ref
        $env:GITHUB_WORKFLOW_REF =
            "Azure/azure-verified-modules-tools/.github/workflows/repository-management-monorepo-identities.yml@$WorkflowRef"

        { Resolve-AvmBicepSyncRunContext } | Should -Throw '*trusted Tools main or a manual trusted-repository branch*'
    }
}

Describe 'Bicep module identity configuration' {
    It 'maps logical module selectors without mixing repository, Bicep or Terraform defaults' {
        $config = @{ repositoryGroups = @(
            @{ name = 'legacy'; repositories = @('*'); testTenant = 'legacy'; entraGroups = @('Legacy') }
            @{ name = 'terraform'; modules = @('tf/*'); entraGroups = @('Terraform') }
            @{ name = 'bicep'; modules = @('bp/*'); testTenant = 'bami'; entraGroups = @('Bicep') }
            @{ name = 'exact'; modules = @('bp/res/new/service'); entraGroups = @('Service') }
        ) }
        $path = 'avm/res/new/service'
        (Resolve-AvmBicepModuleSettings -ModulePaths @($path) -Configuration $config)[$path] |
            Should -Be @('Bicep', 'Service')
        ConvertTo-AvmBicepModuleGroupPath -Path 'bp/res/new/service' -ToSource | Should -BeExactly $path
        Resolve-AvmGroupEntraGroups -Groups $config.repositoryGroups -SelectorProperty modules -Item 'tf/res/new/service' |
            Should -Be @('Terraform')
        Resolve-AvmGroupEntraGroups -Groups $config.repositoryGroups -SelectorProperty repositories -Item 'standalone' |
            Should -Be @('Legacy')
        $config.repositoryGroups[-1].modules = @($path)
        { Resolve-AvmBicepModuleSettings -ModulePaths @($path) -Configuration $config } | Should -Throw '*use bp/*'
    }

    It 'shares the bootstrap identity with placement without adding a second group owner' {
        $placement = 'avm/ptn/mgmt-groups/subscription-placement'
        $paths = @('avm/ptn/lz/sub-vending', $placement, 'avm/res/storage/storage-account')
        (Resolve-AvmBicepModuleSettings -ModulePaths $paths -Configuration $script:configuration)[$placement] |
            Should -Be @('avm-test-entra-readers', 'avm-test-management-group-owners')
        $identities = Resolve-AvmBicepModuleExistingIdentities -ModulePaths $paths -Configuration $script:configuration
        @($identities.Keys) | Should -Be @('avm/ptn/lz/sub-vending', $placement)
        $identities['avm/ptn/lz/sub-vending'].name | Should -BeExactly 'id-avm-subscription-vending'
        $identities['avm/ptn/lz/sub-vending'].resourceGroupName | Should -BeExactly 'rg-avm-managed-identities'
        $identities['avm/ptn/lz/sub-vending'].manageEntraGroups | Should -BeTrue
        $identities[$placement].name | Should -BeExactly $identities['avm/ptn/lz/sub-vending'].name
        $identities[$placement].resourceGroupName | Should -BeExactly $identities['avm/ptn/lz/sub-vending'].resourceGroupName
        $identities[$placement].manageEntraGroups | Should -BeFalse
        (Get-AvmBicepExistingIdentityFederationKey -ModulePath $placement -ManageEntraGroups $false) |
            Should -Not -Be (Get-AvmBicepExistingIdentityFederationKey -ModulePath $paths[0] -ManageEntraGroups $true)
    }

    It 'binds the billing scope only to the configured vending root with complete bootstrap evidence' {
        $settings = New-AvmTestBamiSettings
        $settings.TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_RESOURCE_ID =
            '/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-avm-managed-identities/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-avm-subscription-vending'
        $settings.TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_CLIENT_ID = '10000000-0000-4000-8000-000000000006'
        $settings.TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_PRINCIPAL_ID = '10000000-0000-4000-8000-000000000007'
        $settings.TEST_BAMI_SUBSCRIPTION_VENDING_MANAGEMENT_GROUP_ID = 'avm-subscription-vending'
        $settings.TEST_BAMI_SUBSCRIPTION_VENDING_BILLING_SCOPE =
            '/providers/Microsoft.Billing/billingAccounts/account:segment/billingProfiles/profile/invoiceSections/section'

        $scopes = Resolve-AvmBicepSubscriptionVendingBillingScopes -Configuration $script:configuration -Values $settings
        $scopes.Keys | Should -Be @('avm/ptn/lz/sub-vending')
        $scopes['avm/ptn/lz/sub-vending'] | Should -BeExactly $settings.TEST_BAMI_SUBSCRIPTION_VENDING_BILLING_SCOPE
        ConvertTo-AvmBicepModuleBillingScopeJson -BillingScopes $scopes |
            Should -BeExactly ('{"avm/ptn/lz/sub-vending":"' + $settings.TEST_BAMI_SUBSCRIPTION_VENDING_BILLING_SCOPE + '"}')

        $settings.Remove('TEST_BAMI_SUBSCRIPTION_VENDING_BILLING_SCOPE')
        { Resolve-AvmBicepSubscriptionVendingBillingScopes -Configuration $script:configuration -Values $settings } |
            Should -Throw '*invoice-section*'
    }

    It 'publishes an empty billing scope map only when the vending selector is absent' {
        $configuration = New-AvmTestBicepIdentityConfiguration
        $configuration['repositoryGroups'] = @($configuration['repositoryGroups'] | Where-Object { $_['name'] -cne 'subscription-vending-identity-bicep-owner' })
        $scopes = Resolve-AvmBicepSubscriptionVendingBillingScopes -Configuration $configuration -Values (New-AvmTestBamiSettings)
        $scopes.Count | Should -Be 0
        ConvertTo-AvmBicepModuleBillingScopeJson -BillingScopes $scopes | Should -BeExactly '{}'
        { ConvertTo-AvmBicepModuleBillingScopeJson -BillingScopes @{ 'avm/res/storage/storage-account' = 'scope' } } |
            Should -Throw '*canonical subscription-vending root*'
    }

    It 'accumulates ordered names without replacing defaults and validates unmatched declarations' {
        $path = 'avm/res/fabric/capacity'
        $config = @{ repositoryGroups = @(
            @{ name = 'last'; order = 10; modules = @('bp/res/fabric/capacity'); entraGroups = @('Extra', 'Readers') }
            @{ name = 'default'; order = -1; modules = @('bp/*'); entraGroups = @('Readers', 'Owners'); testTenant = 'bami' }
            @{ name = 'first'; order = 5; modules = @('bp/res/fabric/capacity'); entraGroups = @('Early') }
        ) }
        (Resolve-AvmBicepModuleSettings -ModulePaths @($path) -Configuration $config)[$path] |
            Should -Be @('Readers', 'Owners', 'Early', 'Extra')
        $config.repositoryGroups += @{ name = 'invalid'; modules = @('bp/res/new/service'); entraGroups = 'not-an-array' }
        { Resolve-AvmBicepModuleSettings -ModulePaths @($path) -Configuration $config } | Should -Throw
    }

    It 'rejects incomplete or ambiguous module configuration: <Case>' -ForEach @(
        @{ Case = 'missing tenant'; Config = @{ repositoryGroups = @(@{ name = 'default'; modules = @('bp/*') }) }; Paths = @('avm/res/new/service') }
        @{ Case = 'legacy tenant'; Config = @{ repositoryGroups = @(@{ name = 'default'; modules = @('bp/*'); testTenant = 'legacy' }) }; Paths = @('avm/res/new/service') }
        @{ Case = 'selector glob'; Config = @{ repositoryGroups = @(@{ name = 'default'; modules = @('bp/res/*'); testTenant = 'bami' }) }; Paths = @('avm/res/new/service') }
        @{ Case = 'unknown setting'; Config = @{ repositoryGroups = @(@{ name = 'default'; modules = @('bp/*'); testTenant = 'bami'; entraGroup = @() }) }; Paths = @('avm/res/new/service') }
        @{ Case = 'empty inventory'; Config = @{ repositoryGroups = @(@{ name = 'default'; modules = @('bp/*'); testTenant = 'bami' }) }; Paths = @() }
        @{ Case = 'duplicate inventory'; Config = @{ repositoryGroups = @(@{ name = 'default'; modules = @('bp/*'); testTenant = 'bami' }) }; Paths = @('avm/res/new/service', 'avm/res/new/service') }
    ) {
        { Resolve-AvmBicepModuleSettings -ModulePaths $Paths -Configuration $Config } | Should -Throw
    }

    It 'keeps the complete readable path without a hash or duplicated avm prefix' {
        Get-AvmBicepModuleIdentityName -ModulePath 'avm/res/storage/storage-account' |
            Should -BeExactly 'id-test-bicep-avm-res-storage-storage-account'
        Get-AvmTestIdentityName -ModulePath 'avm/res/storage/storage-account' -Legacy |
            Should -BeExactly 'id-avm-bicep-avm-res-storage-storage-account-3ecbb5ba'
        $longest = 'avm/res/a/' + ('b' * 58)
        (Get-AvmBicepModuleIdentityName -ModulePath $longest) | Should -BeExactly ('id-test-bicep-' + $longest.Replace('/', '-'))
        (Get-AvmTestIdentityName -ModulePath $longest -Legacy).Length | Should -Be 90
        { Get-AvmBicepModuleIdentityName -ModulePath ($longest + 'b') } | Should -Throw '*68 characters*'
    }

    It 'rejects future flattened-path collisions instead of hashing or truncating them' {
        $paths = @('avm/res/a-b/c', 'avm/res/a/b-c')
        (Get-AvmBicepModuleIdentityName -ModulePath $paths[0]) |
            Should -BeExactly (Get-AvmBicepModuleIdentityName -ModulePath $paths[1])
        { Resolve-AvmBicepModuleSettings -ModulePaths $paths -Configuration $script:configuration } |
            Should -Throw '*unique*'
    }

    It 'rejects noncanonical roots' -ForEach @(
        'avm/res/storage/storage-account/blob-service', 'avm/res/storage', 'AVM/res/storage/storage-account',
        'avm/res/storage/../main', 'avm\res\storage\storage-account', 'avm/res/storage/*', 'avm/res/storage/a--b'
    ) {
        { Get-AvmBicepModuleIdentityName -ModulePath $_ } | Should -Throw
    }
}

Describe 'Bicep retirement inventory verification' {
    BeforeEach {
        $script:sourceRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        foreach ($kind in @('res', 'ptn', 'utl')) {
            $null = New-Item -ItemType Directory -Path (Join-Path $script:sourceRoot 'avm' $kind) -Force
        }
        $directory = Join-Path $script:sourceRoot 'avm' 'res' 'storage' 'storage-account'
        $null = New-Item -ItemType Directory -Path $directory -Force
        [IO.File]::WriteAllText((Join-Path $directory 'metadata.json'), '')
        $script:head = 'a' * 40
        $script:tree = "100644 blob $script:head`tavm/res/storage/storage-account/metadata.json"
        $script:remoteHead = $script:head
        Mock Invoke-RepositoryGit {
            param($Arguments)
            switch ($Arguments[0]) {
                'rev-parse' { if ($Arguments[1] -eq 'HEAD') { return $script:head }; return $script:sourceRoot }
                'ls-tree' { return $script:tree }
                default { throw 'Unexpected Git command.' }
            }
        }
        Mock Invoke-RepositoryGitHubApi {
            return [pscustomobject]@{
                ref = 'refs/heads/main'
                object = [pscustomobject]@{ type = 'commit'; sha = $script:remoteHead }
            }
        }
    }

    It 'accepts a source inventory matching the current main tree' {
        { Assert-AvmBicepSourceInventory -BicepRoot $script:sourceRoot -MainModulePaths @('avm/res/storage/storage-account') } |
            Should -Not -Throw
    }

    It 'rejects a partial checkout before identity retirement' {
        $script:tree += "`n100644 blob $script:head`tavm/res/missing/module/metadata.json"
        { Assert-AvmBicepSourceInventory -BicepRoot $script:sourceRoot -MainModulePaths @('avm/res/storage/storage-account') } |
            Should -Throw '*complete trusted Git tree*'
    }

    It 'rejects a stale checkout and a changed working inventory' {
        $script:remoteHead = 'b' * 40
        { Assert-AvmBicepSourceInventory -BicepRoot $script:sourceRoot -MainModulePaths @('avm/res/storage/storage-account') } |
            Should -Throw '*current trusted main commit*'
        $script:remoteHead = $script:head
        { Assert-AvmBicepSourceInventory -BicepRoot $script:sourceRoot -MainModulePaths @('avm/res/new/module') } |
            Should -Throw '*complete trusted Git tree*'
    }

    It 'requires regular tracked Terraform metadata on protected main' {
        $directory = New-Item -ItemType Directory -Path (Join-Path $script:sourceRoot 'tf' 'ptn' 'sample') -Force
        [IO.File]::WriteAllText((Join-Path $directory.FullName 'metadata.json'), '{}')
        $script:tree = "100644 blob $script:head`ttf/ptn/sample/metadata.json"
        $script:protected = $true
        Mock Invoke-RepositoryGitHubApi {
            [pscustomobject]@{ name = 'main'; protected = $script:protected; commit = @{ sha = $script:head } }
        } -ParameterFilter { $Endpoint -ceq 'repos/Azure/avm/branches/main' }
        $parameters = @{ BicepRoot = $script:sourceRoot; MainModulePaths = @('tf/ptn/sample'); Repository = 'Azure/avm' }
        { Assert-AvmBicepSourceInventory @parameters } | Should -Not -Throw
        $script:protected = $false
        { Assert-AvmBicepSourceInventory @parameters } | Should -Throw '*current trusted main commit*'
        $script:protected = $true
        $script:tree = $script:tree.Replace('100644', '120000')
        { Assert-AvmBicepSourceInventory @parameters } | Should -Throw '*complete trusted Git tree*'
    }
}

Describe 'Monorepo metadata discovery' {
    It 'recognizes Terraform roots but ignores nested example metadata and Bicep metadata' {
        foreach ($path in @('tf/res/test/resource', 'tf/utl/tool', 'tf/utl/tool/examples/simple', 'avm/res/test/resource')) {
            $directory = New-Item -ItemType Directory -Path (Join-Path $TestDrive $path) -Force
            [IO.File]::WriteAllText((Join-Path $directory.FullName 'metadata.json'), '{}')
        }

        (Get-AvmMonorepoModuleMetadataPath -RepositoryRoot $TestDrive -ModuleRoot tf) |
            Should -Be @('tf/res/test/resource', 'tf/utl/tool')
    }

    It 'uses Terraform folder groups without inheriting repository or Bicep groups' {
        $config = @{
            repositoryGroups = @(
                @{ name = 'repository'; repositories = @('*'); entraGroups = @('standalone') }
                @{ name = 'bicep'; modules = @('bp/*'); entraGroups = @('bicep-only') }
                @{ name = 'terraform'; order = -1; modules = @('tf/*'); testTenant = 'bami'; entraGroups = @('base') }
                @{ name = 'storage'; modules = @('tf/res/test/resource'); entraGroups = @('storage') }
            )
        }
        $resolved = Resolve-AvmBicepModuleSettings -ModulePaths @('tf/res/test/resource', 'tf/utl/tool') -Configuration $config
        $resolved['tf/res/test/resource'] | Should -Be @('base', 'storage')
        $resolved['tf/utl/tool'] | Should -Be @('base')
    }

    It 'rejects Azure Local settings on Terraform folders instead of provisioning without them' {
        $config = @{
            repositoryGroups = @(
                @{ name = 'terraform'; order = -1; modules = @('tf/*'); testTenant = 'bami' }
                @{ name = 'fixture'; modules = @('tf/res/test/resource'); azureLocalEnvironment = 'consumer' }
            )
        }
        { Resolve-AvmBicepModuleSettings -ModulePaths @('tf/res/test/resource') -Configuration $config } |
            Should -Throw "*do not yet support azureLocalEnvironment for 'tf/res/test/resource'*"
    }

    It 'does not truncate or ambiguously flatten Terraform identities' {
        Get-AvmTestIdentityName -ModulePath 'tf/ptn/example-repo' | Should -BeExactly 'id-test-terraform-tf-ptn-example-repo'
        { Get-AvmTestIdentityName -ModulePath ('tf/utl/' + ('a' * 66)) } | Should -Throw '*never truncated*'
        $config = @{ repositoryGroups = @(@{ name = 'terraform'; modules = @('tf/*'); testTenant = 'bami' }) }
        { Resolve-AvmBicepModuleSettings -ModulePaths @('tf/res/a-b/c', 'tf/res/a/b-c') -Configuration $config } |
            Should -Throw '*generated identity names must be unique*'
    }
}

Describe 'Terraform monorepo identity plan guard' {
    BeforeEach {
        $script:path = 'tf/utl/sample'
        $script:name = 'id-test-terraform-tf-utl-sample'
        $script:address = "module.bicep[`"$script:path`"]"
        $script:context = [pscustomobject]@{ RepositoryId = '123'; OrganizationId = '456'; ToolsRepositoryId = '789' }
        $script:settings = New-AvmTestBamiSettings
        $script:plan = New-AvmTestBamiPlan -KnownClient -ModuleAddress $script:address -IdentityName $script:name `
            -RepositoryId '123' -RepositoryOwnerId '456' -RepositorySyncRepositoryId '789' -IncludeMainWorkflow:$false -GroupNames @()
        $ficName = "$script:name-fic-mm-avm-validation"
        $script:fic = (@($plan.resource_changes | Where-Object address -CLike '*federated_credentials*'))[0]
        $ficResource = (@($plan.planned_values.root_module.child_modules[0].resources | Where-Object address -CEQ $fic.address))[0]
        $fic.address = $ficResource.address = "$script:address.azapi_resource.federated_credentials[`"monorepo-avm-validation`"]"
        foreach ($values in @($fic.change.before, $fic.change.after, $ficResource.values)) {
            $values.name = $ficName
            $values.id = "$($values.parent_id)/federatedIdentityCredentials/$ficName"
            $values.body.properties.claimsMatchingExpression.value = "claims['sub'] eq 'repo:Azure@456/avm@123:environment:avm-validation' and claims['job_workflow_ref'] matches 'Azure/azure-verified-modules-tools/.github/workflows/terraform-monorepo-*.yml@*' and claims['repository_id'] eq '123' and claims['repository_owner_id'] eq '456'"
        }
    }

    It 'allows only the path identity and exact Terraform reusable-workflow federation' {
        $inputs = @{ Plan = $plan; Settings = $settings; Modules = @{ $path = @() }; Context = $context; Repository = 'Azure/avm' }
        { Assert-AvmBicepIdentityPlan @inputs } | Should -Not -Throw
        $fic.change.after.body.properties.claimsMatchingExpression.value = $fic.change.after.body.properties.claimsMatchingExpression.value.Replace('terraform-monorepo-', '')
        { Assert-AvmBicepIdentityPlan @inputs } | Should -Throw '*exact repository, environment, workflow, and identity binding*'
    }

    It 'validates the owned identity and its one exact federation before retiring a removed path' {
        foreach ($resource in $plan.resource_changes) {
            $resource.change.actions = @('delete')
            $resource.change.after = $null
        }
        $delay = @{
            address = "$script:address.time_sleep.identity_propagation[0]"
            mode = 'managed'
            type = 'time_sleep'
            provider_name = 'registry.terraform.io/hashicorp/time'
            change = @{ actions = @('delete'); before = @{ create_duration = '60s' }; after = $null }
        }
        $plan.resource_changes += $delay
        $inputs = @{ Plan = $plan; Settings = $settings; Modules = @{}; MainModulePaths = @(); Context = $context; Repository = 'Azure/avm' }
        (Get-AvmBicepModuleRetirements @inputs).Keys | Should -Be $path
        $delay.change.before.destroy_duration = '60s'
        { Get-AvmBicepModuleRetirements @inputs } | Should -Throw '*exact local timer*'
        $delay.change.before.Remove('destroy_duration')
        $fic.change.before.body.properties.claimsMatchingExpression.value = $fic.change.before.body.properties.claimsMatchingExpression.value.Replace('terraform-monorepo-', '')
        { Get-AvmBicepModuleRetirements @inputs } | Should -Throw '*foreign or widened federation*'
    }
}

Describe 'Monorepo module additions in open pull requests' {
    BeforeEach {
        $script:pullRequests = @()
        $script:pullRequestFiles = @{}
        $script:pullRequestDetails = @{}
        $script:detailCalls = 0
        $script:changedHead = $false
        $script:metadataMode = '100644'
        $script:targetRepository = 'Azure/bicep-registry-modules'
        $script:previewPath = 'avm/res/new/service'
        $script:pullRequestApiCalls = [System.Collections.Generic.List[string]]::new()
        Mock Invoke-RepositoryGitHubApi {
            param($Endpoint)
            $script:pullRequestApiCalls.Add($Endpoint)
            if ($Endpoint -ceq "repos/$script:targetRepository/pulls?state=open&per_page=100&page=1") {
                return ($script:pullRequests | ConvertTo-Json -Depth 20 | ConvertFrom-Json)
            }
            if ($Endpoint -cmatch '/git/trees/[a-f0-9]{40}\?recursive=1$') {
                return [pscustomobject]@{ truncated = $false; tree = @(
                    [pscustomobject]@{ path = "$script:previewPath/metadata.json"; mode = $script:metadataMode; type = 'blob' }
                ) }
            }
            $detailMatch = [regex]::Match($Endpoint, 'pulls/([0-9]+)$')
            if ($detailMatch.Success) {
                $script:detailCalls++
                $details = $script:pullRequestDetails[[int]$detailMatch.Groups[1].Value]
                if ($script:detailCalls -eq 2 -and $script:changedHead) {
                    $details = $details.Clone()
                    $details.head = $details.head.Clone()
                    $details.head.sha = 'b' * 40
                }
                return ($details | ConvertTo-Json -Depth 20 | ConvertFrom-Json)
            }
            $match = [regex]::Match($Endpoint, 'pulls/([0-9]+)/files\?')
            if (-not $match.Success) { throw "Unexpected GitHub endpoint: $Endpoint" }
            return ($script:pullRequestFiles[[int]$match.Groups[1].Value] | ConvertTo-Json -Depth 20 | ConvertFrom-Json)
        }
    }

    It 'collects same-repository PR roots for <Repository> only for regular metadata (<Mode>)' -ForEach @(
        @{ Mode = '100644'; Expected = @('12', '14'); Repository = 'Azure/bicep-registry-modules'; MainPath = 'avm/res/storage/sample'; PreviewPath = 'avm/res/new/service' }
        @{ Mode = '120000'; Expected = @(); Repository = 'Azure/bicep-registry-modules'; MainPath = 'avm/res/storage/sample'; PreviewPath = 'avm/res/new/service' }
        @{ Mode = '100644'; Expected = @('12', '14'); Repository = 'Azure/avm'; MainPath = 'tf/res/test/resource'; PreviewPath = 'tf/utl/sample' }
        @{ Mode = '120000'; Expected = @(); Repository = 'Azure/avm'; MainPath = 'tf/res/test/resource'; PreviewPath = 'tf/utl/sample' }
    ) {
        $script:metadataMode = $Mode
        $script:targetRepository = $Repository
        $script:previewPath = $PreviewPath
        $head = @{ repo = @{ full_name = $Repository; id = '123'; fork = $false }; sha = 'a' * 40; ref = 'add-module' }
        $base = @{ repo = @{ full_name = $Repository; id = '123' }; sha = 'c' * 40 }
        $script:pullRequests = @(
            @{ number = 12; state = 'open'; base = $base; head = $head }
            @{ number = 14; state = 'open'; base = $base; head = $head; draft = $true }
            @{ number = 15; state = 'open'; base = $base; head = @{ repo = @{ full_name = 'contributor/bicep-registry-modules'; id = '900'; fork = $true } } }
        )
        foreach ($number in @(12, 14)) {
            $script:pullRequestDetails[$number] = @{ number = $number; state = 'open'; base = $base; head = $head; changed_files = 1 }
        }
        $script:pullRequestFiles[12] = @(@{ filename = "$PreviewPath/metadata.json"; status = 'added' })
        $script:pullRequestFiles[14] = @(@{ filename = "$PreviewPath/metadata.json"; status = 'added' })

        $result = Get-AvmBicepOpenPullRequestModuleNumbers -MainModulePaths @($MainPath) -RepositoryId '123' -Repository $Repository

        $result.Count | Should -Be ([int]($Expected.Count -gt 0))
        if ($Expected.Count) { $result[$PreviewPath] | Should -Be $Expected }
        @($script:pullRequestApiCalls | Where-Object { $_ -match '/pulls/15(?:/|$)' }) | Should -HaveCount 0
    }

    It 'rejects incomplete changed-file pagination rather than silently omitting modules' {
        $head = @{ repo = @{ full_name = 'Azure/bicep-registry-modules'; id = '447791597'; fork = $false }; sha = 'a' * 40; ref = 'add-module' }
        $base = @{ repo = @{ full_name = 'Azure/bicep-registry-modules'; id = '447791597' }; sha = 'c' * 40 }
        $script:pullRequests = @(
            @{ number = 21; state = 'open'; base = $base; head = $head }
        )
        $script:pullRequestDetails[21] = @{ number = 21; state = 'open'; base = $base; head = $head; changed_files = 2 }
        $script:pullRequestFiles[21] = @(@{ filename = 'avm/res/new/service/metadata.json'; status = 'added' })
        { Get-AvmBicepOpenPullRequestModuleNumbers -MainModulePaths @('avm/res/storage/storage-account') -RepositoryId '447791597' } |
            Should -Throw '*incomplete pull-request file list*'
    }

    It 'rejects a head change during file discovery' {
        $script:changedHead = $true
        $head = @{ repo = @{ full_name = 'Azure/bicep-registry-modules'; id = '447791597'; fork = $false }; sha = 'a' * 40; ref = 'add-module' }
        $base = @{ repo = @{ full_name = 'Azure/bicep-registry-modules'; id = '447791597' }; sha = 'c' * 40 }
        $script:pullRequests = @(@{ number = 21; state = 'open'; base = $base; head = $head })
        $script:pullRequestDetails[21] = @{ number = 21; state = 'open'; base = $base; head = $head; changed_files = 1 }
        $script:pullRequestFiles[21] = @(@{ filename = 'avm/res/new/service/metadata.json'; status = 'added' })
        { Get-AvmBicepOpenPullRequestModuleNumbers -MainModulePaths @('avm/res/storage/storage-account') -RepositoryId '447791597' } |
            Should -Throw '*changed pull-request metadata*'
    }
}

Describe 'Bicep module client-ID mapping' {
    BeforeEach {
        $script:settings = Get-AvmBamiSettings -Values (New-AvmTestBamiSettings)
        $script:modules = New-AvmTestBicepIdentityModules
        $script:identities = New-AvmTestBicepIdentityOutputs
    }

    It 'publishes a shared client only for two explicitly configured roots' {
        $client = '10000000-0000-4000-8000-000000000006'
        $mapping = @{ 'avm/ptn/lz/sub-vending' = $client; 'avm/ptn/mgmt-groups/subscription-placement' = $client }
        { ConvertTo-AvmBicepModuleClientIdJson -ClientIds $mapping `
                -ExistingIdentityClientIds @{ 'avm/ptn/lz/sub-vending' = $client } } | Should -Throw '*explicitly configured*'
        $json = ConvertTo-AvmBicepModuleClientIdJson -ClientIds $mapping -ExistingIdentityClientIds $mapping
        (ConvertFrom-AvmTestTenantJson -Json $json).Count | Should -Be 2
    }

    It 'returns only a compact, sorted root-path-to-client-ID object from complete applied output' {
        $mapping = ConvertTo-AvmBicepIdentityMapping -Identities $script:identities -ModulePaths @($script:modules.Keys) -Settings $script:settings
        $json = ConvertTo-AvmBicepModuleClientIdJson -ClientIds $mapping
        $json | Should -Not -Match '\r|\n|tenant_id|identity_resource_id'
        $parsed = ConvertFrom-AvmTestTenantJson -Json $json
        @($parsed.Keys) | Should -Be @('avm/res/fabric/capacity', 'avm/res/storage/storage-account')
        $parsed['avm/res/fabric/capacity'] | Should -BeExactly '10000000-0000-4000-8000-000000000006'
    }

    It 'accepts exactly 48 KiB and rejects one additional UTF-8 byte' {
        $exact = New-AvmTestSizedBicepClientIds -ByteCount 49152
        $json = ConvertTo-AvmBicepModuleClientIdJson -ClientIds $exact
        [Text.Encoding]::UTF8.GetByteCount($json) | Should -Be 49152
        $oversized = New-AvmTestSizedBicepClientIds -ByteCount 49153
        [Text.Encoding]::UTF8.GetByteCount((ConvertTo-Json -InputObject $oversized -Compress)) | Should -Be 49153
        { ConvertTo-AvmBicepModuleClientIdJson -ClientIds $oversized } | Should -Throw '*48 KB*'
    }

    It 'rejects incomplete, misbound, shared, or aliased identity outputs: <Case>' -ForEach @(
        @{ Case = 'missing module'; Edit = { param($v) $v.Remove('avm/res/fabric/capacity') } }
        @{ Case = 'extra module'; Edit = { param($v) $v['avm/res/new/service'] = $v['avm/res/fabric/capacity'] } }
        @{ Case = 'wrong tenant'; Edit = { param($v) $v['avm/res/fabric/capacity'].tenant_id = '90000000-0000-4000-8000-000000000001' } }
        @{ Case = 'wrong resource'; Edit = { param($v) $v['avm/res/fabric/capacity'].identity_resource_id = '/subscriptions/foreign/identity' } }
        @{ Case = 'malformed client'; Edit = { param($v) $v['avm/res/fabric/capacity'].client_id = 'invalid' } }
        @{ Case = 'controller'; Edit = { param($v) $v['avm/res/fabric/capacity'].client_id = '10000000-0000-4000-8000-000000000002' } }
        @{ Case = 'shared Bicep identity'; Edit = { param($v) $v['avm/res/fabric/capacity'].client_id = '10000000-0000-4000-8000-000000000004' } }
        @{ Case = 'duplicate client'; Edit = { param($v) $v['avm/res/fabric/capacity'].client_id = $v['avm/res/storage/storage-account'].client_id } }
        @{ Case = 'extra fields'; Edit = { param($v) $v['avm/res/fabric/capacity'].unexpected = 'value' } }
    ) {
        & $Edit $script:identities
        { ConvertTo-AvmBicepIdentityMapping -Identities $script:identities -ModulePaths @($script:modules.Keys) -Settings $script:settings } |
            Should -Throw
    }

    It 'permits only additive publication and normalizes GUID casing without rebinding' {
        $mapping = ConvertTo-AvmBicepIdentityMapping -Identities $script:identities -ModulePaths @($script:modules.Keys) -Settings $script:settings
        $existing = '{"avm/res/fabric/capacity":"10000000-0000-4000-8000-000000000006"}'
        { Assert-AvmBicepModuleMappingExtension -ExistingJson $existing -ClientIds $mapping } | Should -Not -Throw
        $mapping.Remove('avm/res/fabric/capacity')
        { Assert-AvmBicepModuleMappingExtension -ExistingJson $existing -ClientIds $mapping } | Should -Throw '*removed or retargeted*'
        $mapping['avm/res/fabric/capacity'] = '90000000-0000-4000-8000-000000000006'
        { Assert-AvmBicepModuleMappingExtension -ExistingJson $existing -ClientIds $mapping } | Should -Throw '*removed or retargeted*'
    }

    It 'accepts a tenant rotation only when the old client is absent and the applied client is present' {
        $path = 'avm/res/fabric/capacity'
        $oldClient = '90000000-0000-4000-8000-000000000006'
        $newClient = '10000000-0000-4000-8000-000000000006'
        Mock Get-AvmBicepCurrentTenantClientIds {
            param($ClientIds)
            @($ClientIds | Sort-Object -CaseSensitive) | Should -Be @($oldClient, $newClient | Sort-Object -CaseSensitive)
            $newClient
        }.GetNewClosure()

        {
            Assert-AvmBicepModuleMappingExtension -ExistingJson (ConvertTo-AvmBicepModuleClientIdJson -ClientIds @{
                $path = $oldClient
            }) -ClientIds @{ $path = $newClient } -Settings $script:settings
        } | Should -Not -Throw
        Should -Invoke Get-AvmBicepCurrentTenantClientIds -Exactly 1
    }

    It 'rejects a tenant-rotation retarget when any old client is still present in the tenant' {
        $oldClients = [ordered]@{
            'avm/res/fabric/capacity' = '90000000-0000-4000-8000-000000000006'
            'avm/res/storage/storage-account' = '90000000-0000-4000-8000-000000000016'
        }
        $newClients = [ordered]@{
            'avm/res/fabric/capacity' = '10000000-0000-4000-8000-000000000006'
            'avm/res/storage/storage-account' = '10000000-0000-4000-8000-000000000016'
        }
        Mock Get-AvmBicepCurrentTenantClientIds {
            @($oldClients['avm/res/storage/storage-account']) + @($newClients.Values)
        }.GetNewClosure()

        {
            Assert-AvmBicepModuleMappingExtension `
                -ExistingJson (ConvertTo-AvmBicepModuleClientIdJson -ClientIds $oldClients) `
                -ClientIds $newClients -Settings $script:settings
        } | Should -Throw '*removed or retargeted*'
    }

    It 'reads batched Graph service-principal evidence with the pinned BAMI controller' {
        $oldClient = '90000000-0000-4000-8000-000000000006'
        $newClient = '10000000-0000-4000-8000-000000000006'
        $script:graphRequest = $null
        Mock Invoke-RepositorySyncProcess {
            param($Command, $Arguments)
            $Command | Should -BeExactly 'az'
            if ($Arguments[0] -ceq 'account') {
                return [pscustomobject]@{
                    ExitCode = 0
                    StdOut = ConvertTo-Json -Compress -InputObject @{
                        tenantId = $script:settings.TEST_BAMI_TENANT_ID
                        user = @{ type = 'servicePrincipal'; name = $script:settings.TEST_BAMI_CONTROLLER_CLIENT_ID }
                    }
                    StdErr = ''
                }
            }
            $Arguments | Should -Contain 'https://graph.microsoft.com/v1.0/$batch'
            $bodyIndex = [array]::IndexOf($Arguments, '--body') + 1
            $script:graphRequest = Get-Content -LiteralPath $Arguments[$bodyIndex].Substring(1) -Raw |
                ConvertFrom-Json -AsHashtable
            $responses = @(
                foreach ($request in $script:graphRequest.requests) {
                    $values = [object[]]@()
                    if ($request.url -like "*$newClient*") {
                        $values = [object[]]@(@{ appId = $newClient })
                    }
                    @{
                        id = $request.id
                        status = 200
                        body = @{ value = $values }
                    }
                }
            )
            [pscustomobject]@{
                ExitCode = 0
                StdOut = ConvertTo-Json -Compress -Depth 6 -InputObject @{ responses = $responses }
                StdErr = ''
            }
        }

        $present = @(Get-AvmBicepCurrentTenantClientIds `
            -ClientIds @($oldClient, $newClient) -Settings $script:settings)

        $present | Should -Be @($newClient)
        $script:graphRequest.requests | Should -HaveCount 2
        @($script:graphRequest.requests.url | Where-Object { $_ -clike '*servicePrincipals?*appId*' }) |
            Should -HaveCount 2
        Should -Invoke Invoke-RepositorySyncProcess -Exactly 2
    }

    It 'permits a retarget only to the exact configured existing identity client' {
        $existing = '{"avm/ptn/lz/sub-vending":"10000000-0000-4000-8000-000000000006"}'
        $shared = '90000000-0000-4000-8000-000000000006'
        { Assert-AvmBicepModuleMappingExtension -ExistingJson $existing -ClientIds @{ 'avm/ptn/lz/sub-vending' = $shared } `
                -ExistingIdentityClientIds @{ 'avm/ptn/lz/sub-vending' = $shared } } | Should -Not -Throw
        { Assert-AvmBicepModuleMappingExtension -ExistingJson $existing -ClientIds @{ 'avm/ptn/lz/sub-vending' = '90000000-0000-4000-8000-000000000007' } `
                -ExistingIdentityClientIds @{ 'avm/ptn/lz/sub-vending' = $shared } } | Should -Throw '*removed or retargeted*'
        { Assert-AvmBicepModuleMappingExtension -ExistingJson $existing -ClientIds @{ 'avm/ptn/lz/sub-vending' = $shared } `
                -ExistingIdentityClientIds @{ 'avm/res/fabric/capacity' = $shared } } | Should -Throw '*removed or retargeted*'
        { Assert-AvmBicepModuleMappingExtension -ExistingJson $existing -ClientIds @{} `
                -ExistingIdentityClientIds @{ 'avm/ptn/lz/sub-vending' = $shared } } | Should -Throw '*removed or retargeted*'
    }

    It 'accepts an empty existing mapping for first publication' {
        { Assert-AvmBicepModuleMappingExtension -ExistingJson '{}' -ClientIds @{
                'avm/res/fabric/capacity' = '10000000-0000-4000-8000-000000000006'
            } } | Should -Not -Throw
    }

    It 'does not overwrite malformed or duplicate existing JSON: <Existing>' -ForEach @(
        @{ Existing = '[]' }
        @{ Existing = '{"avm/res/fabric/capacity":"invalid"}' }
        @{ Existing = '{"avm/res/fabric/capacity":"10000000-0000-4000-8000-000000000006","avm/res/fabric/capacity":"10000000-0000-4000-8000-000000000016"}' }
    ) {
        { Assert-AvmBicepModuleMappingExtension -ExistingJson $Existing -ClientIds @{ 'avm/res/fabric/capacity' = '10000000-0000-4000-8000-000000000006' } } |
            Should -Throw
    }
}

Describe 'Bicep module identity rename evidence' {
    BeforeEach {
        Mock Get-AvmBicepIdentityPublicationContext {
            [ordered]@{
                repositoryId = '1239632211'
                workflowRef = 'Azure/azure-verified-modules-tools/.github/workflows/repository-management-monorepo-identities.yml@refs/heads/main'
                commit = '0123456789012345678901234567890123456789'
                runId = '123456789'
                runAttempt = '1'
            }
        }
        $script:settings = Get-AvmBamiSettings -Values (New-AvmTestBamiSettings)
        $script:migration = New-AvmTestBicepIdentityMigration
        $script:mapping = ConvertTo-AvmBicepIdentityMapping -Identities $script:migration.after `
            -ModulePaths @($script:migration.after.Keys) -Settings $script:settings
    }

    It 'accepts a partial rename without requiring unchanged modules in its before and after evidence' {
        $script:migration.before.Remove('avm/res/storage/storage-account')
        $script:migration.after.Remove('avm/res/storage/storage-account')
        $previous = ConvertFrom-AvmBicepIdentityMigration -Migration $script:migration -ClientIds $script:mapping -Settings $script:settings
        $previous.Count | Should -Be 1
        $previous['avm/res/fabric/capacity'] | Should -BeExactly '10000000-0000-4000-8000-000000000106'
    }

    It 'rejects untyped, additional or misbound migration evidence: <Case>' -ForEach @(
        @{ Case = 'string version'; Edit = { param($m) $m.schemaVersion = '1' } }
        @{ Case = 'floating version'; Edit = { param($m) $m.schemaVersion = [double]1 } }
        @{ Case = 'additional field'; Edit = { param($m) $m.approved = $true } }
        @{ Case = 'additional context'; Edit = { param($m) $m.context.approved = $true } }
        @{ Case = 'current rather than legacy before resource'; Edit = { param($m) $m.before['avm/res/fabric/capacity'].identity_resource_id = $m.after['avm/res/fabric/capacity'].identity_resource_id } }
        @{ Case = 'duplicate previous client'; Edit = { param($m) $m.before['avm/res/fabric/capacity'].client_id = $m.before['avm/res/storage/storage-account'].client_id } }
        @{ Case = 'different after module'; Edit = { param($m)
            $m.after['avm/res/new/module'] = $m.after['avm/res/fabric/capacity']
            $m.after.Remove('avm/res/fabric/capacity')
        } }
    ) {
        & $Edit $script:migration
        { ConvertFrom-AvmBicepIdentityMigration -Migration $script:migration -ClientIds $script:mapping -Settings $script:settings } |
            Should -Throw
    }

    It 'rejects reuse of an old client anywhere in a matching proposed mapping' {
        $oldClient = $script:migration.before['avm/res/fabric/capacity'].client_id
        $script:migration.after['avm/res/storage/storage-account'].client_id = $oldClient
        $script:mapping['avm/res/storage/storage-account'] = $oldClient
        { ConvertFrom-AvmBicepIdentityMigration -Migration $script:migration -ClientIds $script:mapping -Settings $script:settings } |
            Should -Throw '*stale or reused IDs*'
    }
}

Describe 'Bicep preview identity retirement evidence' {
    BeforeEach {
        Mock Get-AvmBicepIdentityPublicationContext {
            [ordered]@{
                repositoryId = '1239632211'
                workflowRef = 'Azure/azure-verified-modules-tools/.github/workflows/repository-management-monorepo-identities.yml@refs/heads/main'
                commit = '0123456789012345678901234567890123456789'
                runId = '123456789'
                runAttempt = '1'
            }
        }
        $script:settings = Get-AvmBamiSettings -Values (New-AvmTestBamiSettings)
        $script:retirement = [ordered]@{
            schemaVersion = 1
            context = Get-AvmBicepIdentityPublicationContext
            before = [ordered]@{}
            after = [ordered]@{}
            retired = [ordered]@{ 'avm/res/new/service' = '10000000-0000-4000-8000-000000000116' }
        }
        $script:clientIds = [ordered]@{ 'avm/res/fabric/capacity' = '10000000-0000-4000-8000-000000000006' }
    }

    It 'allows removal only when run-bound evidence matches the previously published preview client' {
        $existing = '{"avm/res/new/service":"10000000-0000-4000-8000-000000000116","avm/res/fabric/capacity":"10000000-0000-4000-8000-000000000006"}'
        {
            Assert-AvmBicepModuleMappingExtension -ExistingJson $existing -ClientIds $script:clientIds `
                -IdentityMigration $script:retirement -Settings $script:settings
        } | Should -Not -Throw
    }

    It 'rejects missing, mismatched, or still-published retirement bindings' {
        $existing = '{"avm/res/new/service":"10000000-0000-4000-8000-000000000116"}'
        {
            Assert-AvmBicepModuleMappingExtension -ExistingJson $existing -ClientIds $script:clientIds `
                -IdentityMigration $script:retirement -Settings $script:settings
        } | Should -Not -Throw
        {
            Assert-AvmBicepModuleMappingExtension `
                -ExistingJson '{"avm/res/fabric/capacity":"10000000-0000-4000-8000-000000000006"}' `
                -ClientIds $script:clientIds `
                -IdentityMigration $script:retirement -Settings $script:settings
        } | Should -Throw '*previously published client ID*'
        $wrongExisting = '{"avm/res/new/service":"10000000-0000-4000-8000-000000000117"}'
        {
            Assert-AvmBicepModuleMappingExtension -ExistingJson $wrongExisting -ClientIds $script:clientIds `
                -IdentityMigration $script:retirement -Settings $script:settings
        } | Should -Throw '*previously published client ID*'
        $script:clientIds['avm/res/new/service'] = $script:retirement.retired['avm/res/new/service']
        {
            Assert-AvmBicepModuleMappingExtension -ExistingJson $existing -ClientIds $script:clientIds `
                -IdentityMigration $script:retirement -Settings $script:settings
        } | Should -Throw '*absent from the proposed mapping*'
    }
}

Describe 'Bicep identity saved-plan ownership guard' {
    BeforeEach {
        $script:settings = Get-AvmBamiSettings -Values (New-AvmTestBamiSettings)
        $script:modules = New-AvmTestBicepIdentityModules
        $script:context = New-AvmTestBicepIdentityContext
        $script:plan = New-AvmTestBicepIdentityPlan -KnownClient
        $script:guard = @{
            Plan = $script:plan; Settings = $script:settings; Modules = $script:modules; Context = $script:context
        }
    }

    It 'accepts both existing identities and new identities with explicitly unknown outputs' -ForEach @($true, $false) {
        $script:guard.Plan = New-AvmTestBicepIdentityPlan -KnownClient:$_
        { Assert-AvmBicepIdentityPlan @script:guard } | Should -Not -Throw
    }

    It 'rebinds a dedicated identity while only the original bootstrap consumer owns memberships' {
        $paths = @($script:modules.Keys)
        $bootstrap = @{
            name = 'id-avm-subscription-vending'
            resource_id = "/subscriptions/$($script:settings.TEST_BAMI_ADMIN_SUBSCRIPTION_ID)/resourceGroups/rg-avm-managed-identities/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-avm-subscription-vending"
            client_id = '10000000-0000-4000-8000-000000000036'
            principal_id = '10000000-0000-4000-8000-000000000037'
        }
        $script:guard.ExistingIdentities = @{
            $paths[0] = $bootstrap + @{ manage_entra_groups = $true }
            $paths[1] = $bootstrap + @{ manage_entra_groups = $false }
        }
        for ($i = 0; $i -lt $paths.Count; $i++) {
            $path = $paths[$i]
            $module = $script:plan.planned_values.root_module.child_modules[$i]
            $data = $script:plan.prior_state.values.root_module.child_modules[$i]
            $data.resources += @{
                address = "$($module.address).data.azapi_resource.existing_identity[0]"; mode = 'data'; type = 'azapi_resource'
                values = @{ id = $bootstrap.resource_id; output = @{ properties = @{
                    tenantId = $script:settings.TEST_BAMI_TENANT_ID
                    clientId = $bootstrap.client_id; principalId = $bootstrap.principal_id
                } } }
            }
            $key = Get-AvmBicepExistingIdentityFederationKey -ModulePath $path -ManageEntraGroups ($i -eq 0)
            $module.resources = @(
                foreach ($resource in $module.resources) {
                    $change = @($script:plan.resource_changes | Where-Object address -CEQ $resource.address)[0]
                    $old = $change.change.after
                    if ($i -eq 1 -or $resource.address.EndsWith('.identity[0]', [StringComparison]::Ordinal)) {
                        if ($i -eq 0) {
                            $script:plan.resource_changes = @($script:plan.resource_changes | Where-Object address -CNE $resource.address)
                        }
                        else {
                            $change.change = @{ actions = @('delete'); before = $old; after = $null }
                        }
                        continue
                    }
                    $new = $old.Clone()
                    if ($resource.type -ceq 'azapi_resource') {
                        $new.parent_id = $bootstrap.resource_id
                        $new.name = $old.name.Replace((Get-AvmBicepModuleIdentityName -ModulePath $path), "$($bootstrap.name)-$key")
                        $new.id = "$($bootstrap.resource_id)/federatedIdentityCredentials/$($new.name)"
                    }
                    else {
                        $new.member_object_id = $bootstrap.principal_id
                    }
                    $change.change = if ($i -eq 0) { @{ actions = @('no-op'); before = $new; after = $new } }
                    else { @{ actions = @('delete', 'create'); before = $old; after = $new } }
                    $resource.values = $new
                    $resource
                }
            )
        }
        $ownerPath = $paths[0]
        $ownerAddress = "module.bicep[`"$ownerPath`"]"
        $ownerFederationName = "$($bootstrap.name)-$(Get-AvmBicepExistingIdentityFederationKey -ModulePath $ownerPath -ManageEntraGroups $true)"
        $retiredRegistry = New-AvmTestRetiredBicepRegistryFederationChange -ModuleAddress $ownerAddress `
            -IdentityName $ownerFederationName -IdentityId $bootstrap.resource_id
        $script:plan.resource_changes += $retiredRegistry
        { Assert-AvmBicepIdentityPlan @script:guard } | Should -Not -Throw
        $retiredRegistry.change.before.parent_id = '/foreign/identity'
        { Assert-AvmBicepIdentityPlan @script:guard } | Should -Throw
        $retiredRegistry.change.before.parent_id = $bootstrap.resource_id
        $script:guard.ExistingIdentities[$paths[1]].manage_entra_groups = $true
        { Assert-AvmBicepIdentityPlan @script:guard } | Should -Throw '*exactly one group owner*'
    }

    It 'accepts a preview identity using the same workflow family as main' {
        $previewPath = 'avm/res/new/service'
        $modules = [ordered]@{}
        foreach ($path in $script:modules.Keys) { $modules[$path] = $script:modules[$path] }
        $modules[$previewPath] = @('avm-test-entra-readers', 'avm-test-management-group-owners')
        $pullRequestNumbers = [ordered]@{ $previewPath = @('120') }
        $script:guard.Modules = $modules
        $script:guard.MainModulePaths = @($script:modules.Keys)
        $script:guard.PullRequestNumbers = $pullRequestNumbers
        $script:guard.Plan = New-AvmTestBicepIdentityPlan -KnownClient -Modules $modules

        { Assert-AvmBicepIdentityPlan @script:guard } | Should -Not -Throw

        $credential = @($script:guard.Plan.resource_changes | Where-Object {
                $_.address -ceq "module.bicep[`"$previewPath`"].azapi_resource.federated_credentials[`"bicep-registry-workflow`"]"
            })[0]
        $credential.change.after.body.properties.claimsMatchingExpression.value |
            Should -Match ([regex]::Escape('bicep-module-*.yml@*'))
    }

    It 'rejects unexpected identity tags and a broadened reusable workflow pattern' {
        $previewPath = 'avm/res/new/service'
        $modules = [ordered]@{}
        foreach ($path in $script:modules.Keys) { $modules[$path] = $script:modules[$path] }
        $modules[$previewPath] = @('avm-test-entra-readers')
        $pullRequestNumbers = [ordered]@{ $previewPath = @('120') }
        $script:guard.Modules = $modules
        $script:guard.MainModulePaths = @($script:modules.Keys)
        $script:guard.PullRequestNumbers = $pullRequestNumbers
        $script:guard.Plan = New-AvmTestBicepIdentityPlan -KnownClient -Modules $modules
        $previewAddress = "module.bicep[`"$previewPath`"]"
        $identity = @($script:guard.Plan.planned_values.root_module.child_modules |
            Where-Object address -CEQ $previewAddress)[0].resources |
            Where-Object address -CEQ "$previewAddress.azapi_resource.identity[0]"
        $identity.values.body.tags = @{ foreign = 'tag' }
        { Assert-AvmBicepIdentityPlan @script:guard } | Should -Throw '*identity tags*'

        $script:guard.Plan = New-AvmTestBicepIdentityPlan -KnownClient -Modules $modules
        $credential = @($script:guard.Plan.resource_changes | Where-Object {
                $_.address -ceq "$previewAddress.azapi_resource.federated_credentials[`"bicep-registry-workflow`"]"
            })[0]
        $credential.change.after.body.properties.claimsMatchingExpression.value =
            $credential.change.after.body.properties.claimsMatchingExpression.value.Replace('bicep-module-*.yml', '*.yml')
        { Assert-AvmBicepIdentityPlan @script:guard } | Should -Throw '*Candidate federation*'
    }

    It 'allows removing the legacy preview tag without replacing the identity' {
        $previewPath = 'avm/res/new/service'
        $modules = [ordered]@{}
        foreach ($path in $script:modules.Keys) { $modules[$path] = $script:modules[$path] }
        $modules[$previewPath] = @('avm-test-entra-readers')
        $script:guard.Modules = $modules
        $script:guard.MainModulePaths = @($script:modules.Keys)
        $script:guard.PullRequestNumbers = @{ $previewPath = @('120') }
        $script:guard.Plan = New-AvmTestBicepIdentityPlan -KnownClient -Modules $modules
        $address = "module.bicep[`"$previewPath`"].azapi_resource.identity[0]"
        $change = @($script:guard.Plan.resource_changes | Where-Object address -CEQ $address)[0]
        $change.change.before = $change.change.after | ConvertTo-Json -Depth 20 | ConvertFrom-Json -AsHashtable
        $change.change.before.body.tags = @{ 'avm-bicep-identity-scope' = 'pull-request' }
        $change.change.actions = @('update')

        { Assert-AvmBicepIdentityPlan @script:guard } | Should -Not -Throw
    }

    It 'retires a removed module with its exact identity and federation <When>' -ForEach @(
        @{ When = 'before restricted rollout'; Restricted = $false; Broad = $true; Expected = $false }
        @{ When = 'after restricted rollout'; Restricted = $true; Broad = $false; Expected = $true }
        @{ When = 'during rollout'; Restricted = $true; Broad = $true; Expected = $true }
    ) {
        $previewPath = 'avm/res/new/service'
        $modules = [ordered]@{}
        foreach ($path in $script:modules.Keys) { $modules[$path] = $script:modules[$path] }
        $modules[$previewPath] = @('avm-test-entra-readers')
        $plan = New-AvmTestBicepIdentityPlan -KnownClient -Modules $modules
        $previewAddress = "module.bicep[`"$previewPath`"]"
        if (-not $Restricted) {
            $plan.resource_changes = @($plan.resource_changes | Where-Object address -CNE "$previewAddress.azapi_resource.federated_credentials[`"bicep-registry-workflow`"]")
        }
        if ($Broad) {
            $identity = @($plan.planned_values.root_module.child_modules |
                Where-Object address -CEQ $previewAddress)[0].resources |
                Where-Object address -CEQ "$previewAddress.azapi_resource.identity[0]"
            $plan.resource_changes += New-AvmTestRetiredBicepRegistryFederationChange -ModuleAddress $previewAddress `
                -IdentityName $identity.values.name -IdentityId $identity.values.id
        }
        foreach ($change in $plan.resource_changes | Where-Object { $_.address.StartsWith("$previewAddress.", [StringComparison]::Ordinal) }) {
            if ((@($change.change.actions) -join ',') -ceq 'delete') { continue }
            $change.change.before = $change.change.after
            $change.change.after = $null
            $change.change.actions = @('delete')
        }
        $plan.planned_values.root_module.child_modules = @(
            $plan.planned_values.root_module.child_modules | Where-Object address -CNE $previewAddress
        )
        $script:guard.Plan = $plan
        $script:guard.Modules = $script:modules
        $script:guard.MainModulePaths = @($script:modules.Keys)
        $script:guard.PullRequestNumbers = @{}

        $retire = {
            Get-AvmBicepModuleRetirements -Plan $plan -Settings $script:settings -Context $script:context `
                -Modules $script:modules -MainModulePaths $script:guard.MainModulePaths
        }
        if (-not $Expected) {
            { & $retire } | Should -Throw '*full identity and module federation resource set*'
            return
        }
        $retired = & $retire
        $retired[$previewPath] | Should -BeExactly '10000000-0000-4000-8000-000000000026'
        { Assert-AvmBicepIdentityPlan @script:guard } | Should -Not -Throw

        $identity = @($plan.resource_changes | Where-Object address -CEQ "$previewAddress.azapi_resource.identity[0]")[0]
        $identity.change.before.body.tags = @{ 'avm-bicep-identity-scope' = 'pull-request' }
        { Get-AvmBicepModuleRetirements -Plan $plan -Settings $script:settings -Context $script:context `
                -Modules $script:modules -MainModulePaths $script:guard.MainModulePaths } |
            Should -Not -Throw
        $identity.change.before.body.tags = @{ 'unrelated-tag' = 'value' }
        { Get-AvmBicepModuleRetirements -Plan $plan -Settings $script:settings -Context $script:context `
                -Modules $script:modules -MainModulePaths $script:guard.MainModulePaths } |
            Should -Not -Throw
        $identity.change.before.name = 'foreign-identity'
        { Get-AvmBicepModuleRetirements -Plan $plan -Settings $script:settings -Context $script:context `
                -Modules $script:modules -MainModulePaths $script:guard.MainModulePaths } |
            Should -Throw '*verified BAMI-owned identity*'
    }

    It 'accepts only the verified legacy hashed module identity transition: known outputs <_>' -ForEach @($true, $false) {
        $script:guard.Plan = New-AvmTestBicepIdentityPlan -NamingMigration -KnownClient:$_
        { Assert-AvmBicepIdentityPlan @script:guard } | Should -Not -Throw
        $previous = Assert-AvmBicepIdentityPlan @script:guard -PassThru
        $previous.Count | Should -Be 2
        $previous['avm/res/storage/storage-account'].identity_resource_id |
            Should -BeLike '*/id-avm-bicep-avm-res-storage-storage-account-3ecbb5ba'
        $previous['avm/res/storage/storage-account'].client_id | Should -BeExactly '10000000-0000-4000-8000-000000000116'
        $previous['avm/res/storage/storage-account'].Count | Should -Be 3
    }

    It 'rejects a forged old module path, hash, tenant or client during replacement: <Case>' -ForEach @(
        @{ Case = 'different module'; Edit = { param($p) $p.resource_changes[0].change.before.name = 'id-avm-bicep-avm-res-storage-storage-account-3ecbb5ba' } }
        @{ Case = 'different hash'; Edit = { param($p) $p.resource_changes[0].change.before.name = 'id-avm-bicep-avm-res-fabric-capacity-00000000' } }
        @{ Case = 'another tenant'; Edit = { param($p) $p.resource_changes[0].change.before.output.properties.tenantId = '90000000-0000-4000-8000-000000000001' } }
        @{ Case = 'shared client'; Edit = { param($p) $p.resource_changes[0].change.before.output.properties.clientId = '10000000-0000-4000-8000-000000000004' } }
        @{ Case = 'another caller'; Edit = { param($p) $p.resource_changes[3].change.before.body.properties.claimsMatchingExpression.value += ':untrusted' } }
    ) {
        $script:guard.Plan = New-AvmTestBicepIdentityPlan -NamingMigration
        & $Edit $script:guard.Plan
        { Assert-AvmBicepIdentityPlan @script:guard } | Should -Throw
    }

    It 'checks flattened-name uniqueness independently of discovery before examining a plan' {
        $script:guard.Modules = @{ 'avm/res/a-b/c' = @(); 'avm/res/a/b-c' = @() }
        { Assert-AvmBicepIdentityPlan @script:guard } | Should -Throw '*unique identity names*'
    }

    It 'retains only one restricted registry credential alongside validation' {
        foreach ($module in $script:plan.planned_values.root_module.child_modules) {
            $path = [regex]::Match($module.address, '^module\.bicep\["([^"]+)"\]$').Groups[1].Value
            $credentials = @($module.resources | Where-Object { $_.values['type'] -like '*/federatedIdentityCredentials@*' })
            @($credentials.values.name | Select-Object -Unique) | Should -HaveCount 2
            $staged = @($credentials | Where-Object { $_.address.EndsWith('.azapi_resource.federated_credentials["bicep-registry-workflow"]') })[0]
            $staged.values.type |
                Should -BeExactly 'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials@2025-01-31-preview'
            $staged.values.body.properties.ContainsKey('subject') | Should -BeFalse
            $staged.values.body.properties.claimsMatchingExpression.languageVersion | Should -Be 1
            $staged.values.body.properties.claimsMatchingExpression.value | Should -BeExactly (
                "claims['sub'] matches 'repository_owner_id:6844498:repository_id:447791597:environment:avm-validation' and " +
                "claims['job_workflow_ref'] matches 'Azure/azure-verified-modules-tools/.github/workflows/bicep-module-*.yml@*' and " +
                "claims['repository_id'] eq '447791597' and claims['repository_owner_id'] eq '6844498'"
            )
            $tools = @($credentials | Where-Object { $_.address.EndsWith('.azapi_resource.federated_credentials["validation"]') })[0]
            $tools.values.body.properties.claimsMatchingExpression.value |
                Should -BeExactly "claims['sub'] matches 'repository_owner_id:6844498:repository_id:1239632211:environment:avm-validation' and claims['repository_id'] eq '1239632211' and claims['repository_owner_id'] eq '6844498'"
            @($credentials | Where-Object { $_.address.EndsWith('.azapi_resource.federated_credentials["bicep-registry"]') }) |
                Should -HaveCount 0
        }
    }

    It 'accepts adding only registry federation without replacing existing identities, memberships or credentials' {
        foreach ($change in $script:plan.resource_changes) {
            if ($change.address.EndsWith('.azapi_resource.federated_credentials["bicep-registry-workflow"]')) {
                $change.change.before = $null
                $change.change.actions = @('create')
            }
        }
        { Assert-AvmBicepIdentityPlan @script:guard } | Should -Not -Throw
        @($script:plan.resource_changes | Where-Object { $_.change.actions -contains 'create' }) | Should -HaveCount 2
        @($script:plan.resource_changes | Where-Object { $_.change.actions -contains 'delete' }) | Should -HaveCount 0
    }

    It 'allows deleting only verified obsolete caller federation: <Ref>' -ForEach @(
        @{ Key = 'module-avm-validation'; Suffix = ''; Ref = 'refs/heads/main' }
        @{ Key = 'module-avm-validation-pr-120'; Suffix = '-pr-120'; Ref = 'refs/pull/120/merge' }
    ) {
        $script:guard.Plan = New-AvmTestBicepIdentityPlan -KnownClient
        $current = @($script:guard.Plan.resource_changes | Where-Object {
                $_.address -ceq 'module.bicep["avm/res/fabric/capacity"].azapi_resource.federated_credentials["bicep-registry-workflow"]'
            })[0]
        $legacy = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $current -Depth 100) -AsHashtable
        $legacy.address = "module.bicep[`"avm/res/fabric/capacity`"].azapi_resource.federated_credentials[`"$Key`"]"
        $legacy.change.actions = @('delete')
        $legacy.change.after = $null
        $legacy.change.before.name = "id-test-bicep-avm-res-fabric-capacity-fic-m-avm-validation$Suffix"
        $legacy.change.before.id = "$($legacy.change.before.parent_id)/federatedIdentityCredentials/$($legacy.change.before.name)"
        $legacy.change.before.body.properties.claimsMatchingExpression.value = Get-AvmBamiModuleFederationExpression `
            -RepositoryOwnerId $script:context.OrganizationId -RepositoryId $script:context.RepositoryId -Environment 'avm-validation' `
            -JobWorkflowPath 'Azure/bicep-registry-modules/.github/workflows/avm.template.module.deployment.yml' `
            -WorkflowRef "Azure/bicep-registry-modules/.github/workflows/avm.res.fabric.capacity.yml@$Ref"
        $script:guard.Plan.resource_changes += $legacy

        { Assert-AvmBicepIdentityPlan @script:guard } | Should -Not -Throw
        $legacy.change.before.parent_id = '/foreign/identity'
        { Assert-AvmBicepIdentityPlan @script:guard } | Should -Throw
    }

    It 'accepts only an exact delete of the retired broad registry credential: <Legacy>' -ForEach @(
        @{ Legacy = $false }
        @{ Legacy = $true }
    ) {
        $moduleAddress = 'module.bicep["avm/res/fabric/capacity"]'
        $identity = @($script:plan.planned_values.root_module.child_modules[0].resources |
            Where-Object address -CEQ "$moduleAddress.azapi_resource.identity[0]")[0].values
        $script:plan.resource_changes += New-AvmTestRetiredBicepRegistryFederationChange `
            -ModuleAddress $moduleAddress -IdentityName $identity.name -IdentityId $identity.id -Legacy:$Legacy

        { Assert-AvmBicepIdentityPlan @script:guard } | Should -Not -Throw
    }

    It 'rejects a nonexact retired broad registry credential: <Case>' -ForEach @(
        @{ Case = 'create'; Edit = { param($change) $change.change.actions = @('create'); $change.change.after = $change.change.before; $change.change.before = $null } }
        @{ Case = 'update'; Edit = { param($change) $change.change.actions = @('update'); $change.change.after = $change.change.before } }
        @{ Case = 'replacement'; Edit = { param($change) $change.change.actions = @('delete', 'create'); $change.change.after = $change.change.before } }
        @{ Case = 'import'; Edit = { param($change) $change.change.importing = @{ id = $change.change.before.id } } }
        @{ Case = 'state move'; Edit = { param($change) $change.previous_address = $change.address } }
        @{ Case = 'foreign parent'; Edit = { param($change) $change.change.before.parent_id = '/foreign/identity' } }
        @{ Case = 'foreign name'; Edit = { param($change) $change.change.before.name = 'foreign-credential' } }
        @{ Case = 'foreign ID'; Edit = { param($change) $change.change.before.id = '/foreign/credential' } }
        @{ Case = 'foreign claims'; Edit = { param($change) $change.change.before.body.properties.claimsMatchingExpression.value = "claims['sub'] matches '*'" } }
    ) {
        $moduleAddress = 'module.bicep["avm/res/fabric/capacity"]'
        $identity = @($script:plan.planned_values.root_module.child_modules[0].resources |
            Where-Object address -CEQ "$moduleAddress.azapi_resource.identity[0]")[0].values
        $retired = New-AvmTestRetiredBicepRegistryFederationChange `
            -ModuleAddress $moduleAddress -IdentityName $identity.name -IdentityId $identity.id
        & $Edit $retired
        $script:plan.resource_changes += $retired

        { Assert-AvmBicepIdentityPlan @script:guard } | Should -Throw
    }

    It 'requires every desired credential: <_>' -ForEach @(
        'federated_credentials["bicep-registry-workflow"]', 'federated_credentials["validation"]'
    ) {
        $address = 'module.bicep["avm/res/fabric/capacity"].azapi_resource.' + $_
        $script:plan.resource_changes = @($script:plan.resource_changes | Where-Object address -CNE $address)
        $module = $script:plan.planned_values.root_module.child_modules[0]
        $module.resources = @($module.resources | Where-Object address -CNE $address)
        { Assert-AvmBicepIdentityPlan @script:guard } | Should -Throw '*complete dedicated repository identity*'
    }

    It 'rejects altered registry federation <Side>: <Case>' -ForEach @(
        foreach ($side in @('before', 'after', 'planned')) {
            foreach ($case in @(
                @{ Case = 'owner ID'; Edit = { param($v) $v.body.properties.claimsMatchingExpression.value = $v.body.properties.claimsMatchingExpression.value.Replace('6844498', '9999999') } }
                @{ Case = 'repository ID'; Edit = { param($v) $v.body.properties.claimsMatchingExpression.value = $v.body.properties.claimsMatchingExpression.value.Replace('447791597', '999999999') } }
                @{ Case = 'Tools credential substitution'; Edit = { param($v) $v.body.properties.claimsMatchingExpression.value = $v.body.properties.claimsMatchingExpression.value.Replace('447791597', '1239632211') } }
                @{ Case = 'environment'; Edit = { param($v) $v.body.properties.claimsMatchingExpression.value = $v.body.properties.claimsMatchingExpression.value.Replace('avm-validation', 'pr-check') } }
                @{ Case = 'issuer'; Edit = { param($v) $v.body.properties.issuer = 'https://untrusted.example' } }
                @{ Case = 'audience'; Edit = { param($v) $v.body.properties.audiences = @('different-audience') } }
                @{ Case = 'additional audience'; Edit = { param($v) $v.body.properties.audiences += 'different-audience' } }
                @{ Case = 'wildcard subject'; Edit = { param($v) $v.body.properties.claimsMatchingExpression.value = "claims['sub'] matches '*'" } }
                @{ Case = 'unconfigured workflow claim'; Edit = { param($v) $v.body.properties.claimsMatchingExpression.value += ':job_workflow_ref:Azure/tools/.github/workflows/run.yml@refs/heads/main' } }
                @{ Case = 'flexible expression'; Edit = { param($v)
                    $v.body.properties.claimsMatchingExpression = @{ languageVersion = 1; value = "claims['sub'] matches '*'" }
                } }
                @{ Case = 'different API'; Edit = { param($v) $v.type = $v.type.Replace('2025-01-31-preview', '2023-07-31-preview') } }
                @{ Case = 'credential name'; Edit = { param($v) $v.name = 'shared-registry-credential' } }
                @{ Case = 'foreign identity'; Edit = { param($v) $v.parent_id = '/foreign/identity' } }
                @{ Case = 'foreign resource ID'; Edit = { param($v) $v.id = '/foreign/credential' } }
            )) {
                @{ Side = $side; Case = $case.Case; Edit = $case.Edit }
            }
        }
    ) {
        $address = 'module.bicep["avm/res/fabric/capacity"].azapi_resource.federated_credentials["bicep-registry-workflow"]'
        $values = if ($Side -ceq 'planned') {
            @($script:plan.planned_values.root_module.child_modules[0].resources | Where-Object address -CEQ $address)[0].values
        }
        else {
            @($script:plan.resource_changes | Where-Object address -CEQ $address)[0].change[$Side]
        }
        & $Edit $values
        { Assert-AvmBicepIdentityPlan @script:guard } | Should -Throw '*Candidate federation*'
    }

    It 'requires existing registry federation as part of the proof for an old module identity during renaming' {
        $script:guard.Plan = New-AvmTestBicepIdentityPlan -NamingMigration
        foreach ($change in $script:guard.Plan.resource_changes) {
            if ($change.address.EndsWith('.azapi_resource.federated_credentials["bicep-registry-workflow"]')) {
                $change.change.before = $null
                $change.change.actions = @('create')
            }
        }
        { Assert-AvmBicepIdentityPlan @script:guard } | Should -Throw '*existing module federation*'
    }

    It 'does not enable registry environment federation outside the Bicep module scope' {
        {
            Assert-AvmBamiIdentityPlan -Plan $script:plan -Settings $script:settings `
                -Repository 'Azure/terraform-azurerm-avm-ptn-example-repo' -RepositoryId '1234' `
                -RepositoryOwnerId '6844498' -RepositorySyncRepositoryId '1239632211' `
                -JobWorkflowPath 'Azure/azure-verified-modules-tools/.github/workflows/terraform-module.yml' `
                -EntraGroupNames @() -BicepRegistryFederation
        } | Should -Throw '*restricted to dedicated Bicep module identities*'
    }

    It 'rejects incomplete, destructive, foreign, or widened plans: <Case>' -ForEach @(
        @{ Case = 'incomplete'; Edit = { param($p) $p.complete = $false } }
        @{ Case = 'errored'; Edit = { param($p) $p.errored = $true } }
        @{ Case = 'replacement'; Edit = { param($p) $p.resource_changes[0].change.actions = @('delete', 'create') } }
        @{ Case = 'missing module'; Edit = { param($p) $p.planned_values.root_module.child_modules = @($p.planned_values.root_module.child_modules[0]) } }
        @{ Case = 'removed module'; Edit = { param($p) $p.resource_changes += @{ address = 'module.bicep["avm/res/removed/module"].azapi_resource.identity'; mode = 'managed'; type = 'azapi_resource'; provider_name = 'registry.terraform.io/azure/azapi'; change = @{ actions = @('delete') } } } }
        @{ Case = 'shared identity'; Edit = { param($p) $p.planned_values.root_module.child_modules[0].resources[0].values.name = 'id-avm-bicep' } }
        @{ Case = 'foreign existing state'; Edit = { param($p) $p.resource_changes[0].change.before.id = '/shared/identity' } }
        @{ Case = 'foreign provider'; Edit = { param($p) $p.resource_changes[0].provider_name = 'registry.terraform.io/example/azapi' } }
        @{ Case = 'import'; Edit = { param($p) $p.resource_changes[0].change.importing = @{ id = '/foreign/identity' } } }
        @{ Case = 'unrestricted federation'; Edit = { param($p) $p.planned_values.root_module.child_modules[0].resources[-2].values.body.properties.claimsMatchingExpression.value = "claims['sub'] matches '*'" } }
        @{ Case = 'foreign workflow family'; Edit = {
                param($p)
                $credential = $p.planned_values.root_module.child_modules[0].resources |
                    Where-Object { $_.address.EndsWith('["bicep-registry-workflow"]', [StringComparison]::Ordinal) }
                $credential.values.body.properties.claimsMatchingExpression.value =
                    $credential.values.body.properties.claimsMatchingExpression.value.Replace('bicep-module-*', 'terraform-monorepo-*')
            } }
        @{ Case = 'wrong Graph tenant'; Edit = { param($p) $p.prior_state.values.root_module.child_modules[0].resources[1].values.tenant_id = '90000000-0000-4000-8000-000000000001' } }
        @{ Case = 'wrong group'; Edit = { param($p) $p.prior_state.values.root_module.child_modules[0].resources[2].values.display_name = 'foreign group' } }
        @{ Case = 'duplicate client'; Edit = { param($p) $p.planned_values.root_module.child_modules[1].resources[0].values.output.properties.clientId = '10000000-0000-4000-8000-000000000006' } }
        @{ Case = 'no data evidence'; Edit = { param($p) $p.Remove('prior_state') } }
        @{ Case = 'direct role assignment'; Edit = { param($p) $p.resource_changes += @{ address = 'module.bicep["avm/res/fabric/capacity"].azapi_resource.identity_role_assignment'; type = 'azapi_resource'; mode = 'managed'; provider_name = 'registry.terraform.io/azure/azapi'; change = @{ actions = @('delete') } } } }
    ) {
        & $Edit $script:plan
        { Assert-AvmBicepIdentityPlan @script:guard } | Should -Throw
    }

    It 'emits a sanitized diagnostic when rejecting an unexpected plan resource' {
        $secret = 'synthetic-secret-must-not-be-disclosed'
        $script:plan.resource_changes += @{
            address = 'module.bicep["avm/res/fabric/capacity"].azapi_resource.identity_role_assignment'
            mode = 'managed'
            type = 'azapi_resource'
            provider_name = 'registry.terraform.io/azure/azapi'
            change = @{
                actions = @('create')
                after = @{ secret = $secret }
            }
        }

        $captured = & {
            try {
                Assert-AvmBicepIdentityPlan @script:guard
            }
            catch {
                $_
            }
        } 6>&1

        $diagnostic = @($captured | Where-Object {
                $_ -is [System.Management.Automation.InformationRecord] -and
                ([string]$_.MessageData).StartsWith(
                    'Bicep plan rejection [unexpected-resource]:',
                    [System.StringComparison]::Ordinal
                )
            })
        $diagnostic | Should -HaveCount 1
        $diagnostic[0].MessageData | Should -BeExactly (
            'Bicep plan rejection [unexpected-resource]: ' +
            'address=module.bicep["avm/res/fabric/capacity"].azapi_resource.identity_role_assignment; ' +
            'mode=managed; type=azapi_resource; provider_name=registry.terraform.io/azure/azapi; actions=create.'
        )
        ($captured | Out-String) | Should -Not -Match $secret
    }

    It 'reports every rejected resource in plan order without disclosing raw values' {
        $previousAddress = 'synthetic-previous-address-must-not-be-disclosed'
        $secret = 'synthetic-secret-must-not-be-disclosed'
        $identity = $script:plan.resource_changes[0]
        $identity.previous_address = $previousAddress
        $script:plan.resource_changes += @(
            @{
                address = 'module.bicep["avm/res/fabric/capacity"].azapi_resource.identity_role_assignment'
                mode = 'managed'
                type = 'azapi_resource'
                provider_name = 'registry.terraform.io/azure/azapi'
                change = @{ actions = @('create'); after = @{ secret = $secret } }
            }
            @{
                address = 'module.bicep["avm/res/fabric/capacity"].azapi_resource.unapproved_user_assigned_identity'
                mode = 'managed'
                type = 'azapi_resource'
                provider_name = 'registry.terraform.io/azure/azapi'
                change = @{ actions = @('delete'); before = @{ secret = $secret } }
            }
        )

        $captured = & {
            try {
                Assert-AvmBicepIdentityPlan @script:guard
            }
            catch {
                $_
            }
        } 6>&1

        $diagnostics = @($captured | Where-Object {
                $_ -is [System.Management.Automation.InformationRecord] -and
                ([string]$_.MessageData).StartsWith('Bicep plan rejection [', [System.StringComparison]::Ordinal)
            } | ForEach-Object MessageData)
        $diagnostics | Should -HaveCount 3
        $diagnostics[0] | Should -BeExactly (
            'Bicep plan rejection [state-address-move]: ' +
            'address=module.bicep["avm/res/fabric/capacity"].azapi_resource.identity[0]; ' +
            'mode=managed; type=azapi_resource; provider_name=registry.terraform.io/azure/azapi; actions=no-op.'
        )
        $diagnostics[1] | Should -BeExactly (
            'Bicep plan rejection [unexpected-resource]: ' +
            'address=module.bicep["avm/res/fabric/capacity"].azapi_resource.identity_role_assignment; ' +
            'mode=managed; type=azapi_resource; provider_name=registry.terraform.io/azure/azapi; actions=create.'
        )
        $diagnostics[2] | Should -BeExactly (
            'Bicep plan rejection [unexpected-resource]: ' +
            'address=module.bicep["avm/res/fabric/capacity"].azapi_resource.unapproved_user_assigned_identity; ' +
            'mode=managed; type=azapi_resource; provider_name=registry.terraform.io/azure/azapi; actions=delete.'
        )
        ($captured | Out-String) | Should -Match 'may only manage dedicated identities'
        ($captured | Out-String) | Should -Not -Match $previousAddress
        ($captured | Out-String) | Should -Not -Match $secret
    }

    It 'continues rejecting forbidden dedicated identity and role operations: <Case>' -ForEach @(
        @{
            Case = 'user-assigned identity'
            Address = 'module.bicep["avm/res/fabric/capacity"].azapi_resource.unapproved_user_assigned_identity'
        }
        @{
            Case = 'role assignment'
            Address = 'module.bicep["avm/res/fabric/capacity"].azapi_resource.identity_role_assignment'
        }
    ) {
        $script:plan.resource_changes += @{
            address = $Address
            mode = 'managed'
            type = 'azapi_resource'
            provider_name = 'registry.terraform.io/azure/azapi'
            change = @{ actions = @('create') }
        }

        { Assert-AvmBicepIdentityPlan @script:guard } |
            Should -Throw '*may only manage dedicated identities*'
    }

    It 'allows only the exact unchanged dedicated identity state move' {
        $identity = $script:plan.resource_changes[0]
        $identity.previous_address = $identity.address.Replace('.identity[0]', '.identity')

        { Assert-AvmBicepIdentityPlan @script:guard } | Should -Not -Throw
    }

    It 'rejects incompatible dedicated identity state moves: <Case>' -ForEach @(
        @{
            Case = 'wrong source'
            Edit = { param($change, $guard) $change.previous_address = 'module.bicep["avm/res/fabric/capacity"].azapi_resource.identity[1]' }
        }
        @{
            Case = 'wrong destination'
            Edit = { param($change, $guard) $change.address = $change.address.Replace('.identity[0]', '.identity[1]') }
        }
        @{
            Case = 'cross module'
            Edit = { param($change, $guard) $change.previous_address = 'module.bicep["avm/res/storage/storage-account"].azapi_resource.identity' }
        }
        @{
            Case = 'provider mismatch'
            Edit = { param($change, $guard) $change.provider_name = 'registry.terraform.io/example/azapi' }
        }
        @{
            Case = 'type mismatch'
            Edit = { param($change, $guard) $change.type = 'azuread_group_member' }
        }
        @{
            Case = 'non-no-op action'
            Edit = { param($change, $guard) $change.change.actions = @('update') }
        }
        @{
            Case = 'importing'
            Edit = { param($change, $guard) $change.change.importing = @{ id = 'synthetic-import-must-not-be-disclosed' } }
        }
        @{
            Case = 'external identity path'
            Edit = { param($change, $guard) $guard['ExistingIdentities'] = @{ 'avm/res/fabric/capacity' = @{ name = 'shared-identity' } } }
        }
        @{
            Case = 'changed before or after attributes'
            Edit = { param($change, $guard) $change.change.after.name = 'changed-identity-name' }
        }
    ) {
        $identity = $script:plan.resource_changes[0]
        $identity.previous_address = $identity.address.Replace('.identity[0]', '.identity')
        & $Edit $identity $script:guard

        { Assert-AvmBicepIdentityPlan @script:guard } | Should -Throw
    }

    It 'classifies state address moves without disclosing either address' {
        $secret = 'synthetic-previous-address-must-not-be-disclosed'
        $script:plan.resource_changes[0].previous_address = $secret

        $captured = & {
            try {
                Assert-AvmBicepIdentityPlan @script:guard
            }
            catch {
                $_
            }
        } 6>&1

        $diagnostic = @($captured | Where-Object {
                $_ -is [System.Management.Automation.InformationRecord] -and
                ([string]$_.MessageData).StartsWith(
                    'Bicep plan rejection [state-address-move]:',
                    [System.StringComparison]::Ordinal
                )
            })
        $diagnostic | Should -HaveCount 1
        ($captured | Out-String) | Should -Not -Match $secret
    }

    It 'allows revoking only a membership belonging to the same dedicated principal' {
        $removed = @{
            address = 'module.bicep["avm/res/fabric/capacity"].azuread_group_member.test_permissions["retired group"]'
            mode = 'managed'; type = 'azuread_group_member'; provider_name = 'registry.terraform.io/hashicorp/azuread'
            change = @{
                actions = @('delete'); after = $null
                before = @{ group_object_id = '10000000-0000-4000-8000-000000000099'; member_object_id = '10000000-0000-4000-8000-000000000007' }
            }
        }
        $script:plan.resource_changes += $removed
        { Assert-AvmBicepIdentityPlan @script:guard } | Should -Not -Throw
        $removed.change.before.member_object_id = '10000000-0000-4000-8000-000000000011'
        { Assert-AvmBicepIdentityPlan @script:guard } | Should -Throw
    }
}
