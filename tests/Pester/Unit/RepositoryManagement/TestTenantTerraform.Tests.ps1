BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    . (Join-Path $script:root 'repository-management' 'repository-sync' 'scripts' 'lib' 'TestTenant.ps1')
    . (Join-Path $script:root 'tests' 'fixtures' 'TestTenant.ps1')
    $script:repository = [pscustomobject]@{
        full_name = 'Azure/terraform-azurerm-avm-ptn-example-repo'
        name = 'terraform-azurerm-avm-ptn-example-repo'
        id = 1234
        fork = $false
        owner = [pscustomobject]@{ login = 'Azure'; id = 6844498 }
    }
}

Describe 'Test identity naming' {
    It 'preserves the full lowercase stem except the known reserved windows substring' -ForEach @(
        @{ Repository = 'Azure/terraform-azurerm-avm-res-storage-storageaccount'; Expected = 'id-test-terraform-azurerm-avm-res-storage-storageaccount' }
        @{ Repository = 'Azure/terraform-azapi-avm-res-windows-terraform-example'; Expected = 'id-test-terraform-azapi-avm-res-w5s-terraform-example' }
        @{ Repository = 'Azure/terraform-azure-avm-utl-naming'; Expected = 'id-test-terraform-azure-avm-utl-naming' }
        @{ Repository = 'AnotherOwner/Terraform-AzAPI-avm-res-Windows-example'; Expected = 'id-test-terraform-azapi-avm-res-w5s-example' }
        @{ Repository = 'Azure/terraform-azurerm-avm-ptn-azuremonitorwindowsagent'; Expected = 'id-test-terraform-azurerm-avm-ptn-azuremonitorw5sagent' }
        @{ Repository = 'Azure/terraform-azurerm-avm-ptn-windows-windowsagent'; Expected = 'id-test-terraform-azurerm-avm-ptn-w5s-w5sagent' }
        @{ Repository = 'Azure/terraform-azurerm-avm-ptn-w5sagent'; Expected = 'id-test-terraform-azurerm-avm-ptn-w5sagent' }
    ) {
        Get-AvmTestIdentityName -Repository $Repository | Should -BeExactly $Expected
        Get-AvmTestIdentityName -Repository $Repository | Should -BeExactly (Get-AvmTestIdentityName -Repository $Repository)
    }

    It 'retains the exact old owner and windows substitution for legacy ownership verification' {
        Get-AvmTestIdentityName -Repository 'Azure/terraform-azurerm-avm-res-compute-windows' -Legacy |
            Should -BeExactly 'Azure-terraform-azurerm-avm-res-compute-w5s'
    }

    It 'does not apply the Terraform reserved-word substitution to Bicep names' {
        Get-AvmTestIdentityName -ModulePath 'avm/res/compute/windows-agent' |
            Should -BeExactly 'id-test-bicep-avm-res-compute-windows-agent'
    }

    It 'checks the complete length after reserved-word normalization without truncation' {
        $stem = 'a' * (90 - 'id-test-terraform-azapi-avm-res-w5s-'.Length)
        Get-AvmTestIdentityName -Repository "Azure/terraform-azapi-avm-res-windows-$stem" |
            Should -BeExactly "id-test-terraform-azapi-avm-res-w5s-$stem"
        { Get-AvmTestIdentityName -Repository "Azure/terraform-azapi-avm-res-windows-${stem}a" } |
            Should -Throw '*90 characters*never truncated*'
    }

    It 'accepts the full 90-character name and refuses longer names without shortening them' {
        $prefix = 'id-test-terraform-azapi-avm-res-'
        $stem = 'a' * (90 - $prefix.Length)
        Get-AvmTestIdentityName -Repository "Azure/terraform-azapi-avm-res-$stem" | Should -BeExactly ($prefix + $stem)
        { Get-AvmTestIdentityName -Repository "Azure/terraform-azapi-avm-res-${stem}a" } |
            Should -Throw '*90 characters*never truncated*'
    }

    It 'rejects invalid or ambiguous repository names' -ForEach @(
        'terraform-azurerm-avm-res-example', 'Azure/not-terraform-azurerm-avm-res-example',
        'Azure/terraform-other-avm-res-example', 'Azure/terraform-azurerm-avm-res-example/child',
        'Azure/terraform-azurerm-avm-res-example--name'
    ) {
        { Get-AvmTestIdentityName -Repository $_ } | Should -Throw
    }
}

Describe 'BAMI repository-sync run context' {
    BeforeEach {
        $script:previousRunContext = @{}
        foreach ($name in @('GITHUB_ACTIONS', 'GITHUB_REPOSITORY', 'GITHUB_EVENT_NAME', 'GITHUB_REF')) {
            $script:previousRunContext[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        $env:GITHUB_ACTIONS = 'true'
        $env:GITHUB_REPOSITORY = 'Azure/azure-verified-modules-tools'
        $env:GITHUB_EVENT_NAME = 'workflow_dispatch'
        $env:GITHUB_REF = 'refs/heads/fix/example-repository-apply'
    }

    AfterEach {
        foreach ($name in $script:previousRunContext.Keys) {
            [Environment]::SetEnvironmentVariable(
                $name,
                ($null -eq $script:previousRunContext[$name] ? [NullString]::Value : $script:previousRunContext[$name]),
                'Process'
            )
        }
    }

    It 'allows the resolved selected repository for the manual branch apply opt-in: <RepoId>' -ForEach @(
        @{ RepoId = 'avm-ptn-example-repo'; Repository = $null }
        @{ RepoId = 'avm-res-storage-storageaccount'; Repository = [pscustomobject]@{ full_name = 'Azure/terraform-azurerm-avm-res-storage-storageaccount'; fork = $false; owner = [pscustomobject]@{ login = 'Azure'; id = 6844498 } } }
    ) {
        $resolvedRepository = if ($null -eq $Repository) { $script:repository } else { $Repository }
        {
            Assert-AvmBamiRepositorySyncRunContext -PlanOnly $false -AllowRepositoryBranchApply $true `
                -RepoId $RepoId -ResolvedRepository $resolvedRepository
        } | Should -Not -Throw
    }

    It 'preserves manual branch previews and trusted main applies without the opt-in' {
        { Assert-AvmBamiRepositorySyncRunContext -PlanOnly $true } | Should -Not -Throw

        $env:GITHUB_EVENT_NAME = 'repository_dispatch'
        $env:GITHUB_REF = 'refs/heads/main'
        { Assert-AvmBamiRepositorySyncRunContext -PlanOnly $false } | Should -Not -Throw
    }

    It 'rejects non-manual, main, preview, or misbound branch apply opt-ins: <Case>' -ForEach @(
        @{ Case = 'scheduled event'; Event = 'schedule'; Ref = 'refs/heads/fix/example-repository-apply'; PlanOnly = $false; RepoId = 'avm-ptn-example-repo'; Repository = $null }
        @{ Case = 'repository dispatch'; Event = 'repository_dispatch'; Ref = 'refs/heads/fix/example-repository-apply'; PlanOnly = $false; RepoId = 'avm-ptn-example-repo'; Repository = $null }
        @{ Case = 'main branch'; Event = 'workflow_dispatch'; Ref = 'refs/heads/main'; PlanOnly = $false; RepoId = 'avm-ptn-example-repo'; Repository = $null }
        @{ Case = 'plan-only execution'; Event = 'workflow_dispatch'; Ref = 'refs/heads/fix/example-repository-apply'; PlanOnly = $true; RepoId = 'avm-ptn-example-repo'; Repository = $null }
        @{ Case = 'all repository selection'; Event = 'workflow_dispatch'; Ref = 'refs/heads/fix/example-repository-apply'; PlanOnly = $false; RepoId = 'All'; Repository = $null }
        @{ Case = 'mismatched module'; Event = 'workflow_dispatch'; Ref = 'refs/heads/fix/example-repository-apply'; PlanOnly = $false; RepoId = 'avm-res-storage-storage-account'; Repository = $null }
        @{ Case = 'other repository'; Event = 'workflow_dispatch'; Ref = 'refs/heads/fix/example-repository-apply'; PlanOnly = $false; RepoId = 'avm-ptn-example-repo'; Repository = [pscustomobject]@{ full_name = 'Azure/terraform-azurerm-avm-res-storage-storage-account'; fork = $false; owner = [pscustomobject]@{ login = 'Azure'; id = 6844498 } } }
    ) {
        param($Event, $Ref, $PlanOnly, $RepoId, $Repository)
        $env:GITHUB_EVENT_NAME = $Event
        $env:GITHUB_REF = $Ref
        $resolvedRepository = if ($null -eq $Repository) { $script:repository } else { $Repository }

        {
            Assert-AvmBamiRepositorySyncRunContext -PlanOnly $PlanOnly -AllowRepositoryBranchApply $true `
                -RepoId $RepoId -ResolvedRepository $resolvedRepository
        } | Should -Throw
    }
}

Describe 'Tools repository federation context' {
    BeforeEach {
        $script:previousGitHubContext = @{}
        foreach ($name in @('GITHUB_ACTIONS', 'GITHUB_REPOSITORY', 'GITHUB_REPOSITORY_ID')) {
            $script:previousGitHubContext[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        $env:GITHUB_ACTIONS = 'true'
        $env:GITHUB_REPOSITORY = 'Azure/azure-verified-modules-tools'
        $env:GITHUB_REPOSITORY_ID = '1239632211'
        $script:toolsRepository = [pscustomobject]@{
            full_name = 'Azure/azure-verified-modules-tools'
            id = 1239632211
            fork = $false
            owner = [pscustomobject]@{ login = 'Azure'; id = 6844498 }
        }
        Mock Invoke-RepositoryGitHubApi { $script:toolsRepository }
    }

    AfterEach {
        foreach ($name in $script:previousGitHubContext.Keys) {
            $value = $script:previousGitHubContext[$name]
            [Environment]::SetEnvironmentVariable($name, ($null -eq $value ? [NullString]::Value : $value), 'Process')
        }
    }

    It 'confirms the runner repository ID against the GitHub repository record' {
        $context = Resolve-AvmRepositorySyncFederationContext -RepositoryId $env:GITHUB_REPOSITORY_ID
        $context.RepositoryId | Should -BeExactly '1239632211'
        $context.OrganizationId | Should -BeExactly '6844498'
        Should -Invoke Invoke-RepositoryGitHubApi -Exactly 1 -ParameterFilter {
            $Endpoint -ceq 'repos/Azure/azure-verified-modules-tools'
        }
    }

    It 'rejects untrusted runner context: <Case>' -ForEach @(
        @{ Case = 'not Actions'; Actions = ''; Repository = 'Azure/azure-verified-modules-tools'; Id = '1239632211'; Supplied = '1239632211' }
        @{ Case = 'fork'; Actions = 'true'; Repository = 'fork/azure-verified-modules-tools'; Id = '1239632211'; Supplied = '1239632211' }
        @{ Case = 'missing repository'; Actions = 'true'; Repository = ''; Id = '1239632211'; Supplied = '1239632211' }
        @{ Case = 'missing ID'; Actions = 'true'; Repository = 'Azure/azure-verified-modules-tools'; Id = ''; Supplied = '' }
        @{ Case = 'zero ID'; Actions = 'true'; Repository = 'Azure/azure-verified-modules-tools'; Id = '0'; Supplied = '0' }
        @{ Case = 'leading zero'; Actions = 'true'; Repository = 'Azure/azure-verified-modules-tools'; Id = '0123'; Supplied = '0123' }
        @{ Case = 'nonnumeric ID'; Actions = 'true'; Repository = 'Azure/azure-verified-modules-tools'; Id = '123abc'; Supplied = '123abc' }
        @{ Case = 'swapped input'; Actions = 'true'; Repository = 'Azure/azure-verified-modules-tools'; Id = '1239632211'; Supplied = '987654321' }
    ) {
        param($Case, $Actions, $Repository, $Id, $Supplied)
        $env:GITHUB_ACTIONS = $Actions
        $env:GITHUB_REPOSITORY = $Repository
        $env:GITHUB_REPOSITORY_ID = $Id
        { Resolve-AvmRepositorySyncFederationContext -RepositoryId $Supplied } |
            Should -Throw '*trusted tools repository*'
        Should -Invoke Invoke-RepositoryGitHubApi -Exactly 0
    }

    It 'rejects mismatched or forked GitHub repository records' {
        foreach ($change in @('id', 'name', 'fork', 'owner', 'ownerId')) {
            $script:toolsRepository = [pscustomobject]@{
                full_name = 'Azure/azure-verified-modules-tools'
                id = 1239632211
                fork = $false
                owner = [pscustomobject]@{ login = 'Azure'; id = 6844498 }
            }
            switch ($change) {
                'id' { $script:toolsRepository.id = 1234 }
                'name' { $script:toolsRepository.full_name = 'fork/azure-verified-modules-tools' }
                'fork' { $script:toolsRepository.fork = $true }
                'owner' { $script:toolsRepository.owner.login = 'Other' }
                'ownerId' { $script:toolsRepository.owner.id = 0 }
            }
            { Resolve-AvmRepositorySyncFederationContext -RepositoryId $env:GITHUB_REPOSITORY_ID } |
                Should -Throw '*GitHub did not confirm*'
        }
    }
}

Describe 'Terraform reserved-name worker inventory' {
    BeforeEach {
        $script:previousWorkerContext = @{}
        $workerContext = @{
            GITHUB_ACTIONS = 'true'
            GITHUB_REPOSITORY = 'Azure/azure-verified-modules-tools'
            GITHUB_REF = 'refs/heads/main'
        }
        foreach ($environmentName in $workerContext.Keys) {
            $script:previousWorkerContext[$environmentName] = [Environment]::GetEnvironmentVariable($environmentName)
            [Environment]::SetEnvironmentVariable($environmentName, $workerContext[$environmentName], 'Process')
        }
        $script:workerRepository = [pscustomobject]@{
            full_name = 'Azure/terraform-azurerm-avm-ptn-azuremonitorwindowsagent'
            id = 1234
            fork = $false
            owner = [pscustomobject]@{ login = 'Azure'; id = 6844498 }
        }
        Mock Resolve-AvmRepositorySyncFederationContext {
            [pscustomobject]@{ RepositoryId = '1239632211'; OrganizationId = '6844498' }
        }
        Mock Invoke-RepositoryGitHubApi { $script:workerRepository }
        Mock Get-RepositoryInstalledRepositories { @($script:workerRepository) }
    }

    AfterEach {
        foreach ($environmentName in $script:previousWorkerContext.Keys) {
            $value = $script:previousWorkerContext[$environmentName]
            [Environment]::SetEnvironmentVariable($environmentName, ($null -eq $value ? [NullString]::Value : $value), 'Process')
        }
    }

    It 'rechecks the installation for <Stem> only when normalization can collide' -ForEach @(
        @{ Stem = 'azuremonitorwindowsagent'; Calls = 1 }
        @{ Stem = 'azuremonitorw5sagent'; Calls = 1 }
        @{ Stem = 'example'; Calls = 0 }
    ) {
        $script:workerRepository.full_name = "Azure/terraform-azurerm-avm-ptn-$Stem"
        $context = Resolve-AvmRepositorySyncContext -RepoId "avm-ptn-$Stem" `
            -Repository $script:workerRepository.full_name -RepositorySyncRepositoryId '1239632211'
        $context.Repository.full_name | Should -BeExactly $script:workerRepository.full_name
        Should -Invoke Get-RepositoryInstalledRepositories -Exactly $Calls
    }

    It 'refuses a target missing from the installation inventory' {
        Mock Get-RepositoryInstalledRepositories { @() }
        { Resolve-AvmRepositorySyncContext -RepoId 'avm-ptn-azuremonitorwindowsagent' `
            -Repository $script:workerRepository.full_name -RepositorySyncRepositoryId '1239632211' } |
            Should -Throw '*complete App installation inventory*'
    }

    It 'does not bypass a failed or colliding inventory' {
        Mock Get-RepositoryInstalledRepositories { throw [System.InvalidOperationException]::new('fixture inventory unavailable or colliding') }
        { Resolve-AvmRepositorySyncContext -RepoId 'avm-ptn-azuremonitorwindowsagent' `
            -Repository $script:workerRepository.full_name -RepositorySyncRepositoryId '1239632211' } |
            Should -Throw '*inventory unavailable or colliding*'
    }
}

Describe 'Terraform test tenant selection' {
    It 'rejects the retired tenant rather than preserving an old execution fallback' {
        { Resolve-RepositoryTestTenantSettings -TestTenant legacy } |
            Should -Throw '*legacy test tenant is retired*'
        { Resolve-RepositoryTestTenantSettings -TestTenant legacy -BamiValues (New-AvmTestBamiSettings) } |
            Should -Throw '*legacy test tenant is retired*'
    }

    It 'resolves selected BAMI settings without a separate activation parameter' {
        $result = Resolve-RepositoryTestTenantSettings -TestTenant bami -BamiValues (New-AvmTestBamiSettings)
        $result.TestTenant | Should -BeExactly 'bami'
        $result.SelectedTestTenant | Should -BeExactly 'bami'
        $result.Status | Should -BeExactly 'Ready'
        $result.Settings.Count | Should -Be 8
        $result.Settings.TEST_BAMI_TENANT_ID | Should -BeExactly '10000000-0000-4000-8000-000000000001'
        (Get-Command Resolve-RepositoryTestTenantSettings).Parameters.ContainsKey('Enabled') | Should -BeFalse
    }

    It 'requires the complete selected bundle and rejects invalid selections instead of falling back to legacy' {
        { Resolve-RepositoryTestTenantSettings -TestTenant bami } | Should -Throw '*complete BAMI bundle*'
        foreach ($value in @('BAMI', 'future', $true, 1)) {
            { Resolve-RepositoryTestTenantSettings -TestTenant $value } | Should -Throw '*exactly*'
        }
    }
}

Describe 'Candidate plan and output safety' {
    BeforeEach {
        $script:settings = Get-AvmBamiSettings -Values (New-AvmTestBamiSettings)
        $script:plan = New-AvmTestBamiPlan
        $script:planArguments = @{
            Settings = $script:settings
            Repository = $script:repository.full_name
            RepositoryId = '1234'
            RepositoryOwnerId = '6844498'
            RepositorySyncRepositoryId = '1239632211'
            JobWorkflowPath = 'Azure/azure-verified-modules-tools/.github/workflows/terraform-module.yml'
            EntraGroupNames = @('avm-test-management-group-owners', 'avm-test-entra-readers')
        }
    }

    It 'accepts only the bounded group-based identity plan without a direct Owner assignment' {
        @($script:plan.planned_values.root_module.child_modules[0].resources |
            Where-Object { $_['mode'] -ceq 'data' }).Count | Should -Be 0
        @($script:plan.prior_state.values.root_module.child_modules[0].resources).Count | Should -Be 4
        { Assert-AvmBamiIdentityPlan -Plan $script:plan @script:planArguments } |
            Should -Not -Throw
    }

    It 'accepts only the exact no-op dedicated identity move to its counted address' {
        $script:plan = New-AvmTestBamiPlan -KnownClient
        $identity = @($script:plan.resource_changes | Where-Object { $_.address -clike '*.azapi_resource.identity`[0`]' })[0]
        $identity['previous_address'] = $identity['address'].Substring(0, $identity['address'].Length - 3)
        $identity['change']['actions'] = @('no-op')
        { Assert-AvmBamiIdentityPlan -Plan $script:plan @script:planArguments } | Should -Not -Throw
        $identity['change']['actions'] = @('update')
        { Assert-AvmBamiIdentityPlan -Plan $script:plan @script:planArguments } | Should -Throw
        $identity['change']['actions'] = @('no-op')
        $identity['previous_address'] = 'module.bami[0].azapi_resource.other'
        { Assert-AvmBamiIdentityPlan -Plan $script:plan @script:planArguments } | Should -Throw
        $credential = @($script:plan.resource_changes | Where-Object { $_.address -clike '*federated_credential*' })[0]
        $identity['previous_address'] = $identity['address'].Substring(0, $identity['address'].Length - 3)
        $credential['previous_address'] = 'module.bami[0].azapi_resource.other'
        { Assert-AvmBamiIdentityPlan -Plan $script:plan @script:planArguments } | Should -Throw
    }
    It 'validates naming replacements through the ordinary root and refuses incomplete root plans' {
        $plan = New-AvmTestRepositorySyncPlan -NamingMigration
        $arguments = @{
            Plan = $plan; Settings = $script:settings; Repository = $script:repository
            RepositorySyncRepositoryId = '1239632211'; JobWorkflowPath = $script:planArguments.JobWorkflowPath
            EntraGroupNames = $script:planArguments.EntraGroupNames
        }
        { Assert-AvmRepositorySyncPlan @arguments } | Should -Not -Throw
        $plan.complete = $false
        { Assert-AvmRepositorySyncPlan @arguments } | Should -Throw '*incomplete*'
    }

    It 'permits the exact monorepo FIC create, in-place update, and no-op only when configured for <Name>' -ForEach @(
        @{ Name = 'terraform-azurerm-avm-ptn-example-repo'; ModuleId = 'avm-ptn-example-repo' }
        @{ Name = 'terraform-azapi-avm-res-sql-instancepool'; ModuleId = 'avm-res-sql-instancepool' }
    ) {
        $repository = [pscustomobject]@{
            name = $Name; full_name = "Azure/$Name"; id = $script:repository.id; owner = $script:repository.owner
        }
        $plan = New-AvmTestRepositorySyncPlan -KnownClient -Repository $repository.full_name `
            -IdentityName (Get-AvmTestIdentityName -Repository $repository.full_name)
        $module = $plan.planned_values.root_module.child_modules | Where-Object address -CEQ 'module.bami[0]'
        $identity = $module.resources | Where-Object address -CEQ 'module.bami[0].azapi_resource.identity[0]'
        $environment = "tf-$ModuleId"
        $fic = ($module.resources | Where-Object address -Like '*"module-pr-check"*') |
            ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $fic['address'] = "module.bami[0].azapi_resource.federated_credentials[`"monorepo-$environment`"]"
        $fic['values']['name'] = "$($identity.values.name)-fic-mm-$environment"
        $fic['values']['id'] = "$($identity.values.id)/federatedIdentityCredentials/$($fic.values.name)"
        $fic['values']['body']['properties']['claimsMatchingExpression']['value'] =
            "claims['sub'] eq 'repo:Azure@6844498/avm@1480483029:environment:avm-validation' and " +
            "claims['job_workflow_ref'] matches 'Azure/azure-verified-modules-tools/.github/workflows/terraform-monorepo-*.yml@*' and " +
            "claims['repository_id'] eq '1480483029' and claims['repository_owner_id'] eq '6844498'"
        $module['resources'] += $fic
        $plan['resource_changes'] += @{
            address = $fic.address; mode = $fic.mode; type = $fic.type; provider_name = 'registry.terraform.io/azure/azapi'
            change = @{ actions = @('create'); before = $null; after = $fic.values }
        }
        $arguments = @{
            Plan = $plan; Settings = $script:settings; Repository = $repository
            RepositorySyncRepositoryId = '1239632211'; JobWorkflowPath = $script:planArguments.JobWorkflowPath
            EntraGroupNames = $script:planArguments.EntraGroupNames
        }
        { Assert-AvmRepositorySyncPlan @arguments } | Should -Throw '*complete dedicated repository identity*'
        $arguments['MonorepoModuleId'] = $ModuleId
        $arguments['TerraformMonorepo'] = [pscustomobject]@{
            Repository = 'Azure/avm'; DefaultBranch = 'main'; OwnerId = 6844498; RepositoryId = 1480483029
        }
        { Assert-AvmRepositorySyncPlan @arguments } | Should -Not -Throw
        $old = $fic.values | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
        $old.body.properties.claimsMatchingExpression.value =
            $old.body.properties.claimsMatchingExpression.value.Replace('environment:avm-validation', "environment:$environment")
        $plan.resource_changes[-1].change['before'] = $old
        $plan.resource_changes[-1].change['actions'] = @('update')
        { Assert-AvmRepositorySyncPlan @arguments } | Should -Not -Throw
        $old.body.properties.claimsMatchingExpression.value =
            $old.body.properties.claimsMatchingExpression.value.Replace('1480483029', '1234')
        { Assert-AvmRepositorySyncPlan @arguments } | Should -Throw '*exact repository, environment, workflow, and identity binding*'
        $plan.resource_changes[-1].change['actions'] = @('delete', 'create')
        { Assert-AvmRepositorySyncPlan @arguments } | Should -Throw
        $plan.resource_changes[-1].change['actions'] = @('no-op')
        $plan.resource_changes[-1].change['before'] = $fic.values
        { Assert-AvmRepositorySyncPlan @arguments } | Should -Not -Throw
        $plan.resource_changes[-1].change['importing'] = @{ id = $fic.values.id }
        { Assert-AvmRepositorySyncPlan @arguments } | Should -Throw
        $plan.resource_changes[-1].change.Remove('importing')
        $expression = $fic.values.body.properties.claimsMatchingExpression
        $expected = $expression.value
        foreach ($candidate in @(
                $expected.Replace('1480483029', '1234')
                $expected.Replace('environment:avm-validation', "environment:$environment")
                $expected.Replace('repo:Azure@6844498/avm@1480483029', 'repository_owner_id:6844498:repository_id:1480483029')
            )) {
            $expression.value = $candidate
            { Assert-AvmRepositorySyncPlan @arguments } | Should -Throw '*exact repository, environment, workflow, and identity binding*'
        }
    }

    It 'matches both monorepo workflows but not unrelated workflows, repositories or environments' {
        $expression = (Get-AvmTerraformMonorepoFederation -ModuleId 'avm-ptn-example-repo' `
                -IdentityName 'example' -Repository 'Azure/avm' -RepositoryId '1480483029' -OwnerId '6844498').Expression
        $subject = [regex]::Match($expression, "claims\['sub'\] eq '([^']+)'").Groups[1].Value
        $workflow = [regex]::Match($expression, "claims\['job_workflow_ref'\] matches '([^']+)'").Groups[1].Value
        $prefix = 'Azure/azure-verified-modules-tools/.github/workflows'
        "$prefix/terraform-monorepo-module.yml@refs/heads/main" | Should -BeLikeExactly $workflow
        "$prefix/terraform-monorepo-e2e.yml@refs/heads/main" | Should -BeLikeExactly $workflow
        "$prefix/terraform-module.yml@refs/heads/main" | Should -Not -BeLikeExactly $workflow
        'Other/azure-verified-modules-tools/.github/workflows/terraform-monorepo-module.yml@refs/heads/main' |
            Should -Not -BeLikeExactly $workflow
        $subject | Should -BeExactly 'repo:Azure@6844498/avm@1480483029:environment:avm-validation'
        @(
            'repo:Azure@6844498/avm@1234:environment:avm-validation'
            'repo:Azure@6844498/avm@1480483029:environment:tf-avm-ptn-example-repo'
            'repository_owner_id:6844498:repository_id:1480483029:environment:avm-validation'
        ) | Should -Not -Contain $subject
    }

    It 'accepts the corrected windowsagent name for <Case> without changing repository trust' -ForEach @(
        @{ Case = 'missing identity after partial apply'; NamingMigration = $false; KnownClient = $false }
        @{ Case = 'verified legacy replacement'; NamingMigration = $true; KnownClient = $false }
        @{ Case = 'already corrected identity'; NamingMigration = $false; KnownClient = $true }
    ) {
        $repository = [pscustomobject]@{
            full_name = 'Azure/terraform-azurerm-avm-ptn-azuremonitorwindowsagent'
            id = 1234; owner = [pscustomobject]@{ id = 6844498 }
        }
        $plan = New-AvmTestRepositorySyncPlan -Repository $repository.full_name `
            -IdentityName 'id-test-terraform-azurerm-avm-ptn-azuremonitorw5sagent' `
            -PreviousIdentityName 'Azure-terraform-azurerm-avm-ptn-azuremonitorw5sagent' `
            -NamingMigration:$NamingMigration -KnownClient:$KnownClient
        { Assert-AvmRepositorySyncPlan -Plan $plan -Settings $script:settings -Repository $repository `
            -RepositorySyncRepositoryId '1239632211' -JobWorkflowPath $script:planArguments.JobWorkflowPath `
            -EntraGroupNames $script:planArguments.EntraGroupNames } |
            Should -Not -Throw
        $credentials = @($plan.resource_changes | Where-Object { $_.address -like '*federated_credential*' })
        $credentials | Should -HaveCount 4
        foreach ($credential in $credentials) {
            $credential.change.after.name | Should -BeLike 'id-test-terraform-azurerm-avm-ptn-azuremonitorw5sagent-*'
            $properties = $credential.change.after.body.properties
            if ($properties.ContainsKey('subject')) {
                $properties.subject | Should -Match '^repository_owner_id:6844498:repository_id:'
            } else {
                $properties.claimsMatchingExpression.value |
                    Should -Match "claims\['repository_owner_id'\] eq '6844498'"
            }
        }
    }

    It 'refuses unverifiable surviving <Resource> after an identity was deleted' -ForEach @(
        @{ Resource = 'membership'; Index = 1 }
        @{ Resource = 'federation'; Index = 3 }
    ) {
        $names = @{
            IdentityName = 'id-test-terraform-azurerm-avm-ptn-azuremonitorw5sagent'
            PreviousIdentityName = 'Azure-terraform-azurerm-avm-ptn-azuremonitorw5sagent'
        }
        $plan = New-AvmTestBamiPlan @names
        $old = New-AvmTestBamiPlan @names -NamingMigration
        $plan.resource_changes[$Index].change.before = $old.resource_changes[$Index].change.before
        $plan.resource_changes[$Index].change.actions = @('delete', 'create')
        $arguments = $script:planArguments.Clone()
        $arguments.Repository = 'Azure/terraform-azurerm-avm-ptn-azuremonitorwindowsagent'
        { Assert-AvmBamiIdentityPlan -Plan $plan @arguments } | Should -Throw
    }

    It 'requires the legacy w5s name rather than recognizing the failed reserved name as owned' {
        $plan = New-AvmTestBamiPlan -NamingMigration `
            -IdentityName 'id-test-terraform-azurerm-avm-ptn-azuremonitorw5sagent' `
            -PreviousIdentityName 'Azure-terraform-azurerm-avm-ptn-azuremonitorwindowsagent'
        $arguments = $script:planArguments.Clone()
        $arguments.Repository = 'Azure/terraform-azurerm-avm-ptn-azuremonitorwindowsagent'
        { Assert-AvmBamiIdentityPlan -Plan $plan @arguments } | Should -Throw '*exact legacy-to-current*'
    }

    It 'validates corrected windowsagent consumer output without changing its client or repository IDs' {
        $repository = [pscustomobject]@{
            full_name = 'Azure/terraform-azurerm-avm-ptn-azuremonitorwindowsagent'
            id = 1234; owner = [pscustomobject]@{ id = 6844498 }
        }
        $identity = New-AvmTestBamiIdentity
        $identity.identity_resource_id = $identity.identity_resource_id.Replace(
            'id-test-terraform-azurerm-avm-ptn-example-repo', 'id-test-terraform-azurerm-avm-ptn-azuremonitorw5sagent'
        )
        $result = ConvertTo-AvmBamiConsumerSettings -Identity $identity -Settings $script:settings -Repository $repository
        $result.client_id | Should -BeExactly $identity.client_id
        $identity.identity_resource_id = $identity.identity_resource_id.Replace('w5sagent', 'windowsagent')
        { ConvertTo-AvmBamiConsumerSettings -Identity $identity -Settings $script:settings -Repository $repository } |
            Should -Throw '*expected test identity*'
    }

    It 'requires the refreshed snapshot rather than configured values or planned data: <Case>' -ForEach @(
        @{ Case = 'missing'; Snapshot = $null }
        @{ Case = 'wrong snapshot type'; Snapshot = 'not a state document' }
        @{ Case = 'missing values'; Snapshot = @{} }
        @{ Case = 'wrong values type'; Snapshot = @{ values = @() } }
        @{ Case = 'missing root module'; Snapshot = @{ values = @{} } }
        @{ Case = 'wrong root module type'; Snapshot = @{ values = @{ root_module = @() } } }
    ) {
        $script:plan.planned_values.root_module.child_modules[0].resources +=
            $script:plan.prior_state.values.root_module.child_modules[0].resources
        $script:plan.prior_state = $Snapshot
        { Assert-AvmBamiIdentityPlan -Plan $script:plan @script:planArguments } |
            Should -Throw '*requires refreshed Terraform data-source evidence*'
    }

    It 'never treats historical managed resources as planned identity scope' {
        $script:plan.prior_state.values.root_module.child_modules[0].resources += @{
            address = 'module.azure.azapi_resource.previous_identity'
            mode = 'managed'; type = 'azapi_resource'; values = @{ name = 'unrelated prior resource' }
        }
        { Assert-AvmBamiIdentityPlan -Plan $script:plan @script:planArguments } | Should -Not -Throw
        $script:plan.planned_values.root_module.child_modules[0].resources[0].values.name = 'wrong planned identity'
        { Assert-AvmBamiIdentityPlan -Plan $script:plan @script:planArguments } | Should -Throw '*expected repository*'
    }

    It 'rejects stale evidence when a required data source will be reread at apply: <Address>' -ForEach @(
        @{ Address = 'module.azure.data.azapi_client_config.current' }
        @{ Address = 'module.azure.data.azuread_client_config.current' }
        @{ Address = 'module.azure.data.azuread_group.test_permissions["avm-test-entra-readers"]' }
        @{ Address = 'module.azure.data.azuread_group.test_permissions["avm-test-management-group-owners"]' }
    ) {
        $resource = @($script:plan.prior_state.values.root_module.child_modules[0].resources |
            Where-Object { $_['address'] -ceq $Address })[0]
        $script:plan.resource_changes += @{
            address = $Address; mode = 'data'; type = $resource['type']
            change = @{ actions = @('read'); before = $resource['values']; after = @{}; after_unknown = $true }
        }
        $script:plan.planned_values.root_module.child_modules[0].resources += @{
            address = $Address; mode = 'data'; type = $resource['type']; values = @{}
        }
        { Assert-AvmBamiIdentityPlan -Plan $script:plan @script:planArguments } |
            Should -Throw '*requires completed plan-time data reads*'
    }

    It 'requires the tools validation credential alongside all three execution environment credentials' {
        $addresses = @($script:plan.planned_values.root_module.child_modules[0].resources | ForEach-Object { $_.address })
        @($addresses | Where-Object { $_ -like '*federated_credential*' }).Count | Should -Be 4
        $addresses | Should -Contain 'module.azure.azapi_resource.federated_credentials["validation"]'
        $script:plan.planned_values.root_module.child_modules[0].resources =
            @($script:plan.planned_values.root_module.child_modules[0].resources | Where-Object {
                    $_.address -cne 'module.azure.azapi_resource.federated_credentials["validation"]'
                })
        { Assert-AvmBamiIdentityPlan -Plan $script:plan @script:planArguments } |
            Should -Throw '*scope*'
    }

    It 'allows the execution credential to be added without replacing existing identity or federation' {
        $plan = New-AvmTestBamiPlan -KnownClient
        $address = 'module.azure.azapi_resource.federated_credentials["module-examples-test-execution"]'
        $credential = @($plan.resource_changes | Where-Object { $_.address -ceq $address })[0]
        $credential.change.before = $null
        $credential.change.actions = @('create')

        { Assert-AvmBamiIdentityPlan -Plan $plan @script:planArguments } | Should -Not -Throw
        $changed = @($plan.resource_changes | Where-Object { $_.change.actions -cne 'no-op' })
        $changed | Should -HaveCount 1
        $changed[0].address | Should -BeExactly $address
    }

    It 'deletes only the retired examples-test credential during normal reconciliation' {
        $plan = New-AvmTestBamiPlan -KnownClient
        $old = New-AvmTestBamiPlan -KnownClient -Environments @('pr-check', 'integration-test', 'examples-test', 'examples-test-execution')
        $retired = @($old.resource_changes | Where-Object {
                $_.address -ceq 'module.azure.azapi_resource.federated_credentials["module-examples-test"]'
            })[0]
        $retired.change.actions = @('delete')
        $retired.change.after = $null
        $plan.resource_changes += $retired
        { Assert-AvmBamiIdentityPlan -Plan $plan @script:planArguments } | Should -Not -Throw
        @($plan.resource_changes | Where-Object { $_.change.actions -cne 'no-op' }) | Should -HaveCount 1
        @($plan.planned_values.root_module.child_modules[0].resources | Where-Object {
                $_.address -like '*federated_credential*'
            }) | Should -HaveCount 4
    }

    It 'rejects wrong-target or non-delete retirement of examples-test: <Case>' -ForEach @(
        @{ Case = 'execution credential'; Edit = { param($c) $c.address = $c.address.Replace('module-examples-test', 'module-examples-test-execution') } }
        @{ Case = 'other name'; Edit = { param($c) $c.change.before.name = 'foreign-federation' } }
        @{ Case = 'other parent'; Edit = { param($c) $c.change.before.parent_id = '/foreign/identity' } }
        @{ Case = 'other resource ID'; Edit = { param($c) $c.change.before.id = '/foreign/identity/federatedIdentityCredentials/foreign' } }
        @{ Case = 'identity resource'; Edit = { param($c) $c.change.before.type = 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-07-31-preview' } }
        @{ Case = 'other provider'; Edit = { param($c) $c.provider_name = 'registry.terraform.io/hashicorp/azuread' } }
        @{ Case = 'replacement'; Edit = { param($c) $c.change.actions = @('delete', 'create') } }
        @{ Case = 'forget'; Edit = { param($c) $c.change.actions = @('forget') } }
        @{ Case = 'address move'; Edit = { param($c) $c.previous_address = 'module.azure.azapi_resource.other' } }
    ) {
        $plan = New-AvmTestBamiPlan -KnownClient
        $old = New-AvmTestBamiPlan -KnownClient -Environments @('pr-check', 'integration-test', 'examples-test', 'examples-test-execution')
        $retired = @($old.resource_changes | Where-Object {
                $_.address -ceq 'module.azure.azapi_resource.federated_credentials["module-examples-test"]'
            })[0]
        $retired.change.actions = @('delete')
        $retired.change.after = $null
        & $Edit $retired
        $plan.resource_changes += $retired
        { Assert-AvmBamiIdentityPlan -Plan $plan @script:planArguments } | Should -Throw
    }

    It 'permits the same scoped retirement on bootstrap-owned Terraform identities, never Bicep module identities' {
        $plan = New-AvmTestBamiPlan -KnownClient
        $identityId = '/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-avm-managed-identities/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-avm-subscription-vending'
        $federationName = 'id-avm-subscription-vending-terraform-sub-vending'
        $identity = @{
            name = 'id-avm-subscription-vending'; resource_id = $identityId
            client_id = '10000000-0000-4000-8000-000000000006'; principal_id = '10000000-0000-4000-8000-000000000007'
            federation_name_key = 'terraform-sub-vending'; manage_entra_groups = $false
        }
        $module = $plan.planned_values.root_module.child_modules[0]
        $module.resources = @($module.resources | Where-Object { $_.address.Contains('.federated_credentials["module-') })
        $plan.resource_changes = @($plan.resource_changes | Where-Object { $_.address.Contains('.federated_credentials["module-') })
        foreach ($values in @($module.resources.values) + @($plan.resource_changes.change.before) + @($plan.resource_changes.change.after)) {
            $values.name = $values.name.Replace('id-test-terraform-azurerm-avm-ptn-example-repo', $federationName)
            $values.parent_id = $identityId
        }
        $data = $plan.prior_state.values.root_module.child_modules[0]
        foreach ($group in @($data.resources | Where-Object { $_.type -ceq 'azuread_group' })) {
            $group.values.members = @($identity.principal_id)
        }
        $data.resources += @{
            address = 'module.azure.data.azapi_resource.existing_identity[0]'; mode = 'data'; type = 'azapi_resource'
            values = @{ id = $identityId; output = @{ properties = @{
                tenantId = $script:settings.TEST_BAMI_TENANT_ID; clientId = $identity.client_id; principalId = $identity.principal_id
            } } }
        }
        $old = New-AvmTestBamiPlan -KnownClient -Environments @('examples-test')
        $retired = $old.resource_changes[-2]
        $retired.change.actions = @('delete')
        $retired.change.after = $null
        $retired.change.before.parent_id = $identityId
        $retired.change.before.name = 'id-avm-subscription-vending-terraform-sub-vending-fic-m-examples-test'
        $retired.change.before.id = "$identityId/federatedIdentityCredentials/$($retired.change.before.name)"
        $plan.resource_changes += $retired
        { Assert-AvmBamiIdentityPlan -Plan $plan -ExistingIdentity $identity @script:planArguments } | Should -Not -Throw
        Test-AvmRetiredExamplesTestFederationChange -Change $retired -ModuleAddress 'module.azure' `
            -IdentityName 'id-avm-subscription-vending-terraform-sub-vending' -IdentityId $identityId | Should -BeTrue
        $retired.address = 'module.bicep["avm/ptn/lz/sub-vending"].azapi_resource.federated_credentials["module-examples-test"]'
        Test-AvmRetiredExamplesTestFederationChange -Change $retired -ModuleAddress 'module.bicep["avm/ptn/lz/sub-vending"]' `
            -IdentityName 'id-avm-subscription-vending-terraform-sub-vending' -IdentityId $identityId | Should -BeFalse
    }

    It 'rejects a plan missing <Environment> federation rather than accepting a partial rollout' -ForEach @(
        @{ Environment = 'pr-check' }
        @{ Environment = 'integration-test' }
        @{ Environment = 'examples-test-execution' }
    ) {
        $address = "module.azure.azapi_resource.federated_credentials[`"module-$Environment`"]"
        $script:plan.planned_values.root_module.child_modules[0].resources =
            @($script:plan.planned_values.root_module.child_modules[0].resources | Where-Object { $_.address -cne $address })
        $script:plan.resource_changes = @($script:plan.resource_changes | Where-Object { $_.address -cne $address })

        { Assert-AvmBamiIdentityPlan -Plan $script:plan @script:planArguments } | Should -Throw '*scope*'
    }

    It 'rejects execution federation changes on <Side>: <Case>' -ForEach @(
        foreach ($side in @('planned', 'before', 'after')) {
            foreach ($mutation in @(
                @{ Case = 'another environment'; Field = 'claimsMatchingExpression'; Value = @{ languageVersion = 1; value = "claims['sub'] matches 'repository_owner_id:6844498:repository_id:1234:environment:no-approval:job_workflow_ref:Azure/azure-verified-modules-tools/.github/workflows/terraform-module.yml@*' and claims['repository_id'] eq '1234' and claims['repository_owner_id'] eq '6844498'" } }
                @{ Case = 'another repository'; Field = 'claimsMatchingExpression'; Value = @{ languageVersion = 1; value = "claims['sub'] matches 'repository_owner_id:6844498:repository_id:9876:environment:examples-test-execution:job_workflow_ref:Azure/azure-verified-modules-tools/.github/workflows/terraform-module.yml@*' and claims['repository_id'] eq '9876' and claims['repository_owner_id'] eq '6844498'" } }
                @{ Case = 'missing workflow binding'; Field = 'claimsMatchingExpression'; Value = @{ languageVersion = 1; value = "claims['sub'] matches 'repository_owner_id:6844498:repository_id:1234:environment:examples-test-execution' and claims['repository_id'] eq '1234' and claims['repository_owner_id'] eq '6844498'" } }
                @{ Case = 'malformed workflow pattern'; Field = 'claimsMatchingExpression'; Value = @{ languageVersion = 1; value = "claims['sub'] matches 'repository_owner_id:6844498:repository_id:1234:environment:examples-test-execution:job_workflow_ref:Azure/azure-verified-modules-tools/.github/workflows/terraform-module.yml@main' and claims['repository_id'] eq '1234' and claims['repository_owner_id'] eq '6844498'" } }
                @{ Case = 'another owner'; Field = 'claimsMatchingExpression'; Value = @{ languageVersion = 1; value = "claims['sub'] matches 'repository_owner_id:999:repository_id:1234:environment:examples-test-execution:job_workflow_ref:Azure/azure-verified-modules-tools/.github/workflows/terraform-module.yml@*' and claims['repository_id'] eq '1234' and claims['repository_owner_id'] eq '999'" } }
                @{ Case = 'extra claim'; Field = 'claimsMatchingExpression'; Value = @{ languageVersion = 1; value = "claims['sub'] matches 'repository_owner_id:6844498:repository_id:1234:environment:examples-test-execution:job_workflow_ref:Azure/azure-verified-modules-tools/.github/workflows/terraform-module.yml@*:workflow_ref:unexpected' and claims['repository_id'] eq '1234' and claims['repository_owner_id'] eq '6844498'" } }
                @{ Case = 'another issuer'; Field = 'issuer'; Value = 'https://example.invalid' }
                @{ Case = 'additional audience'; Field = 'audiences'; Value = @('api://AzureADTokenExchange', 'untrusted') }
                @{ Case = 'alternative trust'; Field = 'claimsMatchingExpression'; Value = @{ languageVersion = 1; value = '*' } }
            )) {
                @{ Side = $side; Case = $mutation.Case; Field = $mutation.Field; Value = $mutation.Value }
            }
        }
    ) {
        $plan = New-AvmTestBamiPlan -KnownClient
        $address = 'module.azure.azapi_resource.federated_credentials["module-examples-test-execution"]'
        $credential = if ($Side -ceq 'planned') {
            @($plan.planned_values.root_module.child_modules[0].resources | Where-Object { $_.address -ceq $address })[0].values
        }
        else {
            @($plan.resource_changes | Where-Object { $_.address -ceq $address })[0].change[$Side]
        }
        $credential.body.properties[$Field] = $Value

        { Assert-AvmBamiIdentityPlan -Plan $plan @script:planArguments } | Should -Throw '*federation*'
    }

    It 'accepts the trusted Terraform reusable workflow without pinning its reference' {
        $plan = New-AvmTestBamiPlan -KnownClient
        $expression = Get-AvmBamiModuleFederationExpression -RepositoryOwnerId '6844498' `
            -RepositoryId '1234' -Environment 'examples-test-execution' -JobWorkflowPath $script:planArguments.JobWorkflowPath
        $expression | Should -Match 'terraform-module\.yml@\*'
        $expression | Should -Not -Match '[0-9a-f]{40}'
        $expression | Should -Not -Match '&&'
        ($expression -split ' and ').Count | Should -Be 4
        $expression | Should -Match "claims\['sub'\] matches 'repository_owner_id:6844498:repository_id:1234:environment:examples-test-execution:\*'"
        $expression | Should -Match "claims\['job_workflow_ref'\] matches 'Azure/azure-verified-modules-tools/.github/workflows/terraform-module.yml@\*'"
        { Assert-AvmBamiIdentityPlan -Plan $plan @script:planArguments } | Should -Not -Throw
    }

    It 'rejects a broadened or differently scoped flexible federation expression' -ForEach @(
        @{ Case = 'wrong owner'; Owner = '999'; Repository = '1234'; Environment = 'pr-check'; ToolsRepository = 'Azure/azure-verified-modules-tools'; Expression = $null; WorkflowName = $null }
        @{ Case = 'wrong repository'; Owner = '6844498'; Repository = '9876'; Environment = 'pr-check'; ToolsRepository = 'Azure/azure-verified-modules-tools'; Expression = $null; WorkflowName = $null }
        @{ Case = 'wrong environment'; Owner = '6844498'; Repository = '1234'; Environment = 'untrusted'; ToolsRepository = 'Azure/azure-verified-modules-tools'; Expression = $null; WorkflowName = $null }
        @{ Case = 'wrong Tools repository'; Owner = '6844498'; Repository = '1234'; Environment = 'pr-check'; ToolsRepository = 'Azure/not-azure-verified-modules-tools'; Expression = $null; WorkflowName = $null }
        @{ Case = 'wrong Tools workflow'; Owner = '6844498'; Repository = '1234'; Environment = 'pr-check'; ToolsRepository = 'Azure/azure-verified-modules-tools'; Expression = $null; WorkflowName = 'other.yml' }
        @{ Case = 'broad expression'; Owner = $null; Repository = $null; Environment = $null; ToolsRepository = $null; Expression = "claims['sub'] matches '*'" ; WorkflowName = $null }
    ) {
        $plan = New-AvmTestBamiPlan -KnownClient
        $credential = @($plan.resource_changes | Where-Object {
                $_.address -ceq 'module.azure.azapi_resource.federated_credentials["module-pr-check"]'
            })[0]
        $expression = if ($Expression) {
            $Expression
        } else {
            Get-AvmBamiModuleFederationExpression -RepositoryOwnerId $Owner -RepositoryId $Repository `
                -Environment $Environment -JobWorkflowPath $script:planArguments.JobWorkflowPath
        }
        if ($ToolsRepository -and $ToolsRepository -cne 'Azure/azure-verified-modules-tools') {
            $expression = $expression.Replace('Azure/azure-verified-modules-tools', $ToolsRepository)
        }
        if ($WorkflowName) {
            $expression = $expression.Replace('terraform-module.yml', $WorkflowName)
        }
        $credential.change.after.body.properties.claimsMatchingExpression.value = $expression
        @($plan.planned_values.root_module.child_modules[0].resources | Where-Object {
                $_.address -ceq $credential.address
            })[0].values.body.properties.claimsMatchingExpression.value = $expression

        { Assert-AvmBamiIdentityPlan -Plan $plan @script:planArguments } | Should -Throw '*federation*'
    }

    It 'permits a legacy Tools workflow during transition to the canonical expression: <PreviousRef>' -ForEach @(
        @{ PreviousRef = 'Azure/azure-verified-modules-tools/.github/workflows/terraform-module.yml@refs/heads/release' }
        @{ PreviousRef = 'Azure/azure-verified-modules-tools/.github/workflows/terraform-module.yml@afcf4d4a2f106eac3a2e6d93dd49faa262bd6546' }
    ) {
        $plan = New-AvmTestBamiPlan -KnownClient
        foreach ($credential in @($plan.resource_changes | Where-Object {
                    $_.address -clike '*.federated_credentials`["module-*'
                })) {
            $environment = [regex]::Match($credential.address, '"module-([^"]+)"').Groups[1].Value
            $credential.change.before.type = 'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials@2023-07-31-preview'
            $credential.change.before.body.properties.Remove('claimsMatchingExpression')
            $credential.change.before.body.properties['subject'] =
                "repository_owner_id:6844498:repository_id:1234:environment:${environment}:job_workflow_ref:$PreviousRef"
            $credential.change.actions = @('update')
        }
        { Assert-AvmBamiIdentityPlan -Plan $plan @script:planArguments } | Should -Not -Throw
    }

    It 'rejects a legacy credential from another reusable-workflow repository' {
        $plan = New-AvmTestBamiPlan -KnownClient
        $credential = @($plan.resource_changes | Where-Object {
                $_.address -clike '*.federated_credentials`["module-*'
            })[0]
        $credential.change.before.type = 'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials@2023-07-31-preview'
        $credential.change.before.body.properties.Remove('claimsMatchingExpression')
        $credential.change.before.body.properties['subject'] =
            'repository_owner_id:6844498:repository_id:1234:environment:pr-check:job_workflow_ref:Azure/previous-workflows/.github/workflows/terraform.yml@refs/heads/main'
        $credential.change.actions = @('update')
        { Assert-AvmBamiIdentityPlan -Plan $plan @script:planArguments } | Should -Throw '*federation*'
    }

    It 'does not rotate an optional caller workflow boundary' {
        $workflowRef = 'Azure/terraform-azurerm-avm-ptn-example-repo/.github/workflows/validate.yml@refs/heads/main'
        $plan = New-AvmTestBamiPlan -KnownClient -WorkflowRef $workflowRef
        { Assert-AvmBamiIdentityPlan -Plan $plan -WorkflowRef $workflowRef @script:planArguments } | Should -Not -Throw
        $credential = @($plan.resource_changes | Where-Object {
                $_.address -clike '*.federated_credentials`["module-*'
            })[0]
        $credential.change.before.body.properties.claimsMatchingExpression.value =
            $credential.change.before.body.properties.claimsMatchingExpression.value.Replace('validate.yml@refs/heads/main', 'validate.yml@refs/heads/main-other')
        { Assert-AvmBamiIdentityPlan -Plan $plan -WorkflowRef $workflowRef @script:planArguments } | Should -Throw '*federation*'
    }

    It 'rejects an optional caller from a different repository' {
        $workflowRef = 'Azure/foreign/.github/workflows/validate.yml@refs/heads/main'
        $plan = New-AvmTestBamiPlan -KnownClient -WorkflowRef $workflowRef
        { Assert-AvmBamiIdentityPlan -Plan $plan -WorkflowRef $workflowRef @script:planArguments } |
            Should -Throw '*configured repository*'
    }

    It 'rejects changed validation federation claims, identity scope, or audiences' {
        $mutations = @(
            @{ field = 'subject'; value = 'repository_owner_id:6844498:repository_id:1234:environment:avm-validation' }
            @{ field = 'subject'; value = 'repository_owner_id:6844498:repository_id:1239632211:ref:refs/heads/main' }
            @{ field = 'subject'; value = 'repository_owner_id:6844498:repository_id:1239632211:environment:avm-validation:job_workflow_ref:untrusted' }
            @{ field = 'issuer'; value = 'https://example.invalid' }
            @{ field = 'audiences'; value = @('api://AzureADTokenExchange', 'untrusted') }
            @{ field = 'name'; value = 'another-identity-avm-validation' }
            @{ field = 'type'; value = 'Microsoft.Authorization/roleAssignments@2022-04-01' }
            @{ field = 'parent_id'; value = '/subscriptions/another/resourceGroups/another/providers/Microsoft.ManagedIdentity/userAssignedIdentities/another' }
        )
        foreach ($mutation in $mutations) {
            $invalid = New-AvmTestBamiPlan -KnownClient
            $credential = @($invalid.planned_values.root_module.child_modules[0].resources | Where-Object {
                    $_.address -ceq 'module.azure.azapi_resource.federated_credentials["validation"]'
                })[0].values
            if ($mutation.field -in @('subject', 'issuer', 'audiences')) {
                $credential.body.properties[$mutation.field] = $mutation.value
            }
            else {
                $credential[$mutation.field] = $mutation.value
            }
            { Assert-AvmBamiIdentityPlan -Plan $invalid @script:planArguments } |
                Should -Throw '*validation federation*'
        }
    }

    It 'binds the BAMI validation subject to the supplied verified IDs' {
        $alternate = New-AvmTestBamiPlan -RepositorySyncRepositoryId '987654321'
        $script:planArguments.RepositorySyncRepositoryId = '987654321'
        { Assert-AvmBamiIdentityPlan -Plan $alternate @script:planArguments } | Should -Not -Throw
        $script:planArguments.RepositorySyncRepositoryId = '1239632211'
        { Assert-AvmBamiIdentityPlan -Plan $alternate @script:planArguments } | Should -Throw '*validation federation*'

        $alternate = New-AvmTestBamiPlan -RepositoryOwnerId '123456789'
        $script:planArguments.RepositoryOwnerId = '123456789'
        { Assert-AvmBamiIdentityPlan -Plan $alternate @script:planArguments } | Should -Not -Throw
        $script:planArguments.RepositoryOwnerId = '6844498'
        { Assert-AvmBamiIdentityPlan -Plan $alternate @script:planArguments } | Should -Throw '*validation federation*'
    }

    It 'rejects identity and federation deletes or replacements while allowing membership refresh' {
        foreach ($actions in @(@('delete'), @('delete', 'create'), @('create', 'delete'))) {
            $script:plan.resource_changes[0].change.actions = $actions
            { Assert-AvmBamiIdentityPlan -Plan $script:plan @script:planArguments } |
                Should -Throw '*not delete or replace*'
        }
    }

    It 'accepts exact naming replacements with known or unknown new identities and retains their old ownership evidence' -ForEach @($true, $false) {
        $migration = New-AvmTestBamiPlan -NamingMigration -KnownClient:$_
        foreach ($order in @(@('delete', 'create'), @('create', 'delete'))) {
            foreach ($change in $migration.resource_changes) { $change.change.actions = $order }
            { Assert-AvmBamiIdentityPlan -Plan $migration @script:planArguments } | Should -Not -Throw
            $previous = Assert-AvmBamiIdentityPlan -Plan $migration @script:planArguments -PassThru
            $previous.client_id | Should -BeExactly '10000000-0000-4000-8000-000000000106'
            $previous.identity_resource_id | Should -BeLike '*/Azure-terraform-azurerm-avm-ptn-example-repo'
        }
    }

    It 'uses only the old dedicated principal for membership revocation and obsolete Owner removal during a rename' {
        $migration = New-AvmTestBamiPlan -NamingMigration -OwnerMigration -LegacyMembershipMigration
        { Assert-AvmBamiIdentityPlan -Plan $migration @script:planArguments } | Should -Not -Throw
        $migration.resource_changes[-1].change.before.member_object_id = '90000000-0000-4000-8000-000000000001'
        { Assert-AvmBamiIdentityPlan -Plan $migration @script:planArguments } | Should -Throw '*individual membership edge*'
    }

    It 'rejects incomplete, unrelated or widened naming transitions: <Case>' -ForEach @(
        @{ Case = 'wrong old name'; Edit = { param($p) $p.resource_changes[0].change.before.name = 'Azure-terraform-azurerm-avm-res-foreign' } }
        @{ Case = 'wrong old resource'; Edit = { param($p) $p.resource_changes[0].change.before.id = '/foreign/identity' } }
        @{ Case = 'wrong old parent'; Edit = { param($p) $p.resource_changes[0].change.before.parent_id = '/foreign/group' } }
        @{ Case = 'old tenant mismatch'; Edit = { param($p) $p.resource_changes[0].change.before.output.properties.tenantId = '90000000-0000-4000-8000-000000000001' } }
        @{ Case = 'old controller principal'; Edit = { param($p) $p.resource_changes[0].change.before.output.properties.principalId = '10000000-0000-4000-8000-000000000011' } }
        @{ Case = 'old shared client'; Edit = { param($p) $p.resource_changes[0].change.before.output.properties.clientId = '10000000-0000-4000-8000-000000000004' } }
        @{ Case = 'missing old client'; Edit = { param($p) $p.resource_changes[0].change.before.output.properties.Remove('clientId') } }
        @{ Case = 'missing old output'; Edit = { param($p) $p.resource_changes[0].change.before.output = $null } }
        @{ Case = 'name update without replacement'; Edit = { param($p) $p.resource_changes[0].change.actions = @('update') } }
        @{ Case = 'wrong planned new name'; Edit = { param($p) $p.planned_values.root_module.child_modules[0].resources[0].values.name = 'id-test-terraform-foreign' } }
        @{ Case = 'inconsistent new after name'; Edit = { param($p) $p.resource_changes[0].change.after.name = 'id-test-terraform-foreign' } }
        @{ Case = 'unknown output not marked'; Edit = { param($p) $p.resource_changes[0].change.after_unknown = @{} } }
        @{ Case = 'foreign old membership'; Edit = { param($p) $p.resource_changes[1].change.before.member_object_id = '10000000-0000-4000-8000-000000000011' } }
        @{ Case = 'membership not replaced'; Edit = { param($p) $p.resource_changes[1].change.actions = @('update') } }
        @{ Case = 'unmarked new membership'; Edit = { param($p) $p.resource_changes[1].change.after_unknown = @{} } }
        @{ Case = 'inconsistent new membership'; Edit = { param($p) $p.resource_changes[1].change.after.member_object_id = '10000000-0000-4000-8000-000000000107' } }
        @{ Case = 'foreign old federation parent'; Edit = { param($p) $p.resource_changes[3].change.before.parent_id = '/foreign/identity' } }
        @{ Case = 'foreign old federation name'; Edit = { param($p) $p.resource_changes[3].change.before.name = 'foreign-federation' } }
        @{ Case = 'old federation widened'; Edit = { param($p) $p.resource_changes[3].change.before.body.properties.subject = 'repo:Azure/foreign:environment:pr-check' } }
        @{ Case = 'new federation widened'; Edit = { param($p) $p.resource_changes[3].change.after.body.properties.subject = 'repo:Azure/foreign:environment:pr-check' } }
        @{ Case = 'new alternative trust'; Edit = { param($p) $p.resource_changes[3].change.after.body.properties.claimsMatchingExpression = @{ languageVersion = 1; value = '*' } } }
        @{ Case = 'federation not replaced'; Edit = { param($p) $p.resource_changes[3].change.actions = @('update') } }
        @{ Case = 'unmarked new federation parent'; Edit = { param($p) $p.resource_changes[3].change.after_unknown = @{} } }
        @{ Case = 'state move'; Edit = { param($p) $p.resource_changes[0].previous_address = 'module.foreign.azapi_resource.identity' } }
        @{ Case = 'import'; Edit = { param($p) $p.resource_changes[0].change.importing = @{ id = '/foreign/identity' } } }
        @{ Case = 'delete only'; Edit = { param($p) $p.resource_changes[0].change.actions = @('delete') } }
        @{ Case = 'unrelated deletion'; Edit = { param($p) $p.resource_changes += @{ address = 'module.azure.azapi_resource.foreign'; type = 'azapi_resource'; mode = 'managed'; change = @{ actions = @('delete'); before = @{}; after = $null } } } }
    ) {
        $migration = New-AvmTestBamiPlan -NamingMigration
        & $Edit $migration
        { Assert-AvmBamiIdentityPlan -Plan $migration @script:planArguments } | Should -Throw
    }

    It 'rejects stale client or principal outputs on a replacement' -ForEach @('clientId', 'principalId') {
        $migration = New-AvmTestBamiPlan -NamingMigration -KnownClient
        $migration.planned_values.root_module.child_modules[0].resources[0].values.output.properties[$_] =
            $migration.resource_changes[0].change.before.output.properties[$_]
        $migration.resource_changes[0].change.after.output.properties[$_] =
            $migration.resource_changes[0].change.before.output.properties[$_]
        { Assert-AvmBamiIdentityPlan -Plan $migration @script:planArguments } | Should -Throw '*must then be new*'
    }

    It 'requires old module federation rather than relying on a colliding legacy name alone' {
        $migration = New-AvmTestBamiPlan -NamingMigration
        foreach ($change in @($migration.resource_changes | Where-Object { $_.address -like '*federated_credential*' })) {
            $change.change.before = $null
            $change.change.actions = @('create')
        }
        { Assert-AvmBamiIdentityPlan -Plan $migration @script:planArguments } | Should -Throw '*existing module federation*'
    }

    It 'allows a missing credential to be created when another old module credential proves repository ownership' {
        $migration = New-AvmTestBamiPlan -NamingMigration
        $credential = @($migration.resource_changes | Where-Object { $_.address -ceq 'module.azure.azapi_resource.federated_credentials["module-pr-check"]' })[0]
        $credential.change.before = $null
        $credential.change.actions = @('create')
        { Assert-AvmBamiIdentityPlan -Plan $migration @script:planArguments } | Should -Not -Throw
        $migration.complete = $false
        { Assert-AvmBamiIdentityPlan -Plan $migration @script:planArguments } | Should -Throw '*incomplete*'
    }

    It 'allows only a verified legacy credential delete paired with canonical recreation' {
        $migration = New-AvmTestBamiPlan -KnownClient
        $current = @($migration.resource_changes | Where-Object {
                $_.address -ceq 'module.azure.azapi_resource.federated_credentials["module-pr-check"]'
            })[0]
        $legacy = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $current -Depth 100) -AsHashtable
        $legacy.address = 'module.azure.azapi_resource.identity_federated_credentials["pr-check"]'
        $legacy.change.actions = @('delete')
        $legacy.change.after = $null
        $legacy.change.before.name = 'id-test-terraform-azurerm-avm-ptn-example-repo-pr-check'
        $current.change.actions = @('create')
        $current.change.before = $null
        $migration.resource_changes += $legacy

        { Assert-AvmBamiIdentityPlan -Plan $migration @script:planArguments } | Should -Not -Throw
        $legacy.change.before.name = 'foreign-credential'
        { Assert-AvmBamiIdentityPlan -Plan $migration @script:planArguments } | Should -Throw '*obsolete Owner assignment*'
    }

    It 'rejects partial, extra or wrong-target planned resources' {
        $script:plan.planned_values.root_module.child_modules[0].resources += @{
            address = 'module.azure.azapi_resource.extra_owner'; mode = 'managed'; values = @{}
        }
        { Assert-AvmBamiIdentityPlan -Plan $script:plan @script:planArguments } |
            Should -Throw '*scope*'
        $script:plan = New-AvmTestBamiPlan
        $script:plan.planned_values.root_module.child_modules[0].resources[0].values.parent_id = '/subscriptions/legacy/resourceGroups/legacy'
        { Assert-AvmBamiIdentityPlan -Plan $script:plan @script:planArguments } |
            Should -Throw '*expected repository*'
        $script:plan.errored = $true
        { Assert-AvmBamiIdentityPlan -Plan $script:plan @script:planArguments } |
            Should -Throw '*incomplete or errored*'
    }

    It 'validates provider tenant and controller evidence before authorizing group membership: <Field>' -ForEach @(
        @{ Address = 'module.azure.data.azapi_client_config.current'; Field = 'tenant_id' }
        @{ Address = 'module.azure.data.azapi_client_config.current'; Field = 'subscription_id' }
        @{ Address = 'module.azure.data.azuread_client_config.current'; Field = 'tenant_id' }
        @{ Address = 'module.azure.data.azuread_client_config.current'; Field = 'client_id' }
        @{ Address = 'module.azure.data.azuread_client_config.current'; Field = 'object_id' }
    ) {
        $resource = @($script:plan.prior_state.values.root_module.child_modules[0].resources | Where-Object address -CEQ $Address)[0]
        $resource.values[$Field] = [guid]::Empty.ToString()
        { Assert-AvmBamiIdentityPlan -Plan $script:plan @script:planArguments } | Should -Throw '*Candidate membership requires*'
    }

    It 'rejects missing, duplicated, wrong-mode, wrong-type or malformed provider evidence: <Address>' -ForEach @(
        @{ Address = 'module.azure.data.azapi_client_config.current' }
        @{ Address = 'module.azure.data.azuread_client_config.current' }
    ) {
        foreach ($mutation in @('missing', 'duplicate', 'mode', 'type', 'values')) {
            $invalid = New-AvmTestBamiPlan
            $module = $invalid.prior_state.values.root_module.child_modules[0]
            $resource = @($module.resources | Where-Object { $_['address'] -ceq $Address })[0]
            switch ($mutation) {
                'missing' { $module.resources = @($module.resources | Where-Object { $_['address'] -cne $Address }) }
                'duplicate' { $module.resources += $resource.Clone() }
                'mode' { $resource.mode = 'managed' }
                'type' { $resource.type = 'terraform_remote_state' }
                'values' { $resource.values = @() }
            }
            { Assert-AvmBamiIdentityPlan -Plan $invalid @script:planArguments } |
                Should -Throw '*requires verified Azure and Graph tenant/controller evidence*'
        }
    }

    It 'rejects missing, duplicated, renamed, invalid-ID or nonsecurity group evidence' {
        foreach ($address in @(
            'module.azure.data.azuread_group.test_permissions["avm-test-entra-readers"]',
            'module.azure.data.azuread_group.test_permissions["avm-test-management-group-owners"]'
        )) {
            foreach ($field in @('object_id', 'display_name', 'security_enabled')) {
                $invalid = New-AvmTestBamiPlan
                $resource = @($invalid.prior_state.values.root_module.child_modules[0].resources | Where-Object address -CEQ $address)[0]
                $resource.values[$field] = switch ($field) {
                    'object_id' { [guid]::Empty.ToString() }
                    'display_name' { 'different configured group' }
                    'security_enabled' { $false }
                }
                { Assert-AvmBamiIdentityPlan -Plan $invalid @script:planArguments } | Should -Throw '*configured security group*'
            }
            $invalid = New-AvmTestBamiPlan
            $invalid.prior_state.values.root_module.child_modules[0].resources = @(
                $invalid.prior_state.values.root_module.child_modules[0].resources | Where-Object address -CNE $address
            )
            { Assert-AvmBamiIdentityPlan -Plan $invalid @script:planArguments } | Should -Throw '*exactly one*'
            $invalid = New-AvmTestBamiPlan
            $invalid.prior_state.values.root_module.child_modules[0].resources += @(
                $invalid.prior_state.values.root_module.child_modules[0].resources | Where-Object address -CEQ $address
            )[0].Clone()
            { Assert-AvmBamiIdentityPlan -Plan $invalid @script:planArguments } | Should -Throw '*exactly one*'
        }
    }

    It 'rejects foreign or controller principals in either required membership' {
        foreach ($index in @(1, 2)) {
            foreach ($field in @('group_object_id', 'member_object_id')) {
                $invalid = New-AvmTestBamiPlan -KnownClient
                $invalid.planned_values.root_module.child_modules[0].resources[$index].values[$field] =
                    '10000000-0000-4000-8000-000000000011'
                { Assert-AvmBamiIdentityPlan -Plan $invalid @script:planArguments } | Should -Throw '*membership*'
            }
        }
        $invalid = New-AvmTestBamiPlan -KnownClient
        $invalid.planned_values.root_module.child_modules[0].resources[0].values.output.properties.principalId =
            '10000000-0000-4000-8000-000000000011'
        $invalid.resource_changes[0].change.after.output.properties.principalId = '10000000-0000-4000-8000-000000000011'
        { Assert-AvmBamiIdentityPlan -Plan $invalid @script:planArguments } | Should -Throw '*never the controller*'
    }

    It 'requires explicit unknown masks for new identity and membership principal IDs' {
        foreach ($index in @(0, 1, 2)) {
            $invalid = New-AvmTestBamiPlan
            $invalid.resource_changes[$index].change.after_unknown = @{}
            { Assert-AvmBamiIdentityPlan -Plan $invalid @script:planArguments } | Should -Throw '*principal*'
        }
    }

    It 'requires every existing federation binding and never widens module execution trust' {
        foreach ($index in @(3, 4, 5, 6)) {
            $invalid = New-AvmTestBamiPlan -KnownClient
            $invalid.planned_values.root_module.child_modules[0].resources[$index].values.body.properties.subject =
                'repository_owner_id:6844498:repository_id:1239632211:environment:avm-validation'
            { Assert-AvmBamiIdentityPlan -Plan $invalid @script:planArguments } | Should -Throw '*federation*'
        }
    }

    It 'accepts arbitrary configured group names without a fixed role/capability interface' {
        foreach ($names in @(@(), @('Data engineering testers'), @('Data engineering testers', 'quoted "group"'))) {
            $script:planArguments.EntraGroupNames = $names
            $plan = New-AvmTestBamiPlan -KnownClient -GroupNames $names
            { Assert-AvmBamiIdentityPlan -Plan $plan @script:planArguments } | Should -Not -Throw
        }
    }

    It 'adds the configured Fabric edge only when the name is in the resolved repository list' {
        $names = @('avm-test-management-group-owners', 'avm-test-entra-readers', 'avm-test-entra-fabric-admins')
        $enabled = New-AvmTestBamiPlan -KnownClient -GroupNames $names
        { Assert-AvmBamiIdentityPlan -Plan $enabled @script:planArguments } | Should -Throw '*scope*'
        $script:planArguments.EntraGroupNames = $names
        { Assert-AvmBamiIdentityPlan -Plan $enabled @script:planArguments } | Should -Not -Throw
    }

    It 'permits target-group recreation with a new resolved object ID and only the same repository principal' {
        foreach ($actions in @(@('delete', 'create'), @('create', 'delete'))) {
            $plan = New-AvmTestBamiPlan -KnownClient
            $plan.resource_changes[1].change.actions = $actions
            $plan.resource_changes[1].change.before.group_object_id = '90000000-0000-4000-8000-000000000001'
            { Assert-AvmBamiIdentityPlan -Plan $plan @script:planArguments } | Should -Not -Throw
            $plan.resource_changes[1].change.before.member_object_id = '10000000-0000-4000-8000-000000000011'
            { Assert-AvmBamiIdentityPlan -Plan $plan @script:planArguments } | Should -Throw '*individual membership edge*'
        }
    }

    It 'permits obsolete per-repository membership removal but rejects another principal or a shared-group deletion' {
        foreach ($plan in @(
            (New-AvmTestBamiPlan -KnownClient -RemovedGroup 'previous test group'),
            (New-AvmTestBamiPlan -KnownClient -LegacyMembershipMigration)
        )) {
            { Assert-AvmBamiIdentityPlan -Plan $plan @script:planArguments } | Should -Not -Throw
            $plan.resource_changes[-1].change.before.member_object_id = '10000000-0000-4000-8000-000000000011'
            { Assert-AvmBamiIdentityPlan -Plan $plan @script:planArguments } | Should -Throw '*individual membership edge*'
        }
        $plan = New-AvmTestBamiPlan -KnownClient -RemovedGroup 'previous test group'
        $plan.resource_changes[-1].type = 'azuread_group'
        { Assert-AvmBamiIdentityPlan -Plan $plan @script:planArguments } | Should -Throw '*individual membership edge*'
    }

    It 'permits only destruction of the precise obsolete direct Owner assignment, including its previous unindexed address' {
        $migration = New-AvmTestBamiPlan -KnownClient -OwnerMigration
        { Assert-AvmBamiIdentityPlan -Plan $migration @script:planArguments } | Should -Not -Throw
        $migration.resource_changes[-1].address = 'module.azure.azapi_resource.identity_role_assignment'
        $migration.resource_changes[-1].Remove('previous_address')
        { Assert-AvmBamiIdentityPlan -Plan $migration @script:planArguments } | Should -Not -Throw
        { Assert-AvmBamiIdentityPlan -Plan (New-AvmTestBamiPlan -OwnerMigration) @script:planArguments } |
            Should -Throw '*verified permission migration*'
    }

    It 'rejects wrong-target Owner deletion evidence: <Field>' -ForEach @(
        @{ Field = 'type'; Value = 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-07-31-preview' }
        @{ Field = 'parent_id'; Value = '/providers/Microsoft.Management/managementGroups/administration' }
        @{ Field = 'name'; Value = '10000000-0000-4000-8000-000000000099' }
        @{ Field = 'id'; Value = '/providers/Microsoft.Management/managementGroups/other/providers/Microsoft.Authorization/roleAssignments/10000000-0000-4000-8000-000000000099' }
        @{ Field = 'roleDefinitionId'; Value = '/providers/Microsoft.Authorization/roleDefinitions/b24988ac-6180-42a0-ab88-20f7382dd24c' }
        @{ Field = 'principalId'; Value = '10000000-0000-4000-8000-000000000011' }
        @{ Field = 'principalType'; Value = 'Group' }
        @{ Field = 'previous_address'; Value = 'module.azure.azapi_resource.controller_role' }
    ) {
        $migration = New-AvmTestBamiPlan -KnownClient -OwnerMigration
        $change = $migration.resource_changes[-1]
        if ($Field -ceq 'previous_address') { $change[$Field] = $Value }
        elseif ($Field -in @('roleDefinitionId', 'principalId', 'principalType')) { $change.change.before.body.properties[$Field] = $Value }
        else { $change.change.before[$Field] = $Value }
        { Assert-AvmBamiIdentityPlan -Plan $migration @script:planArguments } | Should -Throw '*exact obsolete*'
    }

    It 'never accepts replacements, forget actions, duplicate Owner deletions, or a new direct Owner grant' {
        foreach ($actions in @(@('create', 'delete'), @('delete', 'create'), @('forget'), @('create'), @('update'))) {
            $migration = New-AvmTestBamiPlan -KnownClient -OwnerMigration
            $migration.resource_changes[-1].change.actions = $actions
            { Assert-AvmBamiIdentityPlan -Plan $migration @script:planArguments } | Should -Throw
        }
        $migration = New-AvmTestBamiPlan -KnownClient -OwnerMigration
        $duplicate = $migration.resource_changes[-1].Clone()
        $duplicate.address = 'module.azure.azapi_resource.identity_role_assignment'
        $migration.resource_changes += $duplicate
        { Assert-AvmBamiIdentityPlan -Plan $migration @script:planArguments } | Should -Throw '*exact obsolete*'
        $migration = New-AvmTestBamiPlan -KnownClient -OwnerMigration
        $migration.planned_values.root_module.child_modules[0].resources += @{
            address = 'module.azure.azapi_resource.identity_role_assignment[0]'; mode = 'managed'; type = 'azapi_resource'
            values = $migration.resource_changes[-1].change.before
        }
        { Assert-AvmBamiIdentityPlan -Plan $migration @script:planArguments } | Should -Throw '*scope*'
    }

    It 'returns only a complete verified per-repository execution tuple' {
        $result = ConvertTo-AvmBamiConsumerSettings -Identity (New-AvmTestBamiIdentity) -Settings $script:settings -Repository $script:repository
        $result.client_id | Should -Be '10000000-0000-4000-8000-000000000006'
        $result.tenant_id | Should -Be $script:settings.TEST_BAMI_TENANT_ID
        $result.admin_subscription_id | Should -Be $script:settings.TEST_BAMI_ADMIN_SUBSCRIPTION_ID
        $result.persistent_subscription_id | Should -Be $script:settings.TEST_BAMI_PERSISTENT_SUBSCRIPTION_ID
        $result.test_subscription_ids.Count | Should -Be 28
        foreach ($client in @($script:settings.TEST_BAMI_CONTROLLER_CLIENT_ID, $script:settings.TEST_BAMI_BICEP_CLIENT_ID, [guid]::Empty.ToString())) {
            $identity = New-AvmTestBamiIdentity
            $identity.client_id = $client
            { ConvertTo-AvmBamiConsumerSettings -Identity $identity -Settings $script:settings -Repository $script:repository } |
                Should -Throw '*expected test identity*'
        }
        foreach ($field in @('tenant_id', 'repository_id', 'repository_owner_id', 'identity_resource_id')) {
            $identity = New-AvmTestBamiIdentity
            $identity[$field] = 'wrong'
            { ConvertTo-AvmBamiConsumerSettings -Identity $identity -Settings $script:settings -Repository $script:repository } |
                Should -Throw '*expected test identity*'
        }
    }

    It 'accepts a configured bootstrap identity only when the applied output matches it' {
        $existingIdentity = @{
            resource_id = '/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-avm-managed-identities/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-avm-subscription-vending'
            client_id   = '10000000-0000-4000-8000-000000000006'
        }
        $identity = New-AvmTestBamiIdentity
        $identity.identity_resource_id = $existingIdentity.resource_id

        $result = ConvertTo-AvmBamiConsumerSettings -Identity $identity -Settings $script:settings `
            -Repository $script:repository -ExistingIdentity $existingIdentity
        $result.client_id | Should -BeExactly $existingIdentity.client_id

        $identity.client_id = '10000000-0000-4000-8000-000000000016'
        { ConvertTo-AvmBamiConsumerSettings -Identity $identity -Settings $script:settings `
                -Repository $script:repository -ExistingIdentity $existingIdentity } |
            Should -Throw '*expected test identity*'
    }

    It 'revalidates reserved subscriptions before constructing the internal root override' {
        $invalid = New-AvmTestBamiSettings
        $invalid.TEST_BAMI_SUBSCRIPTION_IDS[0].id = $invalid.TEST_BAMI_PERSISTENT_SUBSCRIPTION_ID
        { ConvertTo-AvmBamiConsumerSettings -Identity (New-AvmTestBamiIdentity) -Settings $invalid -Repository $script:repository } |
            Should -Throw '*Persistent*test pool*'
    }

    It 'gives execution consumers only General subscriptions while preserving the full Terraform input inventory' {
        $settings = New-AvmTestBamiSettings
        $settings.TEST_BAMI_SUBSCRIPTION_IDS[0].tag = 'Azure Local'
        $settings.TEST_BAMI_SUBSCRIPTION_IDS[1].tag = 'General'
        $settings.TEST_BAMI_SUBSCRIPTION_IDS[2].tag = 'Another reservation'
        $result = ConvertTo-AvmBamiConsumerSettings -Identity (New-AvmTestBamiIdentity) -Settings $settings -Repository $script:repository
        $result.test_subscription_ids | Should -HaveCount 26
        $result.test_subscription_ids[0].id | Should -BeExactly $settings.TEST_BAMI_SUBSCRIPTION_IDS[1].id
        $result.test_subscription_ids.id | Should -Not -Contain $settings.TEST_BAMI_SUBSCRIPTION_IDS[0].id
        $result.test_subscription_ids.id | Should -Not -Contain $settings.TEST_BAMI_SUBSCRIPTION_IDS[2].id

        $inputSettings = ConvertTo-AvmRepositoryTerraformSettings -Settings $settings
        $inputSettings.test_subscription_ids | Should -HaveCount 28
        $inputSettings.test_subscription_ids.id | Should -Be $settings.TEST_BAMI_SUBSCRIPTION_IDS.id
        $inputSettings.test_subscription_ids[0].tag | Should -BeExactly 'Azure Local'
        $inputSettings.test_subscription_ids[1].tag | Should -BeExactly 'General'
        $inputSettings.test_subscription_ids[3].Contains('tag') | Should -BeFalse
    }

    It 'rejects fully reserved execution settings before repository sync or consumer construction' {
        $settings = New-AvmTestBamiSettings
        foreach ($entry in $settings.TEST_BAMI_SUBSCRIPTION_IDS) { $entry.tag = 'Azure Local' }
        { Resolve-RepositoryTestTenantSettings -TestTenant bami -BamiValues $settings } |
            Should -Throw '*at least one General*'
        { ConvertTo-AvmBamiConsumerSettings -Identity (New-AvmTestBamiIdentity) -Settings $settings -Repository $script:repository } |
            Should -Throw '*at least one General*'
    }
}

Describe 'Terraform effective contract and state wiring' {
    It 'resolves configured display names and creates only dynamic individual edges without a fixed group-ID interface' {
        $azure = Get-Content -Raw (Join-Path $script:root 'repository-management' 'repository-sync' 'terraform' 'modules' 'azure' 'main.tf')
        $variables = Get-Content -Raw (Join-Path $script:root 'repository-management' 'repository-sync' 'terraform' 'modules' 'azure' 'variables.tf')
        $bami = Get-Content -Raw (Join-Path $script:root 'repository-management' 'repository-sync' 'terraform' 'main.tf')
        $workflow = Get-Content -Raw (Join-Path $script:root '.github' 'workflows' 'repository-management-sync.yml')
        $azure | Should -Match 'resource "azuread_group_member" "test_permissions"'
        $azure | Should -Match 'for_each\s*=\s*var.entra_group_names'
        $azure | Should -Match 'display_name\s*=\s*each.value'
        $azure | Should -Not -Match 'removed\s*\{|destroy\s*=\s*false|resource "azuread_group"'
        $variables | Should -Match '(?s)variable "expected_identity_context".*?nullable\s*=\s*false'
        $bami | Should -Match 'entra_group_names\s*=\s*var.entra_group_names'
        $workflow | Should -Not -Match 'TEST_BAMI_(ENTRA_READERS|TEST_IDENTITY_OWNERS|FABRIC_ADMINS)_GROUP_ID'
        $azure | Should -Not -Match 'avm-test-|grp-sec-avm|fabric_admin|bami_group_settings'
        $azure | Should -Match 'condition\s*=\s*local.member_is_repository_identity'
    }

    It 'publishes standard settings and optional migration and Azure Local variables' {
        $secrets = Get-Content -Raw (Join-Path $script:root 'repository-management' 'repository-sync' 'terraform' 'modules' 'github' 'github.actions_secrets.tf')
        $variables = Get-Content -Raw (Join-Path $script:root 'repository-management' 'repository-sync' 'terraform' 'modules' 'github' 'github.repository.variables.tf')
        $dependabot = Get-Content -Raw (Join-Path $script:root 'repository-management' 'repository-sync' 'terraform' 'modules' 'github' 'github.dependabot_secrets.tf')
        foreach ($name in @('ARM_TENANT_ID', 'ARM_CLIENT_ID', 'TEST_SUBSCRIPTION_IDS')) {
            $variables | Should -Match ('variable_name\s*=\s*"' + $name + '"')
            $dependabot | Should -Match ('secret_name\s*=\s*"' + $name + '"')
            $secrets | Should -Not -Match ('secret_name\s*=\s*"' + $name + '"')
        }
        ([regex]::Matches($variables, 'count\s*=\s*var.repository_creation_mode_enabled \? 0 : 1')).Count | Should -Be 3
        ([regex]::Matches($dependabot, 'resource "github_dependabot_secret"')).Count | Should -Be 3
        ([regex]::Matches($secrets, 'resource "github_actions_secret"')).Count | Should -Be 2
        foreach ($name in @('TF_VAR_subscription_billing_scope', 'TF_VAR_subscription_management_group_id')) {
            $secrets | Should -Match ('secret_name\s*=\s*"' + $name + '"')
        }
        $variables | Should -Match 'value\s*=\s*var.arm_tenant_id'
        $variables | Should -Match 'value\s*=\s*var.arm_client_id'
        $variables | Should -Match 'value\s*=\s*jsonencode\(var.test_subscription_ids\)'
        $variables | Should -Match 'AVM_TERRAFORM_MONOREPO_MIGRATION'
        $variables | Should -Match 'count\s*=\s*var\.terraform_monorepo_migration_state == null \? 0 : 1'
        $variables | Should -Match 'variable_name\s*=\s*"AVM_AZURE_LOCAL_ENVIRONMENT_LOCK"'
        $variables | Should -Match 'value\s*=\s*jsonencode\(var.azure_local_environment_lock\)'
        $variables | Should -Match 'count\s*=\s*var.azure_local_environment_lock == null \? 0 : 1'
        $variables | Should -Match 'variable_name\s*=\s*"AVM_AZURE_LOCAL_ENVIRONMENT_MODE"'
        $variables | Should -Match 'value\s*=\s*var.azure_local_environment_mode'
        $variables | Should -Match 'count\s*=\s*var.azure_local_environment_mode == null \? 0 : 1'
        $variables | Should -Not -Match 'ARM_CLIENT_SECRET|TOKEN|PASSWORD|OVERRIDE|TF_VAR_'
        $workflow = Get-Content -Raw (Join-Path $script:root '.github' 'workflows' 'terraform-module.yml')
        ([regex]::Matches($workflow, 'TEST_SUBSCRIPTION_IDS: \$\{\{ vars.TEST_SUBSCRIPTION_IDS \|\| secrets.TEST_SUBSCRIPTION_IDS \}\}')).Count | Should -Be 5
    }

    It 'forgets only the three legacy Actions settings without deleting values needed by older caller pins' {
        $secrets = Get-Content -Raw (Join-Path $script:root 'repository-management' 'repository-sync' 'terraform' 'modules' 'github' 'github.actions_secrets.tf')
        $removals = [regex]::Matches($secrets, '(?s)removed \{\s*from = github_actions_secret\.(\w+)\s*lifecycle \{\s*destroy = false\s*\}\s*\}')
        $removals | Should -HaveCount 3
        @($removals | ForEach-Object { $_.Groups[1].Value } | Sort-Object) |
            Should -Be @('arm_client_id', 'arm_tenant_id', 'test_subscription_ids')
        $secrets | Should -Not -Match 'from = github_dependabot_secret|destroy = true'
    }

    It 'removes retired Azure execution from the ordinary root while keeping BAMI providers and backend independent' {
        $main = Get-Content -Raw (Join-Path $script:root 'repository-management' 'repository-sync' 'terraform' 'main.tf')
        $legacy = [regex]::Match($main, '(?s)^module "azure" \{.*?\n\}').Value
        $legacy | Should -BeNullOrEmpty
        $main | Should -Match 'arm_client_id\s*=\s*local.test_settings.client_id'
        $main | Should -Match 'arm_tenant_id\s*=\s*local.test_settings.tenant_id'
        $main | Should -Match 'test_subscription_ids\s*=\s*local.test_settings.test_subscription_ids'
        $main | Should -Match 'azure_local_environment_lock\s*=\s*var.azure_local_environment_lock'
        $main | Should -Match 'azure_local_environment_mode\s*=\s*var.azure_local_environment_mode'
        $main | Should -Match 'module "bami"'
        $main | Should -Match 'github_repository_id\s*=\s*module.github.repository_id'
        $main | Should -Match 'github_organization_id\s*=\s*module.github.organization_id'
        $main | Should -Not -Match 'depends_on'
        Test-Path -LiteralPath (Join-Path $script:root 'repository-management' 'repository-sync' 'bami-identity' 'terraform.tf') | Should -BeFalse
        $retirement = Get-Content -Raw (Join-Path $script:root 'repository-management' 'repository-sync' 'terraform' 'retired-identity.tf')
        $retirement | Should -Match '(?s)removed \{\s*from = module.azure\s+lifecycle \{\s*destroy = false'
        $retirement | Should -Not -Match 'module.github|bami-identities|state (rm|mv)|refresh\s*='
        $providers = Get-Content -Raw (Join-Path $script:root 'repository-management' 'repository-sync' 'terraform' 'terraform.tf')
        $providers | Should -Match 'backend "azurerm" \{\}'
        $providers | Should -Match 'provider "github"'
        ([regex]::Matches($providers, 'use_cli\s*=\s*false')).Count | Should -Be 2
        $providers | Should -Match 'tenant_id\s*=\s*var.bami_test_settings == null \? null : var.bami_test_settings.tenant_id'
        $providers | Should -Match 'client_id\s*=\s*var.bami_test_settings == null \? null : var.bami_test_settings.controller_client_id'
        $workflow = Get-Content -Raw (Join-Path $script:root '.github' 'workflows' 'repository-management-sync.yml')
        $workflow | Should -Not -Match 'vars\.ARM_(TENANT_ID|CLIENT_ID|SUBSCRIPTION_ID)|vars\.TEST_SUBSCRIPTION_IDS'
        $workflow | Should -Match 'AVM_AZURE_LOCAL_ENVIRONMENT_LOCK: \$\{\{ vars\.AVM_AZURE_LOCAL_ENVIRONMENT_LOCK \}\}'
        $workflow | Should -Match 'AVM_AZURE_LOCAL_ENTRA_GROUPS: \$\{\{ vars\.AVM_AZURE_LOCAL_ENTRA_GROUPS \}\}'
        $workflow | Should -Match '-azureLocalEnvironmentLock \$env:AVM_AZURE_LOCAL_ENVIRONMENT_LOCK'
        $workflow | Should -Match '-azureLocalEntraGroups \$env:AVM_AZURE_LOCAL_ENTRA_GROUPS'
    }

    It 'uses mock providers only for the explicitly permitted retirement-state seed test' {
        $test = Get-Content -Raw (Join-Path $script:root 'repository-management' 'repository-sync' 'terraform' 'tests' 'retired_identity.tftest.hcl')
        foreach ($provider in @('azapi', 'azuread', 'github')) {
            $test | Should -Match ('mock_provider "' + $provider + '"')
        }
        $test | Should -Match '(?s)run "seed_only_disposable_mock_retired_state" \{\s*command\s*=\s*apply\s*state_key\s*=\s*"retired-fixture"'
        $test | Should -Match '(?s)run "forget_only_retired_state_without_refresh" \{\s*command\s*=\s*plan\s*state_key\s*=\s*"retired-fixture"'
        $test | Should -Not -Match '(?m)^provider\s+"|backend|token|client_secret'
    }

    It 'uses configured reusable workflow paths for flexible module federation and exact validation subjects' {
        $azure = Get-Content -Raw (Join-Path $script:root 'repository-management' 'repository-sync' 'terraform' 'modules' 'azure' 'main.tf')
        $locals = Get-Content -Raw (Join-Path $script:root 'repository-management' 'repository-sync' 'terraform' 'modules' 'azure' 'locals.tf')
        $original = [regex]::Match($azure, '(?sm)^resource "azapi_resource" "federated_credentials" \{.*?^\}').Value
        $original | Should -Match 'for_each\s*=\s*local\.federated_credentials'
        $original | Should -Match 'federatedIdentityCredentials@2025-01-31-preview'
        $original | Should -Match 'claimsMatchingExpression'
        $original | Should -Match 'languageVersion\s*=\s*1'
        $original | Should -Match 'local\.federated_credential_claim_clauses\[each\.key\]'
        $original | Should -Match 'join\(" and "'
        $original | Should -Not -Match '&&'
        $original | Should -Not -Match '\bsubject\s*='
        $locals | Should -Match 'var\.github_job_workflow_path'
        $locals | Should -Match 'job_workflow_pattern\s*=\s*"\$\{var\.github_job_workflow_path\}@\*"'
        $locals | Should -Match 'caller_subject_patterns\s*=\s*var\.github_workflow_ref == null \? \[\] : \['
        $locals | Should -Match 'caller_subject_patterns\s*=\s*local\.caller_subject_patterns'
        $locals | Should -Match '"monorepo-\$\{environment\}"'
        $locals | Should -Match 'repository_id\s*=\s*var.github_monorepo_repository_id'
        $locals | Should -Match "claims\['job_workflow_ref'\] matches"
        $locals | Should -Match "claims\['repository_id'\] eq '\$\{credential.repository_id\}'"
        $locals | Should -Match "claims\['repository_owner_id'\] eq '\$\{var.github_organization_id\}'"
        $locals | Should -Not -Match 'terraform-module\.yml'
        $variables = Get-Content -Raw (Join-Path $script:root 'repository-management' 'repository-sync' 'terraform' 'modules' 'azure' 'variables.tf')
        foreach ($name in @('identity_name', 'github_workflow_ref')) {
            $variable = [regex]::Match($variables, '(?sm)^variable "' + $name + '" \{.*?^\}').Value
            $variable | Should -Match '\bdefault\s*=\s*null\b'
        }
        $jobWorkflowPath = [regex]::Match($variables, '(?sm)^variable "github_job_workflow_path" \{.*?^\}').Value
        $jobWorkflowPath | Should -Match 'no Git ref'
        $jobWorkflowPath | Should -Match '\bdefault\s*=\s*null\b'
        $jobWorkflowPath | Should -Match 'var\.github_job_workflow_path == null \? !var\.github_module_federation_enabled'
        foreach ($name in @(
                'github_monorepo_repository_id',
                'github_monorepo_environment_names'
            )) {
            $variables | Should -Match ('variable "' + $name + '"')
        }
        $monorepos = Get-Content -Raw (Join-Path $script:root 'repository-management' 'bicep-test-tenant-sync' 'terraform' 'main.tf')
        $monorepos | Should -Match 'github_module_federation_enabled\s*=\s*false'
        $monorepos | Should -Not -Match 'github_job_workflow_path'
        $monorepos | Should -Match 'validation_federation_enabled\s*=\s*!local\.terraform_monorepo'
        $original | Should -Match 'parent_id\s*=\s*local.identity_resource_id'
        $original | Should -Match 'locks\s*=\s*\[local.identity_resource_id\]'
        $locals | Should -Match 'validation\s*=\s*\{'
        $locals | Should -Match 'name\s*=\s*"\$\{local.federation_identity_name\}-fic-v-avm-validation"'
        $locals | Should -Match 'repository_id\s*=\s*var.repository_sync_repository_id'
        $locals | Should -Not -Match 'repository_owner_id:[0-9]|repository_id:[0-9]'
        $locals | Should -Not -Match 'ref:refs/heads/'
        $ordinary = Get-Content -Raw (Join-Path $script:root 'repository-management' 'repository-sync' 'terraform' 'main.tf')
        $ordinary | Should -Match 'source\s*=\s*"\./modules/azure"'
        $ordinary | Should -Match 'repository_sync_repository_id\s*=\s*var.repository_sync_repository_id'
        $ordinary | Should -Not -Match 'resource\s+"azapi_resource"\s+"identity"'
        $ordinary | Should -Not -Match '(?m)^\s*(identity_name|github_workflow_ref)\s*='
        $ordinary | Should -Match 'github_job_workflow_path\s*=\s*var.github_job_workflow_path'
        $ordinary | Should -Match 'github_monorepo_repository_id\s*=\s*var.github_monorepo_repository_id'
        $ordinary | Should -Match 'github_monorepo_environment_names\s*=\s*var.github_monorepo_environment_names'
    }

    It 'keeps environment identities stable for repository federation' {
        $ordinary = Get-Content -Raw (Join-Path $script:root 'repository-management' 'repository-sync' 'terraform' 'main.tf')
        $environments = [regex]::Match($ordinary, 'github_repository_environment_names\s*=\s*\[([^\]]+)\]').Groups[1].Value
        [regex]::Matches($environments, 'var\.github_repository_[a-z_]+_environment_name').Value | Should -Be @(
            'var.github_repository_pr_check_environment_name'
            'var.github_repository_integration_test_environment_name'
            'var.github_repository_examples_test_execution_environment_name'
        )
        $ordinary | Should -Match 'github_repository_examples_test_environment_name\s*=\s*var\.github_repository_examples_test_environment_name'
        $github = Get-Content -Raw (Join-Path $script:root 'repository-management' 'repository-sync' 'terraform' 'modules' 'github' 'github.repository.environment.tf')
        $github | Should -Match 'examples_test\s*=\s*var\.github_repository_examples_test_environment_name'
    }

    It 'exposes only the verified BAMI test settings to plan-only consumers' {
        $output = Get-Content -Raw (Join-Path $script:root 'repository-management' 'repository-sync' 'terraform' 'outputs.tf')
        $output | Should -Match '(?s)output "test_settings" \{\s*description\s*=\s*"[^"]+"\s*value\s*=\s*local.test_settings\s*\}'
        $locals = Get-Content -Raw (Join-Path $script:root 'repository-management' 'repository-sync' 'terraform' 'locals.tf')
        $locals | Should -Not -Match 'module.azure|var.test_subscription_ids'
        $locals | Should -Match 'tenant_id\s*=\s*var.bami_test_settings.tenant_id\b'
        $locals | Should -Match 'for subscription in var.bami_test_settings.test_subscription_ids'
        $locals | Should -Match 'if try\(subscription.tag, "General"\) == "General"'
        $locals | Should -Match 'client_id\s*=\s*module.bami\[0\].client_id'
        $settings = Get-AvmBamiSettings -Values (New-AvmTestBamiSettings)
        $subscriptions = ConvertFrom-AvmTestTenantJson -Json $settings.TEST_BAMI_SUBSCRIPTION_IDS
        $subscriptions.Count | Should -Be 28
        $subscriptions.id | Should -Not -Contain $settings.TEST_BAMI_ADMIN_SUBSCRIPTION_ID
        $subscriptions.id | Should -Not -Contain $settings.TEST_BAMI_PERSISTENT_SUBSCRIPTION_ID
    }

    It 'validates selected settings and the trusted BAMI run context before mutations without an activation switch' {
        $source = Get-Content -Raw (Join-Path $script:root 'repository-management' 'repository-sync' 'scripts' 'Invoke-RepositorySync.ps1')
        $source | Should -Not -Match 'bamiTestTenantSyncEnabled|PendingTestTenantActivation|stateLayout|state_layout|unified-v1'
        $source | Should -Match 'Resolve-AvmRepositorySyncContext -RepoId \$repoId -Repository \$orgAndRepoName'
        $source | Should -Match '-AllowRepositoryBranchApply \$allowRepositoryBranchApply'
        $source | Should -Match '\$useGalleryAuthoringModule = \('
        $source | Should -Match 'Test-AvmCanonicalTerraformRepository -Repository \(\[string\]\$repositorySyncContext\.Repository\.full_name\) -ModuleId \$repoId'
        $source | Should -Not -Match 'avm-ptn-example-repo'
        $source | Should -Match '-useGalleryAuthoringModule:\$useGalleryAuthoringModule'
        $source.IndexOf('Resolve-AvmRepositorySyncContext') | Should -BeLessThan $source.IndexOf('Clear-TerraformWorkspace')
        $source.IndexOf('Resolve-RepositoryTestTenantSettings') | Should -BeGreaterThan 0
        $source.IndexOf('Resolve-RepositoryTestTenantSettings') | Should -BeLessThan $source.IndexOf('Clear-TerraformWorkspace')
        $source.IndexOf('Resolve-AvmRepositorySyncContext') | Should -BeGreaterThan $source.IndexOf('Resolve-RepositoryTestTenantSettings')
        $source.IndexOf('Resolve-AvmRepositorySyncContext') | Should -BeLessThan $source.IndexOf('Clear-TerraformWorkspace')
        $source.IndexOf('Resolve-RepositoryTestTenantSettings') | Should -BeLessThan $source.IndexOf('Remove-LegacyBranchProtection')
        $source | Should -Not -Match 'Invoke-AvmBamiRepositoryIdentity|candidateSettings'
        $source | Should -Match 'ConvertTo-AvmRepositoryTerraformSettings'
        $workflow = Get-Content -Raw (Join-Path $script:root '.github' 'workflows' 'repository-management-sync.yml')
        $workflow | Should -Match '-bamiSettings \$bamiSettings'
        $source | Should -Match '\[string\]\$repositorySyncRepositoryId = \$env:GITHUB_REPOSITORY_ID'
        $workflow | Should -Not -Match '-repositorySyncRepositoryId'
        $workflow | Should -Not -Match 'AVM_BAMI_TEST_TENANT_SYNC_ENABLED|bamiTestTenantSyncEnabled|AVM_REPOSITORY_SYNC_STATE_LAYOUT|StateLayout'
        $workflow | Should -Not -Match 'Write-Output "Token:'
        $helper = Get-Content -Raw (Join-Path $script:root 'repository-management' 'repository-sync' 'scripts' 'lib' 'TestTenant.ps1')
        $helper | Should -Match 'Assert-AvmBamiRepositorySyncRunContext -PlanOnly \$PlanOnly'
        $helper | Should -Match 'Test-AvmCanonicalTerraformRepository -Repository \(\[string\]\$ResolvedRepository\.full_name\) -ModuleId \$RepoId'
        $helper | Should -Not -Match 'avm-ptn-example-repo'
        $helper | Should -Match '\$env:GITHUB_ACTIONS -cne ''true'''
        $helper | Should -Match '\$env:GITHUB_REPOSITORY -cne ''Azure/azure-verified-modules-tools'''
        $helper | Should -Match '\$env:GITHUB_EVENT_NAME -ceq ''workflow_dispatch'''
        $helper | Should -Match '\$env:GITHUB_REF -cne ''refs/heads/main'''
        $helper | Should -Not -Match 'state (mv|rm|push|pull)|force-unlock|Import-Az|az login|Set-Az|StateLayout|unified-v1'
        $variables = Get-Content -Raw (Join-Path $script:root 'repository-management' 'repository-sync' 'terraform' 'variables.tf')
        $variables | Should -Not -Match 'state_layout|unified-v1'
    }
}
