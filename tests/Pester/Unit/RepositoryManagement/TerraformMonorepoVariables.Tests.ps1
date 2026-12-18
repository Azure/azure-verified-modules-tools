Describe 'Terraform monorepo test variable publication' {
    BeforeAll {
        $root = Join-Path $PSScriptRoot '..' '..' '..' '..'
        $management = Join-Path $root 'repository-management'
        . (Join-Path $root 'tests' 'fixtures' 'TestTenant.ps1')
        . (Join-Path $management 'shared' 'TestTenant.ps1')
        . (Join-Path $management 'repository-sync' 'scripts' 'lib' 'RetryHelpers.ps1')
        . (Join-Path $management 'bicep-test-tenant-sync' 'scripts' 'lib' 'TerraformTestVariables.ps1')
        . (Join-Path $management 'bicep-test-tenant-sync' 'scripts' 'lib' 'ModuleConfig.ps1')
        $script:settings = New-AvmTestBamiSettings
        $script:settings.TEST_BAMI_SUBSCRIPTION_IDS[1].tag = 'Reserved'
        $script:settings.TEST_BAMI_SUBSCRIPTION_IDS[2].tag = 'General'
        $script:map = '{"tf/ptn/first":"20000000-0000-4000-8000-000000000001","tf/res/provider/new":"20000000-0000-4000-8000-000000000002"}'
    }

    BeforeEach {
        $script:previousToken = $env:GH_TOKEN
        $env:GH_TOKEN = 'mock-token'
        $settings = Get-AvmBamiSettings -Values $script:settings
        $script:variables = @{
            ARM_TENANT_ID = $settings.TEST_BAMI_TENANT_ID
            TEST_SUBSCRIPTION_IDS = $settings.TEST_BAMI_SUBSCRIPTION_IDS
            TEST_CLIENT_IDS = '{"tf/ptn/retired":"20000000-0000-4000-8000-000000000003"}'
        }
        $script:writes = [System.Collections.Generic.List[string]]::new()
        Mock Invoke-RepositorySyncProcess {
            if ('GET' -cin $Arguments) {
                $name = ($Arguments[-1] -split '/')[-1]
                if ($name -ceq 'variables?per_page=1') { return @{ ExitCode = 0 } }
                if (-not $script:variables.ContainsKey($name)) { return @{ ExitCode = 1; StdErr = 'HTTP 404' } }
                return @{ ExitCode = 0; StdOut = (ConvertTo-Json -Compress @{ name = $name; value = $script:variables[$name] }) }
            }
            $request = Get-Content -LiteralPath $Arguments[-1] -Raw | ConvertFrom-Json
            $script:writes.Add($request.name)
            $script:variables[$request.name] = $request.value
            return @{ ExitCode = 0 }
        }
    }

    AfterEach {
        [Environment]::SetEnvironmentVariable('GH_TOKEN', ($script:previousToken ?? [NullString]::Value))
    }

    It 'replaces rather than merges the verified map without writing shared values' {
        Publish-AvmTerraformMonorepoTestVariables -Settings $script:settings -ModuleClientIds $script:map
        $script:variables.TEST_CLIENT_IDS | Should -BeExactly $script:map
        $script:variables.ARM_TENANT_ID | Should -BeExactly $script:settings.TEST_BAMI_TENANT_ID
        $pool = ConvertFrom-Json $script:variables.TEST_SUBSCRIPTION_IDS -AsHashtable -NoEnumerate
        $pool | Should -HaveCount 28
        $pool[1].tag | Should -BeExactly 'Reserved'
        $pool[2].tag | Should -BeExactly 'General'
        $script:writes.ToArray() | Should -Be @('TEST_CLIENT_IDS')

        Publish-AvmTerraformMonorepoTestVariables -Settings $script:settings -ModuleClientIds $script:map
        $script:writes.Count | Should -Be 1
    }

    It 'rejects a malformed map or a different tenant before any write' {
        { Publish-AvmTerraformMonorepoTestVariables -Settings $script:settings -ModuleClientIds '{"tf/ptn/new":"invalid"}' } |
            Should -Throw '*nonempty client GUIDs*'
        { Publish-AvmTerraformMonorepoTestVariables -Settings $script:settings -ModuleClientIds '{}' } |
            Should -Throw '*nonempty verified module map*'
        $script:variables.ARM_TENANT_ID = '20000000-0000-4000-8000-000000000004'
        { Publish-AvmTerraformMonorepoTestVariables -Settings $script:settings -ModuleClientIds $script:map } |
            Should -Throw '*does not confirm the configured BAMI tenant*'
        $script:writes.Count | Should -Be 0
    }

    It 'rejects absent or different lifecycle-owned shared values without writing the map' -ForEach @(
        @{ Name = 'ARM_TENANT_ID'; Value = $null; Message = '*configured BAMI tenant*' }
        @{ Name = 'TEST_SUBSCRIPTION_IDS'; Value = $null; Message = '*lifecycle-owned BAMI pool*' }
        @{ Name = 'TEST_SUBSCRIPTION_IDS'; Value = '[]'; Message = '*lifecycle-owned BAMI pool*' }
    ) {
        if ($null -eq $Value) { $script:variables.Remove($Name) } else { $script:variables[$Name] = $Value }
        { Publish-AvmTerraformMonorepoTestVariables -Settings $script:settings -ModuleClientIds $script:map } |
            Should -Throw $Message
        $script:writes | Should -HaveCount 0
    }

    It 'fails if a map write is acknowledged without changing the value' {
        Mock Start-Sleep {}
        Mock Invoke-RepositorySyncProcess { @{ ExitCode = 0 } } -ParameterFilter { 'PATCH' -cin $Arguments }
        { Publish-AvmTerraformMonorepoTestVariables -Settings $script:settings -ModuleClientIds $script:map } |
            Should -Throw '*TEST_CLIENT_IDS write was acknowledged but readback did not confirm it*'
        Should -Invoke Invoke-RepositorySyncProcess -Times 1 -Exactly -ParameterFilter { 'PATCH' -cin $Arguments }
    }

    It 'allows Terraform apply only from protected main rather than a manual branch' {
        Mock Resolve-AvmBicepSyncRunContext { [pscustomobject]@{ IsManualBranch = $false } }
        $previousProtection = $env:GITHUB_REF_PROTECTED
        $previousEvent = $env:GITHUB_EVENT_NAME
        try {
            $env:GITHUB_EVENT_NAME = 'workflow_dispatch'
            $env:GITHUB_REF_PROTECTED = 'false'
            { Assert-AvmTerraformMonorepoApplyContext } | Should -Throw '*protected Tools main*'
            $env:GITHUB_REF_PROTECTED = 'true'
            { Assert-AvmTerraformMonorepoApplyContext } | Should -Not -Throw
            Mock Resolve-AvmBicepSyncRunContext { [pscustomobject]@{ IsManualBranch = $true } }
            { Assert-AvmTerraformMonorepoApplyContext } | Should -Throw '*protected Tools main*'
        }
        finally {
            [Environment]::SetEnvironmentVariable('GITHUB_REF_PROTECTED', ($previousProtection ?? [NullString]::Value))
            [Environment]::SetEnvironmentVariable('GITHUB_EVENT_NAME', ($previousEvent ?? [NullString]::Value))
        }
    }
}

Describe 'Terraform monorepo test variable cutover preflight' {
        BeforeAll {
            $management = Join-Path $PSScriptRoot '..' '..' '..' '..' 'repository-management'
            . (Join-Path $management 'repository-sync' 'scripts' 'lib' 'RetryHelpers.ps1')
            . (Join-Path $management 'bicep-test-tenant-sync' 'scripts' 'lib' 'ModuleConfig.ps1')
        }

        It 'blocks active runs from a different revision in either cutover workflow' {
            Mock Invoke-RepositoryGitHubApi {
                @{ workflow_runs = @(
                        if ($Endpoint.Contains($script:activeRunEndpoint, [StringComparison]::Ordinal)) {
                            @{ id = 123; head_sha = 'b' * 40 }
                        }
                    )
                }
            }
            foreach ($run in @(
                    @{ workflow = 'repository-management-sync.yml'; status = 'in_progress' }
                    @{ workflow = 'terraform-publish.yml'; status = 'queued' }
                )) {
                $script:activeRunEndpoint = "/$($run.workflow)/runs?status=$($run.status)&"
                { Assert-AvmTerraformMonorepoCutoverDrained -Revision ('a' * 40) } |
                    Should -Throw "*$($run.workflow)*run 123*$($run.status)*"
            }
        }

        It 'allows active runs on the same revision but fails closed if runs cannot be listed' {
            Mock Invoke-RepositoryGitHubApi { @{ workflow_runs = @(@{ id = 123; head_sha = 'a' * 40 }) } }
            { Assert-AvmTerraformMonorepoCutoverDrained -Revision ('a' * 40) } | Should -Not -Throw
            Mock Invoke-RepositoryGitHubApi { @{ workflow_runs = $null } }
            { Assert-AvmTerraformMonorepoCutoverDrained -Revision ('a' * 40) } | Should -Throw '*did not return a workflow run list*'
        }
    It 'checks for older runs only on manually dispatched Terraform applies' {
        $management = Join-Path $PSScriptRoot '..' '..' '..' '..' 'repository-management'
        $entry = Join-Path $management 'bicep-test-tenant-sync' 'scripts' 'Invoke-BicepModuleIdentitySync.ps1'
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($entry, [ref]$null, [ref]$null)
        $guard = $ast.Find({
                param($node)
                $node -is [System.Management.Automation.Language.IfStatementAst] -and
                    $node.Extent.Text.Contains('Assert-AvmTerraformMonorepoApplyContext')
            }, $true)
        $check = [scriptblock]::Create($guard.Extent.Text)
        Mock Assert-AvmTerraformMonorepoApplyContext {}
        Mock Assert-AvmTerraformMonorepoCutoverDrained {}
        $previousEvent = $env:GITHUB_EVENT_NAME
        $previousSha = $env:GITHUB_SHA
        try {
            $env:GITHUB_SHA = 'a' * 40
            $Apply = $true
            $Repository = 'Azure/avm'
            $env:GITHUB_EVENT_NAME = 'schedule'
            & $check
            Should -Invoke Assert-AvmTerraformMonorepoCutoverDrained -Times 0 -Exactly
            $env:GITHUB_EVENT_NAME = 'workflow_dispatch'
            & $check
            Should -Invoke Assert-AvmTerraformMonorepoCutoverDrained -Times 1 -Exactly
            Should -Invoke Assert-AvmTerraformMonorepoApplyContext -Times 2 -Exactly
        }
        finally {
            [Environment]::SetEnvironmentVariable('GITHUB_EVENT_NAME', ($previousEvent ?? [NullString]::Value))
            [Environment]::SetEnvironmentVariable('GITHUB_SHA', ($previousSha ?? [NullString]::Value))
        }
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
