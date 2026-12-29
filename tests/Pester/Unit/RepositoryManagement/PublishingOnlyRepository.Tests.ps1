#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    $lib = Join-Path $root 'repository-management' 'repository-sync' 'scripts' 'lib'
    . (Join-Path $lib 'RetryHelpers.ps1')
    . (Join-Path $lib 'ForkApprovalPolicy.ps1')
}

Describe 'Publishing-only repository API settings' {
    BeforeEach {
        $script:repository = 'Azure/terraform-azurerm-avm-ptn-example-repo'
        $script:state = @{
            HasPullRequests = $true
            Secrets = @('ARM_CLIENT_ID', 'ARM_TENANT_ID', 'TEST_SUBSCRIPTION_IDS', 'KEEP_ME')
        }
        Mock Invoke-RepositoryGitHubApi {
            param($Endpoint)
            if ($Endpoint -ceq "repos/$script:repository") {
                return [pscustomobject]@{
                    id = 1234
                    full_name = $script:repository
                    has_pull_requests = $script:state.HasPullRequests
                }
            }
            if ($Endpoint -clike "repos/$script:repository/actions/secrets*") {
                return [pscustomobject]@{
                    total_count = [long]$script:state.Secrets.Count
                    secrets = @($script:state.Secrets | ForEach-Object { [pscustomobject]@{ name = $_ } })
                }
            }
            throw "Unexpected endpoint: $Endpoint"
        }
        Mock Invoke-RepositoryGitHub {
            param($Arguments)
            if ($Arguments -contains 'PATCH') {
                $script:state.HasPullRequests = $false
                return
            }
            if ($Arguments -contains 'DELETE') {
                $name = ($Arguments[-1] -split '/')[-1]
                $script:state.Secrets = @($script:state.Secrets | Where-Object { $_ -cne $name })
                return
            }
            throw "Unexpected arguments: $($Arguments -join ' ')"
        }
        Mock Write-Information {}
    }

    It 'reports the exact publishing-only API drift without writing in plan mode' {
        $result = Set-RepositoryPublishingOnlyApiSettings `
            -Repository $script:repository -ExpectedRepositoryId 1234 -PlanOnly $true -Confirm:$false

        $result.Status | Should -BeExactly 'Planned'
        $result.PreviousHasPullRequests | Should -BeTrue
        $result.RemovedSecrets | Should -Be @(
            'ARM_CLIENT_ID', 'ARM_TENANT_ID', 'TEST_SUBSCRIPTION_IDS'
        )
        $script:state.HasPullRequests | Should -BeTrue
        Should -Invoke Invoke-RepositoryGitHub -Exactly 0
    }

    It 'applies each required change once and is idempotent' {
        $first = Set-RepositoryPublishingOnlyApiSettings `
            -Repository $script:repository -ExpectedRepositoryId 1234 -Confirm:$false
        $second = Set-RepositoryPublishingOnlyApiSettings `
            -Repository $script:repository -ExpectedRepositoryId 1234 -Confirm:$false

        $first.Status | Should -BeExactly 'Updated'
        $second.Status | Should -BeExactly 'Unchanged'
        $script:state.HasPullRequests | Should -BeFalse
        $script:state.Secrets | Should -Be @('KEEP_ME')
        Should -Invoke Invoke-RepositoryGitHub -Exactly 4 -ParameterFilter { $MaxRetries -eq 0 }
        Should -Invoke Invoke-RepositoryGitHub -Exactly 1 -ParameterFilter {
            $Arguments -contains 'PATCH' -and $Arguments -contains 'has_pull_requests=false'
        }
        foreach ($name in @('ARM_CLIENT_ID', 'ARM_TENANT_ID', 'TEST_SUBSCRIPTION_IDS')) {
            Should -Invoke Invoke-RepositoryGitHub -Exactly 1 -ParameterFilter {
                $Arguments -contains 'DELETE' -and $Arguments[-1] -ceq
                    "repos/$script:repository/actions/secrets/$name"
            }
        }
    }

    It 'does not write when another GitHub repository is returned' {
        Mock Invoke-RepositoryGitHubApi {
            [pscustomobject]@{
                id = 5678
                full_name = $script:repository
                has_pull_requests = $true
            }
        }

        { Set-RepositoryPublishingOnlyApiSettings `
                -Repository $script:repository -ExpectedRepositoryId 1234 -Confirm:$false } |
            Should -Throw '*invalid publishing-only repository settings*'
        Should -Invoke Invoke-RepositoryGitHub -Exactly 0
    }
}
