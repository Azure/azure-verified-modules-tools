Describe 'Terraform monorepo test identity publication' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..' '..' '..' '..' 'repository-management' 'repository-sync' 'scripts' 'lib' 'RetryHelpers.ps1')
        . (Join-Path $PSScriptRoot '..' '..' '..' '..' 'repository-management' 'repository-sync' 'scripts' 'lib' 'MonorepoIdentity.ps1')
        $script:exampleId = '00000000-0000-4000-8000-000000000001'
        $script:otherId = '00000000-0000-4000-8000-000000000002'
    }

    BeforeEach {
        $script:previousToken = $env:AVM_MONOREPO_VARIABLE_TOKEN
        $script:previousOffline = $env:AVM_OFFLINE
        $env:AVM_MONOREPO_VARIABLE_TOKEN = 'scoped-app-token'
        $env:AVM_OFFLINE = '0'
        $script:storedJson = '{"tf/res/network/vnet":"' + $script:otherId + '"}'
        $script:publishVisible = $true
        $script:request = $null
        Mock Invoke-RepositorySyncProcess {
            if ('GET' -in $Arguments) {
                if ($null -eq $script:storedJson) {
                    return @{ ExitCode = 1; StdErr = 'gh: Not Found (HTTP 404)' }
                }
                return @{ ExitCode = 0; StdOut = (@{ name = 'TEST_CLIENT_IDS'; value = $script:storedJson } | ConvertTo-Json -Compress) }
            }
            $script:request = Get-Content -LiteralPath $Arguments[-1] -Raw | ConvertFrom-Json -AsHashtable
            if ($script:publishVisible) { $script:storedJson = $script:request.value }
            return @{ ExitCode = 0 }
        }
    }

    AfterEach {
        $env:AVM_MONOREPO_VARIABLE_TOKEN = $script:previousToken
        $env:AVM_OFFLINE = $script:previousOffline
    }

    It 'patches the scoped variable while preserving existing entries' {
        Publish-RepositoryMonorepoClientId -ModulePath 'tf/ptn/example-repo' -ClientId $script:exampleId
        $script:request.name | Should -BeExactly 'TEST_CLIENT_IDS'
        $mapping = $script:request.value | ConvertFrom-Json -AsHashtable
        $mapping['tf/res/network/vnet'] | Should -BeExactly $script:otherId
        $mapping['tf/ptn/example-repo'] | Should -BeExactly $script:exampleId
        Should -Invoke Invoke-RepositorySyncProcess -Times 1 -Exactly -ParameterFilter {
            'PATCH' -in $Arguments -and 'repos/Azure/avm/actions/variables/TEST_CLIENT_IDS' -in $Arguments -and
                $EnvVars.GH_TOKEN -ceq 'scoped-app-token'
        }
        Publish-RepositoryMonorepoClientId -ModulePath 'tf/ptn/example-repo' -ClientId $script:exampleId
        Should -Invoke Invoke-RepositorySyncProcess -Times 1 -Exactly -ParameterFilter { 'PATCH' -in $Arguments }
        Should -Invoke Invoke-RepositorySyncProcess -Times 3 -Exactly -ParameterFilter { 'GET' -in $Arguments }
    }

    It 'never overwrites a malformed published map' {
        $script:storedJson = '{"tf/ptn/example-repo":"not-a-guid"}'
        { Publish-RepositoryMonorepoClientId -ModulePath 'tf/ptn/example-repo' -ClientId $script:exampleId } |
            Should -Throw '*nonempty client GUIDs*'
        Should -Invoke Invoke-RepositorySyncProcess -Times 0 -Exactly -ParameterFilter { 'PATCH' -in $Arguments }
    }

    It 'creates the first entry only when the variable is absent' {
        $script:storedJson = $null
        Publish-RepositoryMonorepoClientId -ModulePath 'tf/ptn/example-repo' -ClientId $script:exampleId
        ($script:request.value | ConvertFrom-Json -AsHashtable)['tf/ptn/example-repo'] |
            Should -BeExactly $script:exampleId
        Should -Invoke Invoke-RepositorySyncProcess -Times 1 -Exactly -ParameterFilter {
            'POST' -in $Arguments -and 'repos/Azure/avm/actions/variables' -in $Arguments
        }

        It 'reports an acknowledged write that never becomes visible without writing again' {
            $script:publishVisible = $false
            Mock Start-Sleep {}
            { Publish-RepositoryMonorepoClientId -ModulePath 'tf/ptn/example-repo' -ClientId $script:exampleId } |
                Should -Throw '*readback did not confirm*'
            Should -Invoke Invoke-RepositorySyncProcess -Times 1 -Exactly -ParameterFilter { 'PATCH' -in $Arguments }
            Should -Invoke Invoke-RepositorySyncProcess -Times 5 -Exactly -ParameterFilter { 'GET' -in $Arguments }
        }
    }
}
