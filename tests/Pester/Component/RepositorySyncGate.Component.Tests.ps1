BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:driver = Join-Path $script:root 'repository-management' 'repository-sync' 'scripts' 'Invoke-RepositorySync.ps1'
    $lib = Join-Path (Split-Path $script:driver -Parent) 'lib'
    foreach ($name in @('Logging', 'RetryHelpers', 'RepositoryConfig', 'RepoTree', 'AvmPreCommit', 'RepositoryCandidate', 'BranchProtection', 'UnmanagedRulesets', 'CodeQlDefaultSetup', 'ForkApprovalPolicy', 'TeamsAndUsers', 'TestTenant')) {
        . (Join-Path $lib "$name.ps1")
    }
    . (Join-Path $script:root 'tests' 'fixtures' 'TestTenant.ps1')
}

Describe 'Repository sync unified driver' -Tag Component {
    BeforeEach {
        $script:previousEnvironment = @{}
        foreach ($name in @('GITHUB_ACTIONS', 'GITHUB_REPOSITORY', 'GITHUB_REPOSITORY_ID', 'GITHUB_REF', 'GITHUB_EVENT_NAME', 'AVM_REPOSITORY_SYNC_STATE_LAYOUT')) {
            $script:previousEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        [Environment]::SetEnvironmentVariable('AVM_REPOSITORY_SYNC_STATE_LAYOUT', [NullString]::Value, 'Process')
        $env:GITHUB_ACTIONS = 'true'
        $env:GITHUB_REPOSITORY = 'Azure/azure-verified-modules-tools'
        $env:GITHUB_REPOSITORY_ID = '1239632211'
        $env:GITHUB_REF = 'refs/heads/main'
        $env:GITHUB_EVENT_NAME = 'schedule'
        $script:terraformRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:terraformRoot -Force
        $script:configPath = Join-Path $TestDrive 'repository-config.json'
        $script:config = @{
            terraformMonorepo = @{
                repository = 'Azure/avm'
                repositoryId = 1480483029
                ownerId = 6844498
                defaultBranch = 'main'
                requiredCheck = 'Report check status'
            }
            repositoryGroups = @(@{
                    name = 'default'; order = -1; repositories = @('*'); testTenant = 'bami'
                    entraGroups                                     = @('avm-test-entra-readers', 'avm-test-management-group-owners')
                    workloadIdentityFederationSubjectClaimOverrides = @{
                        jobWorkflowPath = 'Azure/azure-verified-modules-tools/.github/workflows/terraform-module.yml'
                    }
                })
        }
        $script:config | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:configPath
        $script:arguments = @{
            repoId                     = 'avm-ptn-example-repo'
            repoUrl                    = 'https://github.com/Azure/terraform-azurerm-avm-ptn-example-repo'
            repoConfigFilePath         = $script:configPath
            terraformModulePath        = $script:terraformRoot
            outputDirectory            = $TestDrive
            stateTenantId              = '44444444-4444-4444-8444-444444444444'
            stateSubscriptionId        = '55555555-5555-4555-8555-555555555555'
            stateClientId              = '66666666-6666-4666-8666-666666666666'
            stateStorageAccountName    = 'tmestorage'
            stateContainerName         = 'tme-state'
            bamiSettings               = New-AvmTestBamiSettings
            repositorySyncRepositoryId = '1239632211'
            terraformMonorepoModule = @()
        }
        $script:terraformMetadataModule = [pscustomobject]@{
            ModuleId = 'avm-ptn-example-repo'
            ModulePath = 'tf/ptn/example-repo'
            Repository = 'Azure/terraform-azurerm-avm-ptn-example-repo'
            RegistryAddress = 'Azure/avm-ptn-example-repo/azurerm'
        }
        $script:fixture = @{
            Events              = [System.Collections.Generic.List[string]]::new()
            FailAt              = ''
            CandidatePlan       = New-AvmTestRepositorySyncPlan -KnownClient
            CandidateHasChanges = $false
            Tools               = [pscustomobject]@{
                full_name = 'Azure/azure-verified-modules-tools'; id = 1239632211; fork = $false
                owner = [pscustomobject]@{ login = 'Azure'; id = 6844498 }
            }
            Repository          = [pscustomobject]@{
                full_name = 'Azure/terraform-azurerm-avm-ptn-example-repo'; id = 1234; fork = $false
                owner = [pscustomobject]@{ login = 'Azure'; id = 6844498 }
            }
            AzureLocalAdapterValue = $null
        }
        $script:fixture.CandidatePlan.planned_values.outputs.test_settings = @{
            value = ConvertTo-AvmBamiConsumerSettings `
                -Identity $script:fixture.CandidatePlan.planned_values.outputs.test_identity.value `
                -Settings $script:arguments.bamiSettings -Repository $script:fixture.Repository
        }
        $fixture = $script:fixture
        Mock Invoke-RepositoryGitHubApi ({
            param($Endpoint)
            $fixture.Events.Add("api:$Endpoint")
            if ($Endpoint -ceq 'repos/Azure/azure-verified-modules-tools') { return $fixture.Tools }
            if ($Endpoint -ceq 'repos/Azure/terraform-azurerm-avm-ptn-example-repo') { return $fixture.Repository }
            if ($Endpoint -ceq
                'repos/Azure/terraform-azurerm-avm-ptn-example-repo/actions/variables/AVM_AZURE_LOCAL_ENVIRONMENT_ADAPTER') {
                if ([string]::IsNullOrEmpty($fixture.AzureLocalAdapterValue)) {
                    throw [System.InvalidOperationException]::new('GitHub operation failed: HTTP 404: Not Found')
                }
                return @{
                    name = 'AVM_AZURE_LOCAL_ENVIRONMENT_ADAPTER'
                    value = $fixture.AzureLocalAdapterValue
                }
            }
            throw 'Unexpected API endpoint in isolated driver test.'
        }.GetNewClosure())
        Mock Get-RepositoryTerraformMonorepoMigrationState { $false }
        Mock Invoke-RepositorySyncProcess { throw 'External process forbidden in isolated driver test.' }
        Mock Start-Process { throw 'Legacy process forbidden in isolated driver test.' }
        Mock Clear-TerraformWorkspace ({ $fixture.Events.Add('cleanup') }.GetNewClosure())
        Mock Get-RepositoryDefaultBranchTree ({
                $fixture.Events.Add('tree')
                @{ Success = $true; DefaultBranch = 'main' }
            }.GetNewClosure())
        Mock Resolve-GitHubTeams ({
                param($issueLog)
                $fixture.Events.Add('teams')
                @{ GithubTeams = @{}; IssueLog = @($issueLog) }
            }.GetNewClosure())
        Mock Invoke-TerraformInit ({ param($issueLog) $fixture.Events.Add('init'); $issueLog }.GetNewClosure())
        Mock Invoke-TerraformPlanAndApply ({
                param($issueLog)
                $fixture.Events.Add('terraform')
                if ($fixture.FailAt -ceq 'terraform') { throw 'verified Terraform operation failed' }
                $issueLog
            }.GetNewClosure())
        Mock Invoke-RepositorySyncTerraform ({
                param($Arguments, $Json)
                if (-not $Json) { throw 'Only private candidate output reads are permitted.' }
                if ($Arguments[0] -ceq 'show') { return $fixture.CandidatePlan }
                if ($Arguments[0] -ceq 'output') { return $fixture.CandidatePlan.planned_values.outputs }
                throw 'Unexpected Terraform operation in candidate preparation.'
            }.GetNewClosure())
        Mock Set-RepositoryForkApprovalPolicy ({
                $fixture.Events.Add('fork-approval')
                if ($fixture.FailAt -ceq 'fork-approval') { throw 'fork workflow approval configuration failed' }
                [pscustomobject]@{ Status = 'Unchanged' }
            }.GetNewClosure())
        Mock Remove-LegacyBranchProtection ({
                param($issueLog)
                $fixture.Events.Add('protection')
                @{ IssueLog = @($issueLog) }
            }.GetNewClosure())
        Mock Remove-UnmanagedRulesets ({ param($issueLog) $fixture.Events.Add('rulesets'); @{ IssueLog = @($issueLog) } }.GetNewClosure())
        Mock Disable-CodeQlDefaultSetup ({ param($issueLog) $fixture.Events.Add('codeql'); @{ IssueLog = @($issueLog) } }.GetNewClosure())
        Mock Remove-DirectCollaborators ({ param($issueLog) $fixture.Events.Add('collaborators'); $issueLog }.GetNewClosure())
        Mock Remove-UnmanagedRepositoryTeams ({ param($issueLog) $fixture.Events.Add('unmanaged-teams'); $issueLog }.GetNewClosure())
        Mock Invoke-AvmPreCommitForRepository ({
                param($issueLog)
                $fixture.Events.Add('files')
                if ($fixture.FailAt -ceq 'files') { throw 'authoring pre-commit failed' }
                @{ HasChanges = $fixture.CandidateHasChanges; IssueLog = @($issueLog) }
            }.GetNewClosure())
        Mock Invoke-AvmPolicySyncForRepository ({
                $fixture.Events.Add('policy')
                @{ Status = 'Planned'; HasChanges = $true }
            }.GetNewClosure())
    }

    AfterEach {
        foreach ($name in $script:previousEnvironment.Keys) {
            $value = $script:previousEnvironment[$name]
            [Environment]::SetEnvironmentVariable($name, ($null -eq $value ? [NullString]::Value : $value), 'Process')
        }
        Should -Invoke Invoke-RepositorySyncProcess -Exactly 0 -ParameterFilter {
            -not ($Arguments -like 'repos/Azure/avm/actions/variables*')
        }
        Should -Invoke Start-Process -Exactly 0
    }

    It 'uses one root without a cutover setting with plan-only <PlanOnly> on <Event>' -ForEach @(
        @{ PlanOnly = $false; Event = 'workflow_dispatch' }
        @{ PlanOnly = $true; Event = 'workflow_dispatch' }
        @{ PlanOnly = $false; Event = 'schedule' }
        @{ PlanOnly = $false; Event = 'repository_dispatch' }
    ) {
        $script:arguments.planOnly = $PlanOnly
        $env:GITHUB_EVENT_NAME = $Event
        $null = & $script:driver @script:arguments
        $script:fixture.Events | Should -Be @(
            'api:repos/Azure/azure-verified-modules-tools',
            'api:repos/Azure/terraform-azurerm-avm-ptn-example-repo',
            'tree', 'teams', 'cleanup', 'init', 'terraform',
            'fork-approval', 'protection', 'rulesets', 'codeql', 'collaborators', 'unmanaged-teams', 'files'
        )
        $variables = Get-Content -Raw -LiteralPath (Join-Path $script:terraformRoot 'terraform.tfvars.json') | ConvertFrom-Json -AsHashtable
        $variables.bami_test_settings.ContainsKey('client_id') | Should -BeFalse
        $variables.bami_test_settings.Count | Should -Be 8
        $variables.repository_sync_repository_id | Should -Be '1239632211'
        $variables.github_job_workflow_path | Should -Be 'Azure/azure-verified-modules-tools/.github/workflows/terraform-module.yml'
        $variables.ContainsKey('state_layout') | Should -BeFalse
        $variables.entra_group_names | Should -Be @('avm-test-entra-readers', 'avm-test-management-group-owners')
        $expected = $PlanOnly
        Should -Invoke Invoke-TerraformPlanAndApply -Exactly 1 -ParameterFilter { $planOnly -eq $expected }
        Should -Invoke Set-RepositoryForkApprovalPolicy -Exactly 1 -ParameterFilter {
            $PlanOnly -eq $expected -and $Repository -ceq 'Azure/terraform-azurerm-avm-ptn-example-repo'
        }
        Should -Invoke Invoke-AvmPreCommitForRepository -Exactly 1 -ParameterFilter { $planOnly -eq $expected }
        Should -Invoke Invoke-TerraformInit -Exactly 1 -ParameterFilter {
            $stateTenantId -ceq '44444444-4444-4444-8444-444444444444' -and
            $environment.ARM_TENANT_ID -ceq '10000000-0000-4000-8000-000000000001'
        }
        Should -Invoke Invoke-TerraformPlanAndApply -Exactly 1 -ParameterFilter {
            $stateTenantId -ceq '44444444-4444-4444-8444-444444444444' -and
            $stateSubscriptionId -ceq '55555555-5555-4555-8555-555555555555' -and
            $stateClientId -ceq '66666666-6666-4666-8666-666666666666' -and
            $stateStorageAccountName -ceq 'tmestorage' -and $stateContainerName -ceq 'tme-state' -and
            $environment.ARM_CLIENT_ID -ceq '10000000-0000-4000-8000-000000000002'
        }
        Should -Invoke Invoke-TerraformPlanAndApply -Exactly 1 -ParameterFilter {
            $jobWorkflowPath -ceq 'Azure/azure-verified-modules-tools/.github/workflows/terraform-module.yml'
        }
    }

    It 'publishes the verified Azure Local lock and explicit identity groups to marked repositories' {
        $script:config.repositoryGroups += @{
            name = 'azure-local'
            repositories = @('avm-ptn-example-repo')
            azureLocalEnvironment = 'consumer'
        }
        $script:config | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:configPath
        $subscription = '22222222-2222-4222-8222-222222222222'
        $digest = [Convert]::ToHexString(
            [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($subscription))
        ).ToLowerInvariant()
        $script:arguments.azureLocalEnvironmentLock = @{
            schemaVersion = 1
            storageAccountResourceId =
                '/subscriptions/11111111-1111-4111-8111-111111111111/resourceGroups/rg-avm-ci-state/providers/Microsoft.Storage/storageAccounts/avmreceipts'
            containerName = 'avm-azure-local-locks'
            blobName = "avm-hci-$digest"
            fixtureResourceGroupId = "/subscriptions/$subscription/resourceGroups/rg-avm-ci-azure-local-control"
        } | ConvertTo-Json -Compress
        $script:arguments.azureLocalEntraGroups =
            '["avm-test-azure-local-lock-operators","avm-test-subscription-persistent-readers"]'
        $script:fixture.AzureLocalAdapterValue = @{
            schemaVersion = 1
            terraformVariables = @{
                custom_location_id = 'customLocationResourceId'
            }
        } | ConvertTo-Json -Compress

        $null = & $script:driver @script:arguments
        $variables = Get-Content -Raw -LiteralPath (Join-Path $script:terraformRoot 'terraform.tfvars.json') |
            ConvertFrom-Json -AsHashtable
        $variables.azure_local_environment_lock.schemaVersion | Should -Be 1
        $variables.azure_local_environment_mode | Should -BeExactly 'consumer'
        $variables.azure_local_environment_lock.blobName | Should -BeExactly "avm-hci-$digest"
        $variables.entra_group_names | Should -Be @(
            'avm-test-entra-readers',
            'avm-test-management-group-owners',
            'avm-test-azure-local-lock-operators',
            'avm-test-subscription-persistent-readers'
        )
        Should -Invoke Invoke-TerraformPlanAndApply -Exactly 1 -ParameterFilter {
            ($entraGroupNames -join ',') -ceq (@(
                'avm-test-entra-readers',
                'avm-test-management-group-owners',
                'avm-test-azure-local-lock-operators',
                'avm-test-subscription-persistent-readers'
            ) -join ',')
        }
    }

    It 'retains the existing path when a consumer adapter is not published' {
        $script:config.repositoryGroups += @{
            name = 'azure-local'
            repositories = @('avm-ptn-example-repo')
            azureLocalEnvironment = 'consumer'
        }
        $script:config | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:configPath
        $subscription = '22222222-2222-4222-8222-222222222222'
        $digest = [Convert]::ToHexString(
            [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($subscription))
        ).ToLowerInvariant()
        $script:arguments.azureLocalEnvironmentLock = @{
            schemaVersion = 1
            storageAccountResourceId =
                '/subscriptions/11111111-1111-4111-8111-111111111111/resourceGroups/rg-avm-ci-state/providers/Microsoft.Storage/storageAccounts/avmreceipts'
            containerName = 'avm-azure-local-locks'
            blobName = "avm-hci-$digest"
            fixtureResourceGroupId = "/subscriptions/$subscription/resourceGroups/rg-avm-ci-azure-local-control"
        } | ConvertTo-Json -Compress
        $script:arguments.azureLocalEntraGroups = '["avm-test-azure-local-lock-operators"]'

        $null = & $script:driver @script:arguments
        $variables = Get-Content -Raw -LiteralPath (Join-Path $script:terraformRoot 'terraform.tfvars.json') |
            ConvertFrom-Json -AsHashtable
        $variables.ContainsKey('azure_local_environment_lock') | Should -BeFalse
        $variables.ContainsKey('azure_local_environment_mode') | Should -BeFalse
        $variables.entra_group_names | Should -Be @(
            'avm-test-entra-readers',
            'avm-test-management-group-owners'
        )
    }

    It 'rejects a malformed published consumer adapter' {
        $script:config.repositoryGroups += @{
            name = 'azure-local'
            repositories = @('avm-ptn-example-repo')
            azureLocalEnvironment = 'consumer'
        }
        $script:config | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:configPath
        $subscription = '22222222-2222-4222-8222-222222222222'
        $digest = [Convert]::ToHexString(
            [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($subscription))
        ).ToLowerInvariant()
        $script:arguments.azureLocalEnvironmentLock = @{
            schemaVersion = 1
            storageAccountResourceId =
                '/subscriptions/11111111-1111-4111-8111-111111111111/resourceGroups/rg-avm-ci-state/providers/Microsoft.Storage/storageAccounts/avmreceipts'
            containerName = 'avm-azure-local-locks'
            blobName = "avm-hci-$digest"
            fixtureResourceGroupId = "/subscriptions/$subscription/resourceGroups/rg-avm-ci-azure-local-control"
        } | ConvertTo-Json -Compress
        $script:arguments.azureLocalEntraGroups = '["avm-test-azure-local-lock-operators"]'
        $script:fixture.AzureLocalAdapterValue =
            '{"schemaVersion":1,"terraformVariables":{"not-a-field":"fixtureFingerprint"}}'

        { & $script:driver @script:arguments } |
            Should -Throw '*validated version 1 JSON object*'
        Test-Path -LiteralPath (Join-Path $script:terraformRoot 'terraform.tfvars.json') | Should -BeFalse
    }

    It 'preserves existing behavior for a marked consumer without Azure Local inputs' {
        $script:config.repositoryGroups += @{
            name = 'azure-local'
            repositories = @('avm-ptn-example-repo')
            azureLocalEnvironment = 'consumer'
        }
        $script:config | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:configPath

        $null = & $script:driver @script:arguments
        $variables = Get-Content -Raw -LiteralPath (Join-Path $script:terraformRoot 'terraform.tfvars.json') |
            ConvertFrom-Json -AsHashtable
        $variables.ContainsKey('azure_local_environment_lock') | Should -BeFalse
        $variables.ContainsKey('azure_local_environment_mode') | Should -BeFalse
        $variables.entra_group_names | Should -Be @(
            'avm-test-entra-readers',
            'avm-test-management-group-owners'
        )
    }

    It 'does not route <Mode> modules into consumer fixture activation' -ForEach @(
        @{ Mode = 'lifecycle' }
        @{ Mode = 'migration' }
    ) {
        $script:config.repositoryGroups += @{
            name = 'azure-local'
            repositories = @('avm-ptn-example-repo')
            azureLocalEnvironment = $Mode
        }
        $script:config | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:configPath
        $subscription = '22222222-2222-4222-8222-222222222222'
        $digest = [Convert]::ToHexString(
            [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($subscription))
        ).ToLowerInvariant()
        $script:arguments.azureLocalEnvironmentLock = @{
            schemaVersion = 1
            storageAccountResourceId =
                '/subscriptions/11111111-1111-4111-8111-111111111111/resourceGroups/rg-avm-ci-state/providers/Microsoft.Storage/storageAccounts/avmreceipts'
            containerName = 'avm-azure-local-locks'
            blobName = "avm-hci-$digest"
            fixtureResourceGroupId = "/subscriptions/$subscription/resourceGroups/rg-avm-ci-azure-local-control"
        } | ConvertTo-Json -Compress
        $script:arguments.azureLocalEntraGroups = '["avm-test-azure-local-lock-operators"]'

        $null = & $script:driver @script:arguments
        $variables = Get-Content -Raw -LiteralPath (Join-Path $script:terraformRoot 'terraform.tfvars.json') |
            ConvertFrom-Json -AsHashtable
        $variables.ContainsKey('azure_local_environment_lock') | Should -BeFalse
        $variables.ContainsKey('azure_local_environment_mode') | Should -BeFalse
        $variables.entra_group_names | Should -Be @(
            'avm-test-entra-readers',
            'avm-test-management-group-owners'
        )
    }

    It 'fails closed for a marked Azure Local repository without identity groups' {
        $script:config.repositoryGroups += @{
            name = 'azure-local'
            repositories = @('avm-ptn-example-repo')
            azureLocalEnvironment = 'consumer'
        }
        $script:config | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:configPath
        $subscription = '22222222-2222-4222-8222-222222222222'
        $digest = [Convert]::ToHexString(
            [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($subscription))
        ).ToLowerInvariant()
        $script:arguments.azureLocalEnvironmentLock = @{
            schemaVersion = 1
            storageAccountResourceId =
                '/subscriptions/11111111-1111-4111-8111-111111111111/resourceGroups/rg-avm-ci-state/providers/Microsoft.Storage/storageAccounts/avmreceipts'
            containerName = 'avm-azure-local-locks'
            blobName = "avm-hci-$digest"
            fixtureResourceGroupId = "/subscriptions/$subscription/resourceGroups/rg-avm-ci-azure-local-control"
        } | ConvertTo-Json -Compress
        $script:fixture.AzureLocalAdapterValue = @{
            schemaVersion = 1
            terraformVariables = @{ custom_location_id = 'customLocationResourceId' }
        } | ConvertTo-Json -Compress

        { & $script:driver @script:arguments } | Should -Throw '*must be supplied together*'
        $script:fixture.Events | Should -Be @(
            'api:repos/Azure/terraform-azurerm-avm-ptn-example-repo/actions/variables/AVM_AZURE_LOCAL_ENVIRONMENT_ADAPTER'
        )
        Test-Path -LiteralPath (Join-Path $script:terraformRoot 'terraform.tfvars.json') | Should -BeFalse
    }

    It 'fails closed when only one Azure Local source is configured' {
        $script:config.repositoryGroups += @{
            name = 'azure-local'
            repositories = @('avm-ptn-example-repo')
            azureLocalEnvironment = 'consumer'
        }
        $script:config | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:configPath
        $script:arguments.azureLocalEntraGroups = '["avm-test-azure-local-lock-operators"]'
        $script:fixture.AzureLocalAdapterValue = @{
            schemaVersion = 1
            terraformVariables = @{ custom_location_id = 'customLocationResourceId' }
        } | ConvertTo-Json -Compress

        { & $script:driver @script:arguments } | Should -Throw '*must be supplied together*'
        $script:fixture.Events | Should -Be @(
            'api:repos/Azure/terraform-azurerm-avm-ptn-example-repo/actions/variables/AVM_AZURE_LOCAL_ENVIRONMENT_ADAPTER'
        )
        Test-Path -LiteralPath (Join-Path $script:terraformRoot 'terraform.tfvars.json') | Should -BeFalse
    }

    It 'ignores a retired cutover environment value: <Value>' -ForEach @(
        @{ Value = 'split' }
        @{ Value = 'unified-v1' }
    ) {
        $env:AVM_REPOSITORY_SYNC_STATE_LAYOUT = $Value
        $null = & $script:driver @script:arguments
        Should -Invoke Invoke-TerraformPlanAndApply -Exactly 1
        $script:fixture.Events[-1] | Should -Be 'files'
        $variables = Get-Content -Raw -LiteralPath (Join-Path $script:terraformRoot 'terraform.tfvars.json') | ConvertFrom-Json -AsHashtable
        $variables.ContainsKey('state_layout') | Should -BeFalse
    }

    It 'uses the same Terraform federation inputs before and after cutover' {
        $script:arguments.planOnly = $true
        $variablesPath = Join-Path $script:terraformRoot 'terraform.tfvars.json'
        $group = @{
            name = 'migration-paused'; repositories = @('avm-ptn-example-repo')
            syncPaused = $true; createMonorepoFederation = $false
        }
        $script:config.repositoryGroups += $group
        $script:config | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:configPath

        $null = & $script:driver @script:arguments
        $off = Get-Content -Raw -LiteralPath $variablesPath | ConvertFrom-Json -AsHashtable
        $off.Contains('github_monorepo_repository_id') | Should -BeFalse
        $off.Contains('github_monorepo_repository_name') | Should -BeFalse
        $off.Contains('github_monorepo_environment_names') | Should -BeFalse

        $group.createMonorepoFederation = $true
        $script:config | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:configPath
        $null = & $script:driver @script:arguments
        $legacy = Get-Content -Raw -LiteralPath $variablesPath | ConvertFrom-Json -AsHashtable
        $legacy.github_monorepo_repository_id | Should -BeExactly '1480483029'
        $legacy.github_monorepo_repository_name | Should -BeExactly 'avm'
        $legacy.github_monorepo_environment_names.Count | Should -Be 1
        $legacy.github_monorepo_environment_names[0] | Should -BeExactly 'tf-avm-ptn-example-repo'
        $legacy.Contains('terraform_monorepo_migration_state') | Should -BeFalse
        Should -Invoke Invoke-AvmPreCommitForRepository -Exactly 2

        $group.repositories = @()
        $script:config | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:configPath
        $script:arguments.terraformMonorepoModule = @($script:terraformMetadataModule)
        $null = & $script:driver @script:arguments
        $published = Get-Content -Raw -LiteralPath $variablesPath | ConvertFrom-Json -AsHashtable
        $published.github_monorepo_repository_id | Should -BeExactly $legacy.github_monorepo_repository_id
        $published.github_monorepo_repository_name | Should -BeExactly $legacy.github_monorepo_repository_name
        $published.github_monorepo_environment_names.Count | Should -Be 1
        $published.github_monorepo_environment_names[0] | Should -BeExactly $legacy.github_monorepo_environment_names[0]
        $published.terraform_monorepo_migration_state | Should -BeExactly 'publishing-only'
        Should -Invoke Invoke-TerraformPlanAndApply -Exactly 2 -ParameterFilter {
            $monorepoModuleId -ceq 'avm-ptn-example-repo' -and $terraformMonorepo.RepositoryId -eq 1480483029
        }
    }

    It 'records the verified test identity for run-level publication on a trusted apply' {
        $env:GITHUB_EVENT_NAME = 'workflow_dispatch'
        $script:arguments.planOnly = $false
        $script:arguments.monorepoIdentityPath = Join-Path $TestDrive 'monorepo-identity.json'
        $script:arguments.terraformMonorepoModule = @($script:terraformMetadataModule)
        $script:config.terraformMonorepo.testEnvironmentModules = @{ 'avm-ptn-example-repo' = 'tf/ptn/example-repo' }
        $script:config | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:configPath
        Mock Invoke-RepositorySyncProcess { throw 'Module jobs must not write Azure/avm variables.' } -ParameterFilter {
            $Arguments -like 'repos/Azure/avm/actions/variables*'
        }

        $null = & $script:driver @script:arguments

        Should -Invoke Invoke-TerraformPlanAndApply -Exactly 1 -ParameterFilter { -not $planOnly }
        $identity = Get-Content -LiteralPath $script:arguments.monorepoIdentityPath -Raw | ConvertFrom-Json -AsHashtable
        $identity.modulePath | Should -BeExactly 'tf/ptn/example-repo'
        $identity.clientId | Should -BeExactly '10000000-0000-4000-8000-000000000006'
        $identity.tenantId | Should -BeExactly $script:arguments.bamiSettings.TEST_BAMI_TENANT_ID
        $pool = $identity.subscriptionIds | ConvertFrom-Json
        $planPool = $script:fixture.CandidatePlan.planned_values.outputs.test_settings.value.test_subscription_ids
        $pool.id | Should -Be $planPool.id
        $pool.name | Should -Be $planPool.name
    }

    It 'keeps a paused monorepo bootstrap apply identity-only' {
        $env:GITHUB_EVENT_NAME = 'workflow_dispatch'
        $script:arguments.planOnly = $false
        $script:arguments.monorepoIdentityPath = Join-Path $TestDrive 'paused-monorepo-identity.json'
        $script:arguments.candidateOutputDirectory = Join-Path $TestDrive 'paused-candidate'
        $script:arguments.terraformMonorepoModule = @($script:terraformMetadataModule)
        $script:config.terraformMonorepo.testEnvironmentModules = @{
            'avm-ptn-example-repo' = 'tf/ptn/example-repo'
        }
        $script:config.repositoryGroups += @{
            name = 'migration-paused'
            syncPaused = $true
            createMonorepoFederation = $true
            repositories = @('avm-ptn-example-repo')
        }
        $script:config | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:configPath

        $null = & $script:driver @script:arguments

        $script:fixture.Events | Should -Not -Contain 'fork-approval'
        $script:fixture.Events | Should -Not -Contain 'protection'
        $script:fixture.Events | Should -Not -Contain 'rulesets'
        $script:fixture.Events | Should -Not -Contain 'codeql'
        $script:fixture.Events | Should -Not -Contain 'collaborators'
        $script:fixture.Events | Should -Not -Contain 'unmanaged-teams'
        $script:fixture.Events | Should -Not -Contain 'files'
        Should -Invoke Invoke-TerraformPlanAndApply -Exactly 1 -ParameterFilter { -not $planOnly }
        Should -Invoke Set-RepositoryForkApprovalPolicy -Exactly 0
        Should -Invoke Remove-LegacyBranchProtection -Exactly 0
        Should -Invoke Remove-UnmanagedRulesets -Exactly 0
        Should -Invoke Disable-CodeQlDefaultSetup -Exactly 0
        Should -Invoke Remove-DirectCollaborators -Exactly 0
        Should -Invoke Remove-UnmanagedRepositoryTeams -Exactly 0
        Should -Invoke Invoke-AvmPreCommitForRepository -Exactly 0
        Test-Path -LiteralPath $script:arguments.monorepoIdentityPath | Should -BeTrue
        $candidate = Get-Content -LiteralPath (Join-Path $script:arguments.candidateOutputDirectory 'candidate.json') -Raw |
            ConvertFrom-Json -AsHashtable
        $candidate.phase | Should -BeExactly 'skipped'
    }

    It 'refuses to record a monorepo identity from a plan' {
        $script:arguments.planOnly = $true
        $script:arguments.monorepoIdentityPath = Join-Path $TestDrive 'plan-identity.json'
        { & $script:driver @script:arguments } | Should -Throw '*requires a normal repository sync apply*'
        Test-Path -LiteralPath $script:arguments.monorepoIdentityPath | Should -BeFalse
    }

    It 'derives publishing-only behavior from matching monorepo metadata' {
        $script:arguments.terraformMonorepoModule = @($script:terraformMetadataModule)
        $script:arguments.planOnly = $true

        $null = & $script:driver @script:arguments

        Should -Invoke Invoke-AvmPreCommitForRepository -Exactly 0
        Should -Invoke Invoke-AvmPolicySyncForRepository -Exactly 1 -ParameterFilter {
            $migration.RepositoryId -eq 1234
        }
        $script:fixture.Events | Should -Not -Contain 'files'
        $script:fixture.Events | Should -Contain 'policy'
    }

    It 'preserves unmanaged freeze rulesets during a verified publishing-only apply' {
        $script:arguments.terraformMonorepoModule = @($script:terraformMetadataModule)
        $script:arguments.planOnly = $false

        $null = & $script:driver @script:arguments
        Should -Invoke Invoke-TerraformInit -Exactly 1
        Should -Invoke Invoke-TerraformPlanAndApply -Exactly 1
        Should -Invoke Invoke-AvmPreCommitForRepository -Exactly 0
        Should -Invoke Remove-UnmanagedRulesets -Exactly 0
    }

    It 'writes a terminal skipped candidate manifest for a nonlegacy plan' {
        $script:arguments.terraformMonorepoModule = @($script:terraformMetadataModule)
        $script:arguments.planOnly = $true
        $script:arguments.candidateOutputDirectory = Join-Path $script:terraformRoot 'candidate'

        $null = & $script:driver @script:arguments
        $candidate = Read-RepositorySyncCandidate `
            -Directory $script:arguments.candidateOutputDirectory `
            -Repository 'Azure/terraform-azurerm-avm-ptn-example-repo'

        $candidate.phase | Should -Be 'skipped'
        $candidate.hasChanges | Should -BeFalse
    }

    It 'runs only policy sync in publishing-only mode' {
        $script:arguments.terraformMonorepoModule = @($script:terraformMetadataModule)
        $script:arguments.planOnly = $true

        $null = & $script:driver @script:arguments

        Should -Invoke Invoke-AvmPreCommitForRepository -Exactly 0
        Should -Invoke Invoke-AvmPolicySyncForRepository -Exactly 1 -ParameterFilter {
            $orgAndRepoName -ceq 'Azure/terraform-azurerm-avm-ptn-example-repo' -and
            $defaultBranch -ceq 'main' -and $migration.Mode -ceq 'publishing-only'
        }
        $variables = Get-Content -Raw -LiteralPath (
            Join-Path $script:terraformRoot 'terraform.tfvars.json'
        ) | ConvertFrom-Json -AsHashtable
        $variables.github_monorepo_repository_id | Should -BeExactly '1480483029'
        $variables.github_monorepo_environment_names |
            Should -Be @('tf-avm-ptn-example-repo')
        $script:fixture.Events[-1] | Should -Be 'policy'
    }

    It 'refuses publishing-only policy sync without a verified target tree' {
        $script:arguments.terraformMonorepoModule = @($script:terraformMetadataModule)
        $fixture = $script:fixture
        Mock Get-RepositoryDefaultBranchTree ({
            $fixture.Events.Add('tree')
            @{ Success = $false; DefaultBranch = 'main'; Blobs = @{} }
        }.GetNewClosure())

        { & $script:driver @script:arguments } |
            Should -Throw '*requires a verified target tree*'
        Should -Invoke Invoke-AvmPolicySyncForRepository -Exactly 0
    }

    It 'fails closed when migrated metadata is absent' {
        $script:arguments.terraformMonorepoModule = @()
        Mock Get-RepositoryTerraformMonorepoMigrationState { $true }

        { & $script:driver @script:arguments } |
            Should -Throw '*marked as migrated*'
    }

    It 'preserves the complete tagged input for Terraform filtering in plan-only <PlanOnly>' -ForEach @(
        @{ PlanOnly = $true }
        @{ PlanOnly = $false }
    ) {
        $script:arguments.planOnly = $PlanOnly
        $script:arguments.bamiSettings.TEST_BAMI_SUBSCRIPTION_IDS[0].tag = 'Azure Local'
        $script:arguments.bamiSettings.TEST_BAMI_SUBSCRIPTION_IDS[1].tag = 'General'
        $null = & $script:driver @script:arguments
        $variables = Get-Content -Raw -LiteralPath (Join-Path $script:terraformRoot 'terraform.tfvars.json') |
            ConvertFrom-Json -AsHashtable
        $pool = $variables.bami_test_settings.test_subscription_ids
        $pool | Should -HaveCount 28
        $pool.id | Should -Be $script:arguments.bamiSettings.TEST_BAMI_SUBSCRIPTION_IDS.id
        $pool[0].tag | Should -BeExactly 'Azure Local'
        $pool[1].tag | Should -BeExactly 'General'
        $pool[2].Contains('tag') | Should -BeFalse
        $expected = $PlanOnly
        Should -Invoke Invoke-TerraformPlanAndApply -Exactly 1 -ParameterFilter { $planOnly -eq $expected }
    }

    It 'rejects a fully reserved pool before external work or local writes in <Mode>' -ForEach @(
        @{ Mode = 'plan'; Options = @{ planOnly = $true } }
        @{ Mode = 'apply'; Options = @{ planOnly = $false } }
        @{ Mode = 'preview'; Options = @{ WhatIf = $true } }
    ) {
        foreach ($entry in $script:arguments.bamiSettings.TEST_BAMI_SUBSCRIPTION_IDS) { $entry.tag = 'Azure Local' }
        { & $script:driver @script:arguments @Options } | Should -Throw '*at least one General*'
        $script:fixture.Events | Should -HaveCount 0
        Test-Path -LiteralPath (Join-Path $script:terraformRoot 'terraform.tfvars.json') | Should -BeFalse
        Should -Invoke Clear-TerraformWorkspace -Exactly 0
        Should -Invoke Invoke-TerraformPlanAndApply -Exactly 0
    }

    It 'rejects an explicitly malformed tag before external work' {
        $script:arguments.bamiSettings.TEST_BAMI_SUBSCRIPTION_IDS[0].tag = $null
        { & $script:driver @script:arguments } | Should -Throw '*subscription tag must be*'
        $script:fixture.Events | Should -HaveCount 0
        Test-Path -LiteralPath (Join-Path $script:terraformRoot 'terraform.tfvars.json') | Should -BeFalse
    }

    It 'previews without calls or writes with candidate export <Export> and Actions context <InActions>' -ForEach @(
        @{ Export = $false; InActions = $true }
        @{ Export = $true; InActions = $true }
        @{ Export = $false; InActions = $false }
        @{ Export = $true; InActions = $false }
    ) {
        if (-not $InActions) {
            foreach ($name in @('GITHUB_ACTIONS', 'GITHUB_REPOSITORY', 'GITHUB_REPOSITORY_ID', 'GITHUB_REF', 'GITHUB_EVENT_NAME')) {
                [Environment]::SetEnvironmentVariable($name, [NullString]::Value, 'Process')
            }
        }
        $candidateDirectory = Join-Path $script:terraformRoot 'candidate'
        if ($Export) { $script:arguments.candidateOutputDirectory = $candidateDirectory }
        $result = & $script:driver @script:arguments -WhatIf
        $result.Status | Should -Be 'Preview'
        $script:fixture.Events | Should -HaveCount 0
        Should -Invoke Set-RepositoryForkApprovalPolicy -Exactly 0
        Test-Path -LiteralPath (Join-Path $script:terraformRoot 'terraform.tfvars.json') | Should -BeFalse
        Test-Path -LiteralPath $candidateDirectory | Should -BeFalse
    }

    It 'still rejects actual execution outside Actions with plan-only <PlanOnly>' -ForEach @(
        @{ PlanOnly = $false }
        @{ PlanOnly = $true }
    ) {
        [Environment]::SetEnvironmentVariable('GITHUB_ACTIONS', [NullString]::Value, 'Process')
        $script:arguments.planOnly = $PlanOnly
        { & $script:driver @script:arguments } | Should -Throw '*GitHub Actions*'
        $script:fixture.Events | Should -HaveCount 0
    }

    It 'rejects incomplete backend settings before any work: <Missing>' -ForEach @(
        @{ Missing = 'stateTenantId' }
        @{ Missing = 'stateSubscriptionId' }
        @{ Missing = 'stateClientId' }
        @{ Missing = 'stateStorageAccountName' }
        @{ Missing = 'stateContainerName' }
    ) {
        $script:arguments.Remove($Missing)
        { & $script:driver @script:arguments } | Should -Throw '*all five*'
        $script:fixture.Events | Should -HaveCount 0
    }

    It 'rejects each missing producer field before external work: <Missing>' -ForEach @(
        @{ Missing = 'TEST_BAMI_TENANT_ID' }
        @{ Missing = 'TEST_BAMI_CONTROLLER_CLIENT_ID' }
        @{ Missing = 'TEST_BAMI_ADMIN_SUBSCRIPTION_ID' }
        @{ Missing = 'TEST_BAMI_SUBSCRIPTION_IDS' }
        @{ Missing = 'TEST_BAMI_MANAGEMENT_GROUP_ID' }
        @{ Missing = 'TEST_BAMI_IDENTITY_RESOURCE_GROUP_NAME' }
        @{ Missing = 'TEST_BAMI_BICEP_CLIENT_ID' }
        @{ Missing = 'TEST_BAMI_PERSISTENT_SUBSCRIPTION_ID' }
    ) {
        $script:arguments.bamiSettings.Remove($Missing)
        { & $script:driver @script:arguments } | Should -Throw '*BAMI*'
        $script:fixture.Events | Should -HaveCount 0
    }

    It 'rejects untrusted Actions scope: <Repository> <Ref> <Event> <PlanOnly>' -ForEach @(
        @{ Repository = 'fork/azure-verified-modules-tools'; Ref = 'refs/heads/main'; Event = 'schedule'; PlanOnly = $false }
        @{ Repository = 'fork/azure-verified-modules-tools'; Ref = 'refs/heads/feature'; Event = 'workflow_dispatch'; PlanOnly = $true }
        @{ Repository = 'Azure/azure-verified-modules-tools'; Ref = 'refs/heads/feature'; Event = 'workflow_dispatch'; PlanOnly = $false }
        @{ Repository = 'Azure/azure-verified-modules-tools'; Ref = 'refs/heads/feature'; Event = 'schedule'; PlanOnly = $true }
        @{ Repository = 'Azure/azure-verified-modules-tools'; Ref = 'refs/heads/feature'; Event = 'repository_dispatch'; PlanOnly = $true }
        @{ Repository = 'Azure/azure-verified-modules-tools'; Ref = 'refs/heads/feature'; Event = 'pull_request'; PlanOnly = $true }
        @{ Repository = 'Azure/azure-verified-modules-tools'; Ref = 'refs/pull/1/merge'; Event = 'workflow_dispatch'; PlanOnly = $true }
        @{ Repository = 'Azure/azure-verified-modules-tools'; Ref = 'refs/tags/v1.0.0'; Event = 'workflow_dispatch'; PlanOnly = $true }
        @{ Repository = 'Azure/azure-verified-modules-tools'; Ref = ''; Event = 'workflow_dispatch'; PlanOnly = $true }
        @{ Repository = ''; Ref = 'refs/heads/main'; Event = 'schedule'; PlanOnly = $false }
    ) {
        $env:GITHUB_REPOSITORY = $Repository
        $env:GITHUB_REF = $Ref
        $env:GITHUB_EVENT_NAME = $Event
        $script:arguments.planOnly = $PlanOnly
        { & $script:driver @script:arguments } | Should -Throw '*trusted*main*'
        $script:fixture.Events | Should -HaveCount 0
    }

    It 'rejects a manual branch preview outside GitHub Actions' {
        $env:GITHUB_ACTIONS = 'false'
        $env:GITHUB_REF = 'refs/heads/feature'
        $env:GITHUB_EVENT_NAME = 'workflow_dispatch'
        $script:arguments.planOnly = $true
        { & $script:driver @script:arguments } | Should -Throw '*trusted*main*'
        $script:fixture.Events | Should -HaveCount 0
    }

    It 'exports the verified identity with plan-only <PlanOnly> from <Ref>' -ForEach @(
        @{ PlanOnly = $true; Ref = 'refs/heads/main'; Command = 'show' }
        @{ PlanOnly = $true; Ref = 'refs/heads/feature'; Command = 'show' }
        @{ PlanOnly = $false; Ref = 'refs/heads/main'; Command = 'output' }
    ) {
        $env:GITHUB_REF = $Ref
        $env:GITHUB_EVENT_NAME = 'workflow_dispatch'
        $script:arguments.planOnly = $PlanOnly
        $script:arguments.candidateOutputDirectory = Join-Path $script:terraformRoot 'candidate'
        $script:fixture.CandidateHasChanges = $true

        $null = & $script:driver @script:arguments

        $settings = Read-RepositorySyncTestSettings -Directory $script:arguments.candidateOutputDirectory
        $settings.clientId | Should -Be '10000000-0000-4000-8000-000000000006'
        $settings.tenantId | Should -Be $script:arguments.bamiSettings.TEST_BAMI_TENANT_ID
        $settings.subscriptions | Should -HaveCount 28
        $settings.Keys | Sort-Object | Should -Be @('clientId', 'subscriptions', 'tenantId')
        $expectedPlanOnly = $PlanOnly
        Should -Invoke Invoke-TerraformPlanAndApply -Exactly 1 -ParameterFilter { $planOnly -eq $expectedPlanOnly }
        Should -Invoke Invoke-AvmPreCommitForRepository -Exactly 1 -ParameterFilter { $planOnly -eq $expectedPlanOnly }
        Should -Invoke Invoke-RepositorySyncTerraform -Exactly 1 -ParameterFilter {
            $Arguments[0] -ceq $Command -and $Json -and
            $Environment.ARM_CLIENT_ID -ceq '10000000-0000-4000-8000-000000000002'
        }
    }

    It 'leaves a manual branch candidate pending for <Case>' -ForEach @(
        @{ Case = 'new identity'; Plan = { New-AvmTestRepositorySyncPlan } }
        @{ Case = 'validation federation'; Plan = { New-AvmTestRepositorySyncPlan -KnownClient -ValidationPending } }
        @{ Case = 'Owner migration'; Plan = { New-AvmTestRepositorySyncPlan -KnownClient -OwnerMigration } }
        @{ Case = 'membership removal'; Plan = { New-AvmTestRepositorySyncPlan -KnownClient -LegacyMembershipMigration } }
    ) {
        $env:GITHUB_REF = 'refs/heads/feature'
        $env:GITHUB_EVENT_NAME = 'workflow_dispatch'
        $script:arguments.planOnly = $true
        $script:arguments.candidateOutputDirectory = Join-Path $script:terraformRoot 'candidate'
        $script:fixture.CandidatePlan = & $Plan

        $result = & $script:driver @script:arguments

        $result.Status | Should -Be 'PendingCandidateIdentity'
        $candidate = Read-RepositorySyncCandidate -Directory $script:arguments.candidateOutputDirectory `
            -Repository $script:arguments.repoUrl.Substring('https://github.com/'.Length)
        $candidate.phase | Should -Be 'skipped'
        $candidate.hasChanges | Should -BeFalse
        Should -Invoke Invoke-TerraformPlanAndApply -Exactly 1 -ParameterFilter { $planOnly }
        Should -Invoke Invoke-RepositorySyncTerraform -Exactly 0 -ParameterFilter { $Arguments[0] -in @('apply', 'output') }
        Should -Invoke Set-RepositoryForkApprovalPolicy -Exactly 0
        Should -Invoke Remove-LegacyBranchProtection -Exactly 0
        Should -Invoke Invoke-AvmPreCommitForRepository -Exactly 0
        Test-Path -LiteralPath (Join-Path $script:arguments.candidateOutputDirectory 'test-settings.json') | Should -BeFalse
    }

    It 'rejects unverified candidate outputs before authoring: <Case>' -ForEach @(
        @{ Case = 'missing identity'; Mutate = { param($o) $o.Remove('test_identity') }; Message = '*complete dedicated*' }
        @{ Case = 'missing settings'; Mutate = { param($o) $o.Remove('test_settings') }; Message = '*complete dedicated*' }
        @{ Case = 'wrong repository'; Mutate = { param($o) $o.test_identity.value.repository_id = '9876' }; Message = '*expected test identity*' }
        @{ Case = 'controller identity'; Mutate = { param($o) $o.test_identity.value.client_id = '10000000-0000-4000-8000-000000000002' }; Message = '*expected test identity*' }
        @{ Case = 'different exported client'; Mutate = { param($o) $o.test_settings.value.client_id = '10000000-0000-4000-8000-000000000099' }; Message = '*do not match*' }
        @{ Case = 'different subscriptions'; Mutate = { param($o) $o.test_settings.value.test_subscription_ids[0].id = '10000000-0000-4000-8000-000000000003' }; Message = '*do not match*' }
    ) {
        $script:arguments.planOnly = $true
        $script:arguments.candidateOutputDirectory = Join-Path $script:terraformRoot 'candidate'
        & $Mutate $script:fixture.CandidatePlan.planned_values.outputs
        { & $script:driver @script:arguments } | Should -Throw $Message
        Should -Invoke Set-RepositoryForkApprovalPolicy -Exactly 0
        Should -Invoke Remove-LegacyBranchProtection -Exactly 0
        Should -Invoke Invoke-AvmPreCommitForRepository -Exactly 0
        Test-Path -LiteralPath (Join-Path $script:arguments.candidateOutputDirectory 'test-settings.json') | Should -BeFalse
    }

    It 'rejects a tools ID not verified by GitHub' {
        $script:fixture.Tools.id = 1234
        { & $script:driver @script:arguments } | Should -Throw '*GitHub did not confirm*'
        Should -Invoke Clear-TerraformWorkspace -Exactly 0
    }

    It 'rejects a different target repository or owner: <Case>' -ForEach @(
        @{ Case = 'fork'; Change = { param($r) $r.fork = $true } }
        @{ Case = 'owner'; Change = { param($r) $r.owner.id = 1 } }
        @{ Case = 'name'; Change = { param($r) $r.full_name = 'Azure/unexpected' } }
        @{ Case = 'id'; Change = { param($r) $r.id = 0 } }
    ) {
        & $Change $script:fixture.Repository
        { & $script:driver @script:arguments } | Should -Throw '*unexpected repository identity*'
        Should -Invoke Clear-TerraformWorkspace -Exactly 0
    }

    It 'rejects retired tenant execution without a cleanup or external call' {
        $script:config.repositoryGroups[0].testTenant = 'legacy'
        $script:config | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:configPath
        { & $script:driver @script:arguments } | Should -Throw '*legacy test tenant is retired*'
        $script:fixture.Events | Should -HaveCount 0
    }

    It 'keeps repository creation independent of BAMI and the shared backend' {
        $script:arguments.repositoryCreationModeEnabled = $true
        $script:arguments.bamiSettings = @{}
        foreach ($name in @($script:arguments.Keys | Where-Object { $_ -like 'state*' })) {
            $script:arguments.Remove($name)
        }
        $null = & $script:driver @script:arguments
        $script:fixture.Events | Should -Be @('teams', 'cleanup', 'init', 'terraform')
        Should -Invoke Invoke-TerraformInit -Exactly 1 -ParameterFilter { $repositoryCreationModeEnabled }
        Should -Invoke Invoke-TerraformPlanAndApply -Exactly 1 -ParameterFilter {
            -not $stateTenantId -and -not $stateClientId -and -not $stateSubscriptionId -and
            -not $stateStorageAccountName -and -not $stateContainerName
        }
        Should -Invoke Set-RepositoryForkApprovalPolicy -Exactly 0
        Should -Invoke Invoke-AvmPreCommitForRepository -Exactly 0
    }

    It 'accumulates and deduplicates additional Entra names before the one root' {
        $script:config.repositoryGroups += @{
            name = 'analytics'; order = 10; repositories = @('avm-ptn-example-repo')
            entraGroups = @('avm-test-management-group-owners', 'avm-test-entra-fabric-admins')
        }
        $script:config | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:configPath
        $null = & $script:driver @script:arguments
        Should -Invoke Invoke-TerraformPlanAndApply -Exactly 1 -ParameterFilter {
            ($entraGroupNames -join ',') -ceq 'avm-test-entra-readers,avm-test-management-group-owners,avm-test-entra-fabric-admins'
        }
    }

    It 'does not mutate GitHub policies or files after rejected Terraform' {
        $script:fixture.FailAt = 'terraform'
        { & $script:driver @script:arguments } | Should -Throw '*verified Terraform operation failed*'
        Should -Invoke Set-RepositoryForkApprovalPolicy -Exactly 0
        Should -Invoke Remove-LegacyBranchProtection -Exactly 0
        Should -Invoke Remove-DirectCollaborators -Exactly 0
        Should -Invoke Invoke-AvmPreCommitForRepository -Exactly 0
    }

    It 'stops policy cleanup and file publication after failed fork approval reconciliation' {
        $script:fixture.FailAt = 'fork-approval'
        { & $script:driver @script:arguments } | Should -Throw '*fork workflow approval configuration failed*'
        Should -Invoke Set-RepositoryForkApprovalPolicy -Exactly 1
        Should -Invoke Remove-LegacyBranchProtection -Exactly 0
        Should -Invoke Remove-DirectCollaborators -Exactly 0
        Should -Invoke Invoke-AvmPreCommitForRepository -Exactly 0
    }

    It 'surfaces file failure without retrying Terraform or claiming rollback' {
        $script:fixture.FailAt = 'files'
        { & $script:driver @script:arguments } | Should -Throw '*authoring pre-commit failed*'
        Should -Invoke Invoke-TerraformPlanAndApply -Exactly 1
        $script:fixture.Events[-1] | Should -Be 'files'
    }

    It 'does not accept retired metadata or activation options: <Option>' -ForEach @(
        @{ Option = 'metadataBackfill' }
        @{ Option = 'metadataUpdateSource' }
        @{ Option = 'bamiTestTenantSyncEnabled' }
        @{ Option = 'stateLayout' }
    ) {
        $removedOption = @{ $Option = $true }
        { & $script:driver @script:arguments @removedOption } | Should -Throw "*$Option*"
        $script:fixture.Events | Should -HaveCount 0
    }
}
