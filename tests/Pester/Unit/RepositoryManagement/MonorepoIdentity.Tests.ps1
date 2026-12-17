Describe 'Terraform monorepo test variable publication' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..' '..' '..' '..' 'repository-management' 'repository-sync' 'scripts' 'lib' 'RetryHelpers.ps1')
        . (Join-Path $PSScriptRoot '..' '..' '..' '..' 'repository-management' 'repository-sync' 'scripts' 'lib' 'MonorepoIdentity.ps1')
        $script:modulePaths = @{ 'avm-ptn-example-repo' = 'tf/ptn/example-repo'; 'avm-res-network-vnet' = 'tf/res/network/vnet' }
        $script:oldTenant = '00000000-0000-4000-8000-000000000001'
        $script:newTenant = '00000000-0000-4000-8000-000000000002'
        $script:pool = '[{"id":"00000000-0000-4000-8000-000000000003","name":"General test"}]'
        $script:exampleId = '00000000-0000-4000-8000-000000000011'
        $script:vnetId = '00000000-0000-4000-8000-000000000012'
        function New-IdentityFile([string] $Path, [string] $ClientId, [string] $Tenant = $script:newTenant) {
            $file = Join-Path $TestDrive "$($Path.Replace('/', '-')).json"
            [ordered]@{ modulePath = $Path; tenantId = $Tenant; clientId = $ClientId; subscriptionIds = $script:pool } |
                ConvertTo-Json -Compress | Set-Content -LiteralPath $file -Encoding utf8NoBOM
            $file
        }
    }

    BeforeEach {
        $script:modulePaths = @{
            'avm-ptn-example-repo' = 'tf/ptn/example-repo'
            'avm-res-network-vnet' = 'tf/res/network/vnet'
        }
        $script:previousToken = $env:AVM_MONOREPO_VARIABLE_TOKEN
        $script:previousOffline = $env:AVM_OFFLINE
        $env:AVM_MONOREPO_VARIABLE_TOKEN = 'scoped-app-token'
        $env:AVM_OFFLINE = '0'
        $script:variables = @{
            ARM_TENANT_ID         = $script:oldTenant
            TEST_SUBSCRIPTION_IDS = $script:pool
            TEST_CLIENT_IDS       = '{"tf/ptn/example-repo":"00000000-0000-4000-8000-000000000021","tf/res/network/vnet":"00000000-0000-4000-8000-000000000022"}'
        }
        $script:hiddenWrite = ''
        $script:writes = [System.Collections.Generic.List[string]]::new()
        $script:all = @('avm-ptn-example-repo', 'avm-res-network-vnet')
        Mock Invoke-RepositorySyncProcess {
            if ('GET' -in $Arguments) {
                $name = ($Arguments[-1] -split '/')[-1]
                if (-not $script:variables.ContainsKey($name)) {
                    return @{ ExitCode = 1; StdErr = 'gh: Not Found (HTTP 404)' }
                }
                return @{ ExitCode = 0; StdOut = (@{ name = $name; value = $script:variables[$name] } | ConvertTo-Json -Compress) }
            }
            $request = Get-Content -LiteralPath $Arguments[-1] -Raw | ConvertFrom-Json -AsHashtable
            $script:writes.Add($request.name)
            if ($request.name -cne $script:hiddenWrite) { $script:variables[$request.name] = $request.value }
            return @{ ExitCode = 0 }
        }
    }

    AfterEach {
        $env:AVM_MONOREPO_VARIABLE_TOKEN = $script:previousToken
        $env:AVM_OFFLINE = $script:previousOffline
    }

    It 'publishes the full map only after lifecycle-owned shared values match every module' {
        $script:variables.ARM_TENANT_ID = $script:newTenant
        $files = @(
            New-IdentityFile 'tf/res/network/vnet' $script:vnetId
            New-IdentityFile 'tf/ptn/example-repo' $script:exampleId
        )
        Publish-RepositoryMonorepoTestConfiguration -ModulePaths $script:modulePaths -RunModuleIds $script:all -IdentityFiles $files
        $script:variables.ARM_TENANT_ID | Should -BeExactly $script:newTenant
        $script:variables.TEST_SUBSCRIPTION_IDS | Should -BeExactly $script:pool
        $script:variables.TEST_CLIENT_IDS |
            Should -BeExactly ('{"tf/ptn/example-repo":"' + $script:exampleId + '","tf/res/network/vnet":"' + $script:vnetId + '"}')
        $script:writes | Should -Be @('TEST_CLIENT_IDS')
        Should -Invoke Invoke-RepositorySyncProcess -Times 1 -Exactly -ParameterFilter {
            'PATCH' -in $Arguments -and $EnvVars.GH_TOKEN -ceq 'scoped-app-token'
        }
        Publish-RepositoryMonorepoTestConfiguration -ModulePaths $script:modulePaths -RunModuleIds $script:all -IdentityFiles $files
        Should -Invoke Invoke-RepositorySyncProcess -Times 1 -Exactly -ParameterFilter { 'PATCH' -in $Arguments }
    }

    It 'publishes nothing when a module in this run was not verified' {
        { Publish-RepositoryMonorepoTestConfiguration -ModulePaths $script:modulePaths -RunModuleIds $script:all `
                -IdentityFiles @(New-IdentityFile 'tf/ptn/example-repo' $script:exampleId) } |
            Should -Throw '*did not verify tf/res/network/vnet*'
        Should -Invoke Invoke-RepositorySyncProcess -Times 0 -Exactly
    }

    It 'replaces only the selected module entry in a partial run' {
        $script:variables.ARM_TENANT_ID = $script:newTenant
        Publish-RepositoryMonorepoTestConfiguration -ModulePaths $script:modulePaths -RunModuleIds @('avm-ptn-example-repo') `
            -IdentityFiles @(New-IdentityFile 'tf/ptn/example-repo' $script:exampleId)
        $script:variables.TEST_CLIENT_IDS |
            Should -BeExactly ('{"tf/ptn/example-repo":"' + $script:exampleId + '","tf/res/network/vnet":"00000000-0000-4000-8000-000000000022"}')
        $script:writes | Should -Be @('TEST_CLIENT_IDS')
    }

    It 'allows a paused unselected module to have no published entry in a partial run' {
        $script:modulePaths['avm-utl-network-ip-addresses'] = 'tf/utl/network-ip-addresses'
        $script:variables.ARM_TENANT_ID = $script:newTenant
        Publish-RepositoryMonorepoTestConfiguration -ModulePaths $script:modulePaths `
            -RunModuleIds @('avm-ptn-example-repo') `
            -IdentityFiles @(New-IdentityFile 'tf/ptn/example-repo' $script:exampleId) `
            -PausedModulePaths @('tf/utl/network-ip-addresses')
        $script:variables.TEST_CLIENT_IDS |
            Should -BeExactly ('{"tf/ptn/example-repo":"' + $script:exampleId + '","tf/res/network/vnet":"00000000-0000-4000-8000-000000000022"}')
        $script:writes | Should -Be @('TEST_CLIENT_IDS')
    }

    It 'requires a full run when the published map lacks an unselected module' {
        $script:variables.ARM_TENANT_ID = $script:newTenant
        $script:variables.TEST_CLIENT_IDS = '{"tf/ptn/example-repo":"00000000-0000-4000-8000-000000000021"}'
        { Publish-RepositoryMonorepoTestConfiguration -ModulePaths $script:modulePaths -RunModuleIds @('avm-ptn-example-repo') `
                -IdentityFiles @(New-IdentityFile 'tf/ptn/example-repo' $script:exampleId) } |
            Should -Throw '*no entry for tf/res/network/vnet*full sync*'
        $script:variables.Remove('TEST_CLIENT_IDS')
        { Publish-RepositoryMonorepoTestConfiguration -ModulePaths $script:modulePaths -RunModuleIds @('avm-ptn-example-repo') `
                -IdentityFiles @(New-IdentityFile 'tf/ptn/example-repo' $script:exampleId) } |
            Should -Throw '*no entry for tf/res/network/vnet*'
        $script:writes | Should -HaveCount 0
    }

    It 'rejects identities that disagree with lifecycle-owned shared settings' {
        { Publish-RepositoryMonorepoTestConfiguration -ModulePaths $script:modulePaths -RunModuleIds @('avm-ptn-example-repo') `
                -IdentityFiles @(New-IdentityFile 'tf/ptn/example-repo' $script:exampleId) } |
            Should -Throw '*lifecycle-owned Azure/avm*'
        $script:writes | Should -HaveCount 0
    }

    It 'publishes nothing when verified modules disagree on the tenant' {
        $files = @(
            New-IdentityFile 'tf/ptn/example-repo' $script:exampleId
            New-IdentityFile 'tf/res/network/vnet' $script:vnetId $script:oldTenant
        )
        { Publish-RepositoryMonorepoTestConfiguration -ModulePaths $script:modulePaths -RunModuleIds $script:all -IdentityFiles $files } |
            Should -Throw '*disagree*'
        Should -Invoke Invoke-RepositorySyncProcess -Times 0 -Exactly
    }

    It 'writes nothing in preview' {
        $script:variables.ARM_TENANT_ID = $script:newTenant
        $files = @(
            New-IdentityFile 'tf/ptn/example-repo' $script:exampleId
            New-IdentityFile 'tf/res/network/vnet' $script:vnetId
        )
        Publish-RepositoryMonorepoTestConfiguration -ModulePaths $script:modulePaths -RunModuleIds $script:all -IdentityFiles $files -WhatIf
        Should -Invoke Invoke-RepositorySyncProcess -Times 0 -Exactly
    }

    It 'creates an absent variable and reports an acknowledged write that never becomes visible' {
        $script:variables.ARM_TENANT_ID = $script:newTenant
        $script:variables.Remove('TEST_CLIENT_IDS')
        $script:hiddenWrite = 'TEST_CLIENT_IDS'
        Mock Start-Sleep {}
        $files = @(
            New-IdentityFile 'tf/ptn/example-repo' $script:exampleId
            New-IdentityFile 'tf/res/network/vnet' $script:vnetId
        )
        { Publish-RepositoryMonorepoTestConfiguration -ModulePaths $script:modulePaths -RunModuleIds $script:all -IdentityFiles $files } |
            Should -Throw '*TEST_CLIENT_IDS*readback did not confirm*'
        Should -Invoke Invoke-RepositorySyncProcess -Times 1 -Exactly -ParameterFilter {
            'POST' -in $Arguments -and 'repos/Azure/avm/actions/variables' -in $Arguments
        }
    }
}

Describe 'Terraform monorepo publication supersession' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..' '..' '..' '..' 'repository-management' 'repository-sync' 'scripts' 'lib' 'RetryHelpers.ps1')
        . (Join-Path $PSScriptRoot '..' '..' '..' '..' 'repository-management' 'repository-sync' 'scripts' 'lib' 'MonorepoIdentity.ps1')
    }

    BeforeEach {
        $script:runs = @()
        Mock Invoke-RepositorySyncProcess {
            if ($Arguments[-1] -like '*/actions/runs/10') {
                return @{ ExitCode = 0; StdOut = '{"id":10,"workflow_id":7,"run_started_at":"2026-12-15T08:00:00Z"}' }
            }
            @{ ExitCode = 0; StdOut = (@{ workflow_runs = @($script:runs) } | ConvertTo-Json -Depth 5 -Compress) }
        }
    }

    It 'skips when a newer apply covering this run''s modules has started: <Title>' -ForEach @(
        @{ Title = 'Repos: Terraform Sync (apply: All)'; Started = '2026-12-15T09:00:00Z'; Conclusion = $null; Expected = $true }
        @{ Title = 'Repos: Terraform Sync (apply: avm-ptn-example-repo)'; Started = '2026-12-15T09:00:00Z'; Conclusion = $null; Expected = $true }
        @{ Title = 'Repos: Terraform Sync (apply: avm-res-network-vnet)'; Started = '2026-12-15T09:00:00Z'; Conclusion = $null; Expected = $false }
        @{ Title = 'Repos: Terraform Sync (plan: All)'; Started = '2026-12-15T09:00:00Z'; Conclusion = $null; Expected = $false }
        @{ Title = 'Repos: Terraform Sync (apply: All)'; Started = '2026-12-15T07:00:00Z'; Conclusion = $null; Expected = $false }
        @{ Title = 'Repos: Terraform Sync (apply: All)'; Started = '2026-12-15T09:00:00Z'; Conclusion = 'cancelled'; Expected = $false }
        @{ Title = 'Repos: Terraform Sync (apply: All)'; Started = '2026-12-15T09:00:00Z'; Conclusion = 'failure'; Expected = $false }
        @{ Title = 'Repos: Terraform Sync (apply: All)'; Started = '2026-12-15T09:00:00Z'; Conclusion = 'success'; Expected = $true }
    ) {
        $script:runs = @(
            @{ id = 10; display_title = 'Repos: Terraform Sync (apply: All)'; run_started_at = '2026-12-15T08:00:00Z'; conclusion = $null; html_url = 'self' }
            @{ id = 11; display_title = $Title; run_started_at = $Started; conclusion = $Conclusion; html_url = 'newer'
                status = if ($Conclusion) { 'completed' } else { 'in_progress' } }
        )
        $newer = Test-RepositoryMonorepoPublicationSuperseded -RunId 10 -RunModuleIds @('avm-ptn-example-repo')
        [bool]$newer | Should -Be $Expected
    }
}

Describe 'Terraform monorepo test variable consumers' {
    It 'reads the published set only through vars, which Dependabot-triggered runs receive' {
        $workflows = Join-Path $PSScriptRoot '..' '..' '..' '..' '.github' 'workflows'
        foreach ($name in 'terraform-monorepo-module.yml', 'terraform-monorepo-e2e.yml') {
            $text = Get-Content -LiteralPath (Join-Path $workflows $name) -Raw
            $text | Should -Not -Match 'secrets\.(ARM_TENANT_ID|TEST_SUBSCRIPTION_IDS|TEST_CLIENT_IDS)\b' -Because $name
            foreach ($variable in 'ARM_TENANT_ID', 'TEST_SUBSCRIPTION_IDS', 'TEST_CLIENT_IDS') {
                $text | Should -Match "vars\.$variable\b" -Because "$name reads $variable"
            }
        }
    }
}
