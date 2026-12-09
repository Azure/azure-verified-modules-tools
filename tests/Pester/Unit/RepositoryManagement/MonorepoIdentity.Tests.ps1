Describe 'Terraform monorepo test identity publication' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..' '..' '..' '..' 'repository-management' 'repository-sync' 'scripts' 'lib' 'RetryHelpers.ps1')
        . (Join-Path $PSScriptRoot '..' '..' '..' '..' 'repository-management' 'repository-sync' 'scripts' 'lib' 'MonorepoIdentity.ps1')
        $script:exampleId = '00000000-0000-4000-8000-000000000001'
        $script:otherId = '00000000-0000-4000-8000-000000000002'
        $script:settings = @{
            clientId      = $script:exampleId
            tenantId      = '00000000-0000-4000-8000-000000000003'
            subscriptions = @([ordered]@{ id = '00000000-0000-4000-8000-000000000004'; name = 'General test' })
        }
    }

    BeforeEach {
        $script:previousToken = $env:AVM_MONOREPO_VARIABLE_TOKEN
        $script:previousOffline = $env:AVM_OFFLINE
        $env:AVM_MONOREPO_VARIABLE_TOKEN = 'scoped-app-token'
        $env:AVM_OFFLINE = '0'
        $script:variables = @{
            ARM_TENANT_ID         = $script:settings.tenantId
            TEST_SUBSCRIPTION_IDS = ConvertTo-Json -InputObject $script:settings.subscriptions -Compress
            TEST_CLIENT_IDS       = '{"tf/res/network/vnet":"' + $script:otherId + '"}'
        }
        $script:hiddenWrite = ''
        $script:request = $null
        Mock Invoke-RepositorySyncProcess {
            if ('GET' -in $Arguments) {
                $name = ($Arguments[-1] -split '/')[-1]
                if (-not $script:variables.ContainsKey($name)) {
                    return @{ ExitCode = 1; StdErr = 'gh: Not Found (HTTP 404)' }
                }
                return @{ ExitCode = 0; StdOut = (@{ name = $name; value = $script:variables[$name] } | ConvertTo-Json -Compress) }
            }
            $script:request = Get-Content -LiteralPath $Arguments[-1] -Raw | ConvertFrom-Json -AsHashtable
            if ($script:request.name -cne $script:hiddenWrite) { $script:variables[$script:request.name] = $script:request.value }
            return @{ ExitCode = 0 }
        }
    }

    AfterEach {
        $env:AVM_MONOREPO_VARIABLE_TOKEN = $script:previousToken
        $env:AVM_OFFLINE = $script:previousOffline
    }

    It 'patches the scoped variable while preserving existing entries' {
        Publish-RepositoryMonorepoTestConfiguration -ModulePath 'tf/ptn/example-repo' -TestSettings $script:settings
        $script:request.name | Should -BeExactly 'TEST_CLIENT_IDS'
        $mapping = $script:request.value | ConvertFrom-Json -AsHashtable
        $mapping['tf/res/network/vnet'] | Should -BeExactly $script:otherId
        $mapping['tf/ptn/example-repo'] | Should -BeExactly $script:exampleId
        Should -Invoke Invoke-RepositorySyncProcess -Times 1 -Exactly -ParameterFilter {
            'PATCH' -in $Arguments -and 'repos/Azure/avm/actions/variables/TEST_CLIENT_IDS' -in $Arguments -and
                $EnvVars.GH_TOKEN -ceq 'scoped-app-token'
        }
        Publish-RepositoryMonorepoTestConfiguration -ModulePath 'tf/ptn/example-repo' -TestSettings $script:settings
        Should -Invoke Invoke-RepositorySyncProcess -Times 1 -Exactly -ParameterFilter { 'PATCH' -in $Arguments }
        Should -Invoke Invoke-RepositorySyncProcess -Times 3 -Exactly -ParameterFilter {
            'GET' -in $Arguments -and 'repos/Azure/avm/actions/variables/TEST_CLIENT_IDS' -in $Arguments
        }
    }

    It 'never overwrites a malformed published map' {
        $script:variables.TEST_CLIENT_IDS = '{"tf/ptn/example-repo":"not-a-guid"}'
        { Publish-RepositoryMonorepoTestConfiguration -ModulePath 'tf/ptn/example-repo' -TestSettings $script:settings } |
            Should -Throw '*nonempty client GUIDs*'
        Should -Invoke Invoke-RepositorySyncProcess -Times 0 -Exactly -ParameterFilter { 'PATCH' -in $Arguments }
    }

    It 'creates the first entry only when the variable is absent' {
        $script:variables.Remove('TEST_CLIENT_IDS')
        Publish-RepositoryMonorepoTestConfiguration -ModulePath 'tf/ptn/example-repo' -TestSettings $script:settings
        ($script:request.value | ConvertFrom-Json -AsHashtable)['tf/ptn/example-repo'] |
            Should -BeExactly $script:exampleId
        Should -Invoke Invoke-RepositorySyncProcess -Times 1 -Exactly -ParameterFilter {
            'POST' -in $Arguments -and 'repos/Azure/avm/actions/variables' -in $Arguments
        }
    }

    It 'reports an acknowledged write that never becomes visible without writing again' {
        $script:hiddenWrite = 'TEST_CLIENT_IDS'
        Mock Start-Sleep {}
        { Publish-RepositoryMonorepoTestConfiguration -ModulePath 'tf/ptn/example-repo' -TestSettings $script:settings } |
            Should -Throw '*readback did not confirm*'
        Should -Invoke Invoke-RepositorySyncProcess -Times 1 -Exactly -ParameterFilter { 'PATCH' -in $Arguments }
        Should -Invoke Invoke-RepositorySyncProcess -Times 5 -Exactly -ParameterFilter {
            'GET' -in $Arguments -and 'repos/Azure/avm/actions/variables/TEST_CLIENT_IDS' -in $Arguments
        }
    }

    It 'refreshes both shared variables even when the module map is unchanged' {
        $script:variables.ARM_TENANT_ID = $script:otherId
        $script:variables.TEST_SUBSCRIPTION_IDS = '[]'
        $script:variables.TEST_CLIENT_IDS = '{"tf/ptn/example-repo":"' + $script:exampleId + '"}'
        Publish-RepositoryMonorepoTestConfiguration -ModulePath 'tf/ptn/example-repo' -TestSettings $script:settings
        $script:variables.ARM_TENANT_ID | Should -BeExactly $script:settings.tenantId
        $pool = ConvertFrom-Json -InputObject $script:variables.TEST_SUBSCRIPTION_IDS -NoEnumerate
        $pool | Should -HaveCount 1
        $pool[0].id | Should -BeExactly $script:settings.subscriptions[0].id
        Should -Invoke Invoke-RepositorySyncProcess -Times 2 -Exactly -ParameterFilter { 'PATCH' -in $Arguments }
        Should -Invoke Invoke-RepositorySyncProcess -Times 5 -Exactly -ParameterFilter { 'GET' -in $Arguments }
    }

    It 'does not publish the module map when a shared variable cannot be confirmed' {
        $script:variables.TEST_SUBSCRIPTION_IDS = '[]'
        $script:hiddenWrite = 'TEST_SUBSCRIPTION_IDS'
        Mock Start-Sleep {}
        { Publish-RepositoryMonorepoTestConfiguration -ModulePath 'tf/ptn/example-repo' -TestSettings $script:settings } |
            Should -Throw '*TEST_SUBSCRIPTION_IDS*readback did not confirm*'
        Should -Invoke Invoke-RepositorySyncProcess -Times 0 -Exactly -ParameterFilter {
            'repos/Azure/avm/actions/variables/TEST_CLIENT_IDS' -in $Arguments
        }
    }
}
