BeforeAll {
    $script:repoRoot = (Resolve-Path (
        Join-Path $PSScriptRoot '..' '..' '..' '..'
    )).Path
    . (Join-Path $script:repoRoot (
            'repository-management/repository-sync/scripts/lib/RetryHelpers.ps1'
        ))
    . (Join-Path $script:repoRoot (
            'repository-management/repository-sync/scripts/lib/TerraformOperations.ps1'
        ))
        . (Join-Path $script:repoRoot 'repository-management/repository-sync/scripts/lib/TestTenant.ps1')
}

Describe 'Invoke-TerraformInit' {
    BeforeEach {
        $script:initRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:initRoot
        Mock Invoke-RepositorySyncTerraform {}
    }

    It 'uses upgrade for the local backend' {
        $null = Invoke-TerraformInit `
            -terraformModulePath $script:initRoot `
            -repositoryCreationModeEnabled $true `
            -repoId 'example' `
            -orgAndRepoName 'Azure/example' `
            -issueLog @()

        Should -Invoke Invoke-RepositorySyncTerraform -Exactly 1 -ParameterFilter {
            $Arguments -join ' ' -eq 'init -upgrade -input=false -no-color'
        }
    }

    It 'uses upgrade before remote backend configuration arguments' {
        $null = Invoke-TerraformInit `
            -terraformModulePath $script:initRoot `
            -repositoryCreationModeEnabled $false `
            -repoId 'example' `
            -orgAndRepoName 'Azure/example' `
            -stateStorageAccountName 'storage' `
            -stateContainerName 'state' `
            -stateTenantId '44444444-4444-4444-8444-444444444444' `
            -stateSubscriptionId '55555555-5555-4555-8555-555555555555' `
            -stateClientId '66666666-6666-4666-8666-666666666666' `
            -issueLog @()

        Should -Invoke Invoke-RepositorySyncTerraform -Exactly 1 -ParameterFilter {
            $Arguments[0] -eq 'init' -and $Arguments[1] -eq '-upgrade' -and
            $Arguments -contains '-reconfigure' -and $Arguments -contains '-backend-config=key=example.tfstate'
        }
    }

    It 'rejects missing remote identity instead of using provider discovery' {
        {
            Invoke-TerraformInit -terraformModulePath $script:initRoot `
                -repoId 'example' -stateStorageAccountName 'storage' -stateContainerName 'tfstate' -issueLog @()
        } | Should -Throw '*all five*'
        Should -Invoke Invoke-RepositorySyncTerraform -Exactly 0
    }

    It 'pins only nonsecret backend metadata without changing provider environment' {
        $previous = @{}
        foreach ($name in 'ARM_CLIENT_ID', 'ARM_TENANT_ID', 'ARM_SUBSCRIPTION_ID') {
            $previous[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        $env:ARM_CLIENT_ID = '11111111-1111-4111-8111-111111111111'
        $env:ARM_TENANT_ID = '22222222-2222-4222-8222-222222222222'
        $env:ARM_SUBSCRIPTION_ID = '33333333-3333-4333-8333-333333333333'
        try {
            $null = Invoke-TerraformInit -terraformModulePath $script:initRoot `
                -repoId 'example' -stateStorageAccountName 'storage' -stateContainerName 'tfstate' `
                -stateTenantId '44444444-4444-4444-8444-444444444444' `
                -stateSubscriptionId '55555555-5555-4555-8555-555555555555' `
                -stateClientId '66666666-6666-4666-8666-666666666666' -issueLog @()

            Should -Invoke Invoke-RepositorySyncTerraform -Exactly 1 -ParameterFilter {
                $argsList = $Arguments
                $argsList -contains '-backend-config=tenant_id=44444444-4444-4444-8444-444444444444' -and
                $argsList -contains '-backend-config=subscription_id=55555555-5555-4555-8555-555555555555' -and
                $argsList -contains '-backend-config=client_id=66666666-6666-4666-8666-666666666666' -and
                $argsList -contains '-backend-config=use_azuread_auth=true' -and
                $argsList -contains '-backend-config=use_oidc=true' -and
                $argsList -contains '-backend-config=use_cli=false' -and
                $argsList -contains '-backend-config=use_msi=false' -and
                $argsList -contains '-backend-config=lookup_blob_endpoint=false' -and
                $argsList -contains '-backend-config=key=example.tfstate' -and
                ($argsList -join ' ') -notmatch 'resource_group_name|oidc_token|secret|access_key|sas_token|environment_variable_suffix'
            }
            $env:ARM_CLIENT_ID | Should -Be '11111111-1111-4111-8111-111111111111'
            $env:ARM_TENANT_ID | Should -Be '22222222-2222-4222-8222-222222222222'
            $env:ARM_SUBSCRIPTION_ID | Should -Be '33333333-3333-4333-8333-333333333333'
        }
        finally {
            foreach ($name in $previous.Keys) {
                if ($null -eq $previous[$name]) {
                    Remove-Item -LiteralPath "Env:$name"
                }
                else {
                    Set-Item -LiteralPath "Env:$name" -Value $previous[$name]
                }
            }
        }

    }

    It 'rejects partial backend configuration before Terraform runs' {
        {
            Invoke-TerraformInit -terraformModulePath $script:initRoot `
                -stateTenantId '44444444-4444-4444-8444-444444444444' -issueLog @()
        } | Should -Throw '*all five*'
        Should -Invoke Invoke-RepositorySyncTerraform -Exactly 0
    }
}

Describe 'Invoke-RepositorySyncBamiStateRotation' {
    BeforeAll {
        function New-RotationState {
            param(
                [string] $TenantId,
                [string] $SubscriptionId,
                [string[]] $Addresses
            )

            @{
                values = @{
                    root_module = @{
                        child_modules = @($Addresses | ForEach-Object {
                            $address = $_
                            @{
                                address = $address
                                resources = @(@{
                                    address = "$address.azapi_resource.identity[0]"
                                    mode = 'managed'
                                    type = 'azapi_resource'
                                    values = @{
                                        parent_id = "/subscriptions/$SubscriptionId/resourceGroups/rg-avm-test"
                                        output = @{ properties = @{ tenantId = $TenantId } }
                                    }
                                })
                            }
                        })
                    }
                }
            }
        }
    }

    BeforeEach {
        $script:rotationRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:rotationRoot
        $script:settings = @{
            TEST_BAMI_TENANT_ID = '10000000-0000-4000-8000-000000000001'
            TEST_BAMI_ADMIN_SUBSCRIPTION_ID = '10000000-0000-4000-8000-000000000003'
        }
        $script:backend = [pscustomobject]@{
            StorageAccountName = 'tmestorage'
            ContainerName = 'tfstate'
            SubscriptionId = '20000000-0000-4000-8000-000000000002'
        }
        $script:commands = [System.Collections.Generic.List[object]]::new()
        $script:uploaded = $null
        $script:rawState = ConvertTo-Json -Compress -InputObject @{
            version = 4
            terraform_version = '1.13.0'
            serial = 12
            lineage = 'lineage'
            outputs = @{}
            resources = @()
        }
    }

    It 'backs up and forgets the previous-tenant <Kind> state without plan or destroy' -ForEach @(
        @{ Kind = 'Repository'; Addresses = @('module.bami[0]') }
        @{ Kind = 'Bicep'; Addresses = @('module.bicep["avm/res/fabric/capacity"]', 'module.bicep["avm/res/storage/storage-account"]') }
    ) {
        $state = New-RotationState `
            -TenantId '30000000-0000-4000-8000-000000000001' `
            -SubscriptionId '30000000-0000-4000-8000-000000000002' `
            -Addresses $Addresses
        Mock Invoke-RepositorySyncTerraform {
            param($Arguments, $Capture, $Json)
            $script:commands.Add(@{ Arguments = @($Arguments); Capture = [bool]$Capture; Json = [bool]$Json })
            if (($Arguments -join ' ') -ceq 'show -json') { return $state }
            if (($Arguments -join ' ') -ceq 'state pull') { return $script:rawState }
            if ($Arguments[0] -ceq 'state' -and $Arguments[1] -ceq 'rm') { return }
            throw "Unexpected Terraform arguments: $($Arguments -join ' ')"
        }
        Mock Invoke-RepositorySyncProcess {
            param($Command, $Arguments)
            $Command | Should -BeExactly 'az'
            $fileIndex = [array]::IndexOf($Arguments, '--file') + 1
            $nameIndex = [array]::IndexOf($Arguments, '--name') + 1
            $script:uploaded = [pscustomobject]@{
                Name = $Arguments[$nameIndex]
                Content = [IO.File]::ReadAllText($Arguments[$fileIndex])
            }
            [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }

        $result = Invoke-RepositorySyncBamiStateRotation `
            -Root $script:rotationRoot -Settings $script:settings -Backend $script:backend `
            -BlobName 'example.tfstate' -Kind $Kind -Environment @{}

        $result | Should -BeTrue
        $script:uploaded.Name |
            Should -Match '^example\.tfstate\.bami-rotation-\d{8}T\d{13}Z$'
        $script:uploaded.Content | Should -BeExactly $script:rawState
        @($script:commands | ForEach-Object { $_.Arguments -join ' ' } |
            Where-Object { $_ -match '^(show -json|state pull|state rm )' }) |
            Should -Be (@('show -json', 'state pull') + @($Addresses | ForEach-Object { "state rm $_" }))
        @($script:commands | ForEach-Object { $_.Arguments[0] }) |
            Should -Not -Contain 'plan'
        @($script:commands | ForEach-Object { $_.Arguments[0] }) |
            Should -Not -Contain 'apply'
        @($script:commands | ForEach-Object { $_.Arguments -join ' ' }) |
            Should -Not -Match 'refresh|destroy'
        @(Get-ChildItem -LiteralPath $script:rotationRoot -File -Filter '.bami-state-*') |
            Should -HaveCount 0
        Should -Invoke Invoke-RepositorySyncProcess -Exactly 1
    }

    It 'does nothing when the <Kind> state already matches the configured tenant' -ForEach @(
        @{ Kind = 'Repository'; Addresses = @('module.bami[0]') }
        @{ Kind = 'Bicep'; Addresses = @('module.bicep["avm/res/storage/storage-account"]') }
    ) {
        $state = New-RotationState `
            -TenantId $script:settings.TEST_BAMI_TENANT_ID `
            -SubscriptionId $script:settings.TEST_BAMI_ADMIN_SUBSCRIPTION_ID `
            -Addresses $Addresses
        Mock Invoke-RepositorySyncTerraform {
            param($Arguments)
            $script:commands.Add(@{ Arguments = @($Arguments) })
            ($Arguments -join ' ') | Should -BeExactly 'show -json'
            return $state
        }
        Mock Invoke-RepositorySyncProcess { throw 'Matching state must not upload a backup.' }

        $result = Invoke-RepositorySyncBamiStateRotation `
            -Root $script:rotationRoot -Settings $script:settings -Backend $script:backend `
            -BlobName 'example.tfstate' -Kind $Kind -Environment @{}

        $result | Should -BeFalse
        $script:commands | Should -HaveCount 1
        Should -Invoke Invoke-RepositorySyncProcess -Exactly 0
    }

    It 'refuses example cutover rotation before backing up or forgetting state' {
        $state = New-RotationState -TenantId '20000000-0000-4000-8000-000000000001' `
            -SubscriptionId $script:settings.TEST_BAMI_ADMIN_SUBSCRIPTION_ID -Addresses @('module.bami[0]')
        Mock Invoke-RepositorySyncTerraform { $state }
        Mock Save-RepositorySyncTerraformStateBackup { throw 'Unexpected state backup.' }

        {
            Invoke-RepositorySyncBamiStateRotation -Root $script:rotationRoot -Settings $script:settings `
                -Backend $script:backend -BlobName 'example.tfstate' -Kind Repository -Environment @{} -RefuseRotation
        } | Should -Throw '*cannot rotate BAMI state*'
        Should -Invoke Invoke-RepositorySyncTerraform -Exactly 1
        Should -Invoke Save-RepositorySyncTerraformStateBackup -Exactly 0
    }
}

Describe 'Example cutover saved plan' {
    BeforeEach {
        $script:imports = @{}
        $script:plan = @{
            resource_changes = @(
                foreach ($key in 'monorepo-tf-avm-ptn-example-repo', 'monorepo-e2e-tf-avm-ptn-example-repo') {
                    $id = "/subscriptions/fake/resourceGroups/rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/uami/federatedIdentityCredentials/$key"
                    $script:imports[$key] = "$id`?api-version=2025-01-31-preview"
                    @{
                        address = "module.bami[0].azapi_resource.federated_credentials[`"$key`"]"
                        mode = 'managed'
                        change = @{ actions = @('no-op'); importing = @{ id = $script:imports[$key] }; after = @{ id = $id } }
                    }
                }
            )
        }
        $script:parameters = @{
            terraformModulePath = $TestDrive
            orgAndRepoName = 'Azure/terraform-azurerm-avm-ptn-example-repo'
            repoId = 'avm-ptn-example-repo'
            stateStorageAccountName = 'example'
            bamiSettings = @{}
            jobWorkflowPath = 'test'
            exampleCutoverFederationImports = $script:imports
            exampleCutoverRevisions = @(('a' * 40), ('b' * 40))
        }
        Mock Invoke-RepositorySyncBamiStateRotation {}
        Mock Assert-AvmRepositorySyncPlan {}
        Mock Invoke-RepositorySyncTerraform {
            if ($Arguments[0] -ceq 'show') { return $script:plan }
        }
    }

    It 'applies only the saved plan matching the approved preview' {
        $log = Invoke-TerraformPlanAndApply @script:parameters -PlanOnly $true 6>&1
        $fingerprint = $log | Where-Object { $_ -is [System.Management.Automation.InformationRecord] -and $_.MessageData -like '*fingerprint:*' }
        $hash = ([string]$fingerprint.MessageData).Split(' ')[-1]
        $hash | Should -Match '^[0-9a-f]{64}$'
        $null = Invoke-TerraformPlanAndApply @script:parameters -exampleCutoverApprovedHash $hash
        Should -Invoke Invoke-RepositorySyncTerraform -Exactly 1 -ParameterFilter {
            $Arguments[0] -ceq 'apply' -and $Arguments[-1] -ceq (Join-Path $TestDrive 'avm-ptn-example-repo.tfplan')
        }
    }

    It 'blocks writes for <Scenario>' -ForEach @(
        @{ Scenario = 'unapproved preview'; Reason = '*does not match the approved preview*' }
        @{ Scenario = 'wrong import'; Reason = '*unchanged expected FIC*' }
        @{ Scenario = 'FIC replacement'; Reason = '*unchanged expected FIC*' }
        @{ Scenario = 'missing import'; Reason = '*requires two no-op imports*' }
        @{ Scenario = 'extra import'; Reason = '*unexpected import*' }
    ) {
        $change = $script:plan.resource_changes[0].change
        switch ($Scenario) {
            'wrong import' { $change.importing.id += '-wrong' }
            'FIC replacement' { $change.actions = @('delete', 'create') }
            'missing import' {
                $change.Remove('importing')
                $change.before = $change.after
            }
            'extra import' {
                $script:plan.resource_changes += @{
                    address = 'module.bami[0].azapi_resource.federated_credentials["old"]'
                    mode = 'managed'
                    change = @{ actions = @('no-op'); importing = @{ id = '/wrong' } }
                }
            }
        }
        { Invoke-TerraformPlanAndApply @script:parameters -exampleCutoverApprovedHash ('0' * 64) } | Should -Throw $Reason
        Should -Invoke Invoke-RepositorySyncTerraform -Exactly 0 -ParameterFilter { $Arguments[0] -ceq 'apply' }
    }

    It 'verifies already-adopted bindings without applying' {
        foreach ($resource in $script:plan.resource_changes) {
            $resource.change.Remove('importing')
            $resource.change.before = $resource.change.after
        }
        { Invoke-TerraformPlanAndApply @script:parameters -PlanOnly $true } | Should -Not -Throw
        Should -Invoke Invoke-RepositorySyncTerraform -Exactly 0 -ParameterFilter { $Arguments[0] -ceq 'apply' }
    }
}

Describe 'State identity wiring' {
    It 'starts ordinary previews and applies directly after matrix generation' {
        $workflow = Get-Content -LiteralPath (Join-Path $script:repoRoot (
            '.github/workflows/repository-management-sync.yml'
        )) -Raw
        $jobs = [regex]::Match($workflow, '(?ms)^jobs:\r?\n(?<jobs>.*)$')
        $jobs.Success | Should -BeTrue
        @([regex]::Matches($jobs.Groups['jobs'].Value, '(?m)^  ([a-z][a-z0-9-]+):\r?$') |
            ForEach-Object { $_.Groups[1].Value }) | Should -Be @('generate-matrix', 'sync-repository')
        $worker = [regex]::Match($jobs.Value, '(?ms)^  sync-repository:\r?\n(?<header>.*?)^    steps:')
        $worker.Success | Should -BeTrue
        $dependencies = [regex]::Matches($worker.Groups['header'].Value, '(?m)^    needs: (.+)\r?$')
        $dependencies | Should -HaveCount 1
        $dependencies[0].Groups[1].Value.Trim() | Should -BeExactly 'generate-matrix'
        $worker.Groups['header'].Value | Should -Match "(?m)^    if: needs.generate-matrix.result == 'success'"
        $workflow | Should -Not -Match '(?m)^    uses:'
        $worker.Groups['header'].Value | Should -Match 'include: \$\{\{ fromJson\(needs\.generate-matrix\.outputs\.matrix\) \}\}'
        $workflow | Should -Not -Match '(?m)^concurrency:'
        $dispatch = [regex]::Match($workflow, '(?ms)^  workflow_dispatch:\r?\n.*?(?=^  \S|\z)')
        $dispatch.Success | Should -BeTrue
        $planOnly = [regex]::Match($dispatch.Value, '(?ms)^      plan_only:\r?\n.*?(?=^      \S|\z)')
        $planOnly.Success | Should -BeTrue
        $planOnly.Value | Should -Match '(?m)^        default: true\r?$'
        $planOnly.Value | Should -Match '(?m)^        type: boolean\r?$'
        @([regex]::Matches($dispatch.Value, '(?m)^      ([a-z][a-z0-9_]+):\r?$') |
            ForEach-Object { $_.Groups[1].Value }) | Should -Be @(
            'repositories', 'plan_only', 'allow_example_repository_branch_apply', 'use_workflow_authoring_source', 'force_file_update',
            'sync_project_items', 'include_closed_project_items', 'example_cutover_plan_sha256', 'project_lookback_days'
        )
        $branchApply = [regex]::Match($dispatch.Value, '(?ms)^      allow_example_repository_branch_apply:\r?\n.*?(?=^      \S|\z)')
        $branchApply.Success | Should -BeTrue
        $branchApply.Value | Should -Match '(?m)^        default: false\r?$'
        $branchApply.Value | Should -Match '(?m)^        type: boolean\r?$'
        $workflow | Should -Match 'Authorize example repository branch apply'
        $workflow | Should -Match '\$env:SYNC_REQUESTED_REPOSITORIES -cne ''avm-ptn-example-repo'''
        foreach ($flag in 'allow_example_repository_branch_apply', 'use_workflow_authoring_source',
                'force_file_update', 'sync_project_items', 'include_closed_project_items') {
            $workflow | Should -Match "!inputs\.$flag"
        }
        $workflow | Should -Match 'inputs\.allow_example_repository_branch_apply \|\|'
        $workflow | Should -Match '-allowExampleRepositoryBranchApply \$allowExampleRepositoryBranchApply'
    }

    It 'plans, privately reads, and applies one guarded plan without legacy retries or state rewrites' {
        $path = Join-Path $script:repoRoot (
            'repository-management/repository-sync/scripts/lib/TerraformOperations.ps1'
        )
        $tokens = $null
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$parseErrors)
        $parseErrors | Should -BeNullOrEmpty
        $function = $ast.Find({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -eq 'Invoke-TerraformPlanAndApply'
        }, $true)
        $calls = @($function.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.CommandAst] -and
            $node.GetCommandName() -eq 'Invoke-RepositorySyncTerraform'
        }, $true))
        $calls.Count | Should -Be 3
        foreach ($call in $calls) {
            $call.Extent.Text | Should -Match '-Environment \$environment'
        }
        $function.Extent.Text | Should -Match 'Assert-AvmRepositorySyncPlan'
        $function.Extent.Text | Should -Not -Match 'Invoke-TerraformWithRetry|force-unlock|state (rm|mv|push)|Start-Process'
        $rotationIndex = $function.Extent.Text.IndexOf('Invoke-RepositorySyncBamiStateRotation')
        $rotationIndex | Should -BeGreaterThan 0
        $rotationIndex | Should -BeLessThan $function.Extent.Text.IndexOf("Invoke-RepositorySyncTerraform -Root")
    }

    It 'requires complete state configuration before any repository mutations' {
        $source = Get-Content -LiteralPath (Join-Path $script:repoRoot (
            'repository-management/repository-sync/scripts/Invoke-RepositorySync.ps1'
        )) -Raw
        $validationIndex = $source.IndexOf('Resolve-RepositorySyncStateConfiguration')
        $validationIndex | Should -BeGreaterThan 0
        $validationIndex | Should -BeLessThan $source.IndexOf('Clear-TerraformWorkspace')
        $validationIndex |
            Should -BeLessThan $source.IndexOf('Remove-LegacyBranchProtection')
        $source | Should -Match '(?s)Invoke-TerraformInit\s+`.*?-stateTenantId \$stateTenantId'
        $source | Should -Match '(?s)Invoke-TerraformInit\s+`.*?-stateClientId \$stateClientId'
        $source.IndexOf('Invoke-TerraformPlanAndApply') | Should -BeLessThan $source.IndexOf('Remove-LegacyBranchProtection')
    }

    It 'uses backend-only CLI recovery authentication without changing provider OIDC' {
        $workflow = Get-Content -LiteralPath (Join-Path $script:repoRoot (
            '.github/workflows/repository-management-sync.yml'
        )) -Raw
        $syncStep = [regex]::Match(
            $workflow,
            '(?ms)^      - name: Run Terraform, reconcile repository settings and prepare file updates\r?\n.*?(?=^      - name:)'
        ).Value
        $syncStep | Should -Not -BeNullOrEmpty
        $worker = [regex]::Match($workflow, '(?ms)^  sync-repository:.*?(?=^  [a-z][a-z0-9-]+:|\z)').Value
        $worker | Should -Not -BeNullOrEmpty
        foreach ($name in 'TENANT', 'SUBSCRIPTION', 'CLIENT') {
            $worker | Should -Not -Match ('(?m)^\s*ARM_' + $name + '_ID:\s*')
            $workflow | Should -Match ('ARM_BACKEND_' + $name + '_ID: \$\{\{ vars\.ARM_BACKEND_' + $name + '_ID \}\}')
        }
        foreach ($name in @('TEST_BAMI_TENANT_ID', 'TEST_BAMI_CONTROLLER_CLIENT_ID', 'TEST_BAMI_ADMIN_SUBSCRIPTION_ID')) {
            $syncStep | Should -Match ($name + ': \$\{\{ vars\.' + $name + ' \}\}')
            $syncStep | Should -Match ($name + '\s*=\s*\$env:' + $name + '\b')
        }
        $syncStep | Should -Match '-bamiSettings \$bamiSettings'
        $syncStep | Should -Not -Match '-(?:managementGroupId|testSubscriptionIds|identityResourceGroupName)\b'
        $worker | Should -Not -Match 'gh auth login'
        $login = [regex]::Match($worker, '(?ms)^      - name: Sign in with the state backend identity\r?\n.*?(?=^      - name:)').Value
        $login | Should -Match 'uses: azure/login@7ddb5af1ef8758cf1353cf3b42f940aee27ba21c'
        foreach ($name in @('tenant', 'subscription', 'client')) {
            $login | Should -Match ($name + '-id: \$\{\{ steps\.state-backend\.outputs\.' + $name + '-id \}\}')
        }
        $login | Should -Not -Match 'TEST_BAMI|secrets\.|ARM_OIDC_TOKEN'
        @([regex]::Matches($worker, 'uses: azure/login@')) | Should -HaveCount 1
        $worker | Should -Not -Match '(?m)^      actions:'
        $worker | Should -Match '(?m)^      contents: read\r?$'
        $worker | Should -Match '(?m)^      id-token: write\r?$'
        $syncStep | Should -Not -Match 'ACTIONS_STATE_LOCK_TOKEN'
        $workflow | Should -Match '-stateTenantId \$env:ARM_BACKEND_TENANT_ID'
        $workflow | Should -Match '-stateClientId \$env:ARM_BACKEND_CLIENT_ID'
        $workflow | Should -Match '-stateSubscriptionId \$env:ARM_BACKEND_SUBSCRIPTION_ID'
        $workflow | Should -Match '-stateStorageAccountName \$env:ARM_BACKEND_STORAGE_ACCOUNT_NAME'
        $workflow | Should -Match '-stateContainerName \$env:ARM_BACKEND_STORAGE_CONTAINER_NAME'
        $workflow | Should -Match 'ARM_BACKEND_STORAGE_ACCOUNT_NAME: \$\{\{ vars\.ARM_BACKEND_STORAGE_ACCOUNT_NAME \}\}'
        $workflow | Should -Match 'ARM_BACKEND_STORAGE_CONTAINER_NAME: \$\{\{ vars\.ARM_BACKEND_STORAGE_CONTAINER_NAME \}\}'
        $workflow | Should -Match 'ARM_BACKEND_STORAGE_ACCOUNT_NAME: \$\{\{ steps\.state-backend\.outputs\.storage-account \}\}'
        $workflow | Should -Match 'ARM_BACKEND_STORAGE_CONTAINER_NAME: \$\{\{ steps\.state-backend\.outputs\.container \}\}'
        $workflow | Should -Not -Match 'stateResourceGroupName|STORAGE_ACCOUNT_RESOURCE_GROUP_NAME'
        $workflow | Should -Not -Match '(?<![A-Z_])STORAGE_ACCOUNT_(CONTAINER_)?NAME'
        $workflow | Should -Not -Match 'ARM_BACKEND_ENVIRONMENT_VARIABLE_SUFFIX|ARM_OIDC_TOKEN:'
        $workflow | Should -Not -Match 'AVM_SYNC_PAUSED'
    }

    It 'serializes the state-writing job across branches with GitHub Actions concurrency' {
        $workflow = Get-Content -LiteralPath (Join-Path $script:repoRoot (
            '.github/workflows/repository-management-sync.yml'
        )) -Raw
        $workflow | Should -Not -Match '(?m)^concurrency:'
        ([regex]::Matches($workflow, '(?m)^\s*concurrency:')).Count | Should -Be 1
        $worker = [regex]::Match($workflow, '(?ms)^  sync-repository:.*?(?=^  [a-z][a-z0-9-]+:|\z)').Value
        $concurrency = [regex]::Match($worker, '(?ms)^    concurrency:\r?\n(?<settings>.*?)(?=^    \S|\z)')
        $concurrency.Success | Should -BeTrue
        $concurrency.Groups['settings'].Value | Should -Match '(?m)^      group: repository-sync-state-\$\{\{ matrix\.repoId \}\}\r?$'
        $concurrency.Groups['settings'].Value | Should -Match '(?m)^      cancel-in-progress: false\r?$'
        $concurrency.Value | Should -Not -Match 'github\.(ref|sha|run_id)|matrix\.repoName'
        $worker | Should -Match '(?m)^          REPO_ID: \$\{\{ matrix\.repoId \}\}\r?$'
        $source = Get-Content -LiteralPath (Join-Path $script:repoRoot (
            'repository-management/repository-sync/scripts/lib/RetryHelpers.ps1'
        )) -Raw
        $source | Should -Not -Match 'actions/runs|actions/workflows|ACTIONS_STATE_LOCK_TOKEN|terraformlockid|force-unlock'
    }

    It 'pins the sole provider root to BAMI values without state-identity fallback' {
        $providerRoots = @(
            @{
                Path = Join-Path $script:repoRoot 'repository-management' 'repository-sync' 'terraform' 'terraform.tf'
                Tenant = 'var.bami_test_settings == null ? null : var.bami_test_settings.tenant_id'
                Subscription = 'var.bami_test_settings == null ? null : var.bami_test_settings.admin_subscription_id'
                Client = 'var.bami_test_settings == null ? null : var.bami_test_settings.controller_client_id'
            }
        )
        foreach ($root in $providerRoots) {
            $configuration = Get-Content -LiteralPath $root.Path -Raw
            foreach ($name in @('azapi', 'azuread')) {
                $provider = [regex]::Match(
                    $configuration,
                    '(?ms)^provider "' + $name + '" \{.*?^\}'
                ).Value
                $provider | Should -Not -BeNullOrEmpty
                $provider | Should -Match ('(?m)^\s*tenant_id\s*=\s*' + [regex]::Escape($root.Tenant) + '\s*$')
                $provider | Should -Match ('(?m)^\s*client_id\s*=\s*' + [regex]::Escape($root.Client) + '\s*$')
                if ($name -eq 'azapi') {
                    $provider | Should -Match ('(?m)^\s*subscription_id\s*=\s*' + [regex]::Escape($root.Subscription) + '\s*$')
                }
                $provider | Should -Match '(?m)^\s*use_oidc\s*=\s*true\s*$'
                $provider | Should -Match '(?m)^\s*use_cli\s*=\s*false\s*$'
                $provider | Should -Match '(?m)^\s*use_msi\s*=\s*false\s*$'
                $provider | Should -Not -Match 'ARM_BACKEND_|state-backend|var\.state_'
            }
        }
    }

    It 'removes the runtime resource-group parameter from both script surfaces' {
        (Get-Command Invoke-TerraformInit).Parameters.Keys | Should -Not -Contain 'stateResourceGroupName'
        $source = Get-Content -LiteralPath (Join-Path $script:repoRoot (
            'repository-management/repository-sync/scripts/Invoke-RepositorySync.ps1'
        )) -Raw
        $source | Should -Not -Match 'stateResourceGroupName'
    }
}

Describe 'Resolve-RepositorySyncStateConfiguration' {
    BeforeEach {
        $script:backend = @{
            TenantId = '44444444-4444-4444-8444-444444444444'
            SubscriptionId = '55555555-5555-4555-8555-555555555555'
            ClientId = '66666666-6666-4666-8666-666666666666'
            StorageAccountName = 'tmestorage'
            ContainerName = 'tme-state'
        }
    }

    It 'selects the complete backend without modifying the supplied settings' {
        $original = $script:backend.Clone()
        $selected = Resolve-RepositorySyncStateConfiguration -Backend $script:backend
        foreach ($key in $script:backend.Keys) {
            $selected.$key | Should -Be $script:backend[$key]
            $script:backend[$key] | Should -Be $original[$key]
        }
    }

    It 'does not accept a legacy configuration source' {
        (Get-Command Resolve-RepositorySyncStateConfiguration).Parameters.Keys | Should -Not -Contain 'Legacy'
    }

    It 'rejects every incomplete configuration instead of mixing tenants or accounts' {
        $names = @('TenantId', 'SubscriptionId', 'ClientId', 'StorageAccountName', 'ContainerName')
        foreach ($mask in 0..30) {
            $partial = @{}
            foreach ($index in 0..4) {
                if ($mask -band (1 -shl $index)) {
                    $partial[$names[$index]] = $script:backend[$names[$index]]
                }
            }
            { Resolve-RepositorySyncStateConfiguration -Backend $partial } |
                Should -Throw '*all five*'
        }
    }

    It 'rejects blank values for each backend field' -ForEach @(
        @{ Value = $null }
        @{ Value = '' }
        @{ Value = ' ' }
    ) {
        foreach ($key in $script:backend.Keys) {
            $partial = $script:backend.Clone()
            $partial[$key] = $Value
            { Resolve-RepositorySyncStateConfiguration -Backend $partial } | Should -Throw '*all five*'
        }
    }

    It 'rejects invalid storage names' -ForEach @(
        @{ Key = 'StorageAccountName'; Value = 'UpperCaseAccount'; Message = '*state storage account*' }
        @{ Key = 'StorageAccountName'; Value = 'too-long-storage-account-name'; Message = '*state storage account*' }
        @{ Key = 'ContainerName'; Value = '-leading-hyphen'; Message = '*state container*' }
        @{ Key = 'ContainerName'; Value = 'double--hyphen'; Message = '*state container*' }
        @{ Key = 'ContainerName'; Value = 'state/path'; Message = '*state container*' }
    ) {
        $script:backend[$Key] = $Value
        { Resolve-RepositorySyncStateConfiguration -Backend $script:backend } |
            Should -Throw $Message
    }

    It 'rejects invalid identity values even with complete storage configuration' {
        $script:backend.ClientId = 'not-a-guid'
        { Resolve-RepositorySyncStateConfiguration -Backend $script:backend } |
            Should -Throw '*non-empty GUIDs*'
    }
}

Describe 'State backend workflow resolution' {
    It 'resolves the actual workflow script without mixing configurations' -ForEach @(
        @{ Mode = 'backend' }
        @{ Mode = 'legacy' }
        @{ Mode = 'missing' }
        @{ Mode = 'partial' }
    ) {
        $workflow = Get-Content -Raw (Join-Path $script:repoRoot '.github/workflows/repository-management-sync.yml')
        $step = [regex]::Match($workflow, '(?ms)^      - name: Resolve state backend\r?\n.*?^        run: \|\r?\n(?<body>.*?)(?=^      - name:)')
        $step.Success | Should -BeTrue
        $bindings = @([regex]::Matches($step.Value, '(?m)^          ([A-Z_]+): \$\{\{ vars\.\1 \}\}') |
            ForEach-Object { $_.Groups[1].Value } | Sort-Object)
        $bindings | Should -Be @(
            'ARM_BACKEND_CLIENT_ID', 'ARM_BACKEND_STORAGE_ACCOUNT_NAME', 'ARM_BACKEND_STORAGE_CONTAINER_NAME',
            'ARM_BACKEND_SUBSCRIPTION_ID', 'ARM_BACKEND_TENANT_ID'
        )
        $body = [regex]::Replace($step.Groups['body'].Value, '(?m)^          ', '')
        $resolve = [scriptblock]::Create($body)
        $variables = @{
            ARM_TENANT_ID = '11111111-1111-4111-8111-111111111111'
            ARM_SUBSCRIPTION_ID = '22222222-2222-4222-8222-222222222222'
            ARM_CLIENT_ID = '33333333-3333-4333-8333-333333333333'
            STORAGE_ACCOUNT_NAME = ''
            STORAGE_ACCOUNT_CONTAINER_NAME = ''
            ARM_BACKEND_TENANT_ID = ''
            ARM_BACKEND_SUBSCRIPTION_ID = ''
            ARM_BACKEND_CLIENT_ID = ''
            ARM_BACKEND_STORAGE_ACCOUNT_NAME = ''
            ARM_BACKEND_STORAGE_CONTAINER_NAME = ''
            GITHUB_OUTPUT = Join-Path $TestDrive "$Mode-outputs.txt"
        }
        if ($Mode -eq 'legacy') {
            $variables.STORAGE_ACCOUNT_NAME = 'originalstorage'
            $variables.STORAGE_ACCOUNT_CONTAINER_NAME = 'original-state'
        }
        if ($Mode -in @('backend', 'partial')) {
            $variables.ARM_BACKEND_TENANT_ID = '44444444-4444-4444-8444-444444444444'
            $variables.ARM_BACKEND_SUBSCRIPTION_ID = '55555555-5555-4555-8555-555555555555'
            $variables.ARM_BACKEND_CLIENT_ID = '66666666-6666-4666-8666-666666666666'
            $variables.ARM_BACKEND_STORAGE_ACCOUNT_NAME = 'tmestorage'
            if ($Mode -eq 'backend') {
                $variables.ARM_BACKEND_STORAGE_CONTAINER_NAME = 'tme-state'
            }
        }
        $previous = @{}
        foreach ($name in $variables.Keys) {
            $previous[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        Push-Location (Join-Path $script:repoRoot 'repository-management/repository-sync')
        try {
            foreach ($name in $variables.Keys) {
                [Environment]::SetEnvironmentVariable($name, $variables[$name])
            }
            if ($Mode -ne 'backend') {
                { & $resolve } | Should -Throw '*all five*'
                Test-Path -LiteralPath $variables.GITHUB_OUTPUT | Should -BeFalse
            }
            else {
                & $resolve
                $output = Get-Content -LiteralPath $variables.GITHUB_OUTPUT
                $output.Count | Should -Be 5
                $output | Should -Contain "tenant-id=$($variables.ARM_BACKEND_TENANT_ID)"
                $output | Should -Contain "subscription-id=$($variables.ARM_BACKEND_SUBSCRIPTION_ID)"
                $output | Should -Contain "client-id=$($variables.ARM_BACKEND_CLIENT_ID)"
                $output | Should -Contain 'storage-account=tmestorage'
                $output | Should -Contain 'container=tme-state'
            }
            foreach ($name in 'ARM_TENANT_ID', 'ARM_SUBSCRIPTION_ID', 'ARM_CLIENT_ID') {
                [Environment]::GetEnvironmentVariable($name) | Should -Be $variables[$name]
            }
        }
        finally {
            Pop-Location
            foreach ($name in $previous.Keys) {
                [Environment]::SetEnvironmentVariable($name, $previous[$name])
            }
        }
    }
}

Describe 'Resolve-RepositorySyncStateIdentity' {
    It 'returns no override when all values are unset' {
        Resolve-RepositorySyncStateIdentity | Should -BeNullOrEmpty
    }

    It 'rejects every partial combination' -ForEach @(
        @{ Tenant = $true; Subscription = $false; Client = $false }
        @{ Tenant = $false; Subscription = $true; Client = $false }
        @{ Tenant = $false; Subscription = $false; Client = $true }
        @{ Tenant = $true; Subscription = $true; Client = $false }
        @{ Tenant = $true; Subscription = $false; Client = $true }
        @{ Tenant = $false; Subscription = $true; Client = $true }
    ) {
        $id = '11111111-1111-4111-8111-111111111111'
        $parameters = @{
            TenantId = $(if ($Tenant) { $id } else { '' })
            SubscriptionId = $(if ($Subscription) { $id } else { '' })
            ClientId = $(if ($Client) { $id } else { '' })
        }
        { Resolve-RepositorySyncStateIdentity @parameters } | Should -Throw '*all three*'
    }

    It 'rejects invalid or empty GUIDs' -ForEach @(
        @{ Value = 'not-a-guid' }
        @{ Value = '00000000-0000-0000-0000-000000000000' }
    ) {
        {
            Resolve-RepositorySyncStateIdentity -TenantId $Value `
                -SubscriptionId '11111111-1111-4111-8111-111111111111' `
                -ClientId '22222222-2222-4222-8222-222222222222'
        } | Should -Throw '*non-empty GUIDs*'
    }
}
