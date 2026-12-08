#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $script:moduleRoot = Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..' '..' 'src' 'Avm.Authoring')
    Import-Module (Join-Path $script:moduleRoot 'Avm.Authoring.psd1') -Force

    $script:locationIneligibleOutput = @(
        'Error: creating Virtual Network (Subscription: "00000000-0000-0000-0000-000000000000"'
        'Resource Group Name: "rg-ewz0"'
        'Virtual Network Name: "example"): performing CreateOrUpdate: unexpected status 403 (403 Forbidden) with error: RequestDisallowedByAzure: Resource ''example'' was disallowed by Azure: The selected region is currently not accepting new customers: https://aka.ms/locationineligible.'
    ) -join "`n"
    $script:sqlQuotaOutput = 'ProvisioningDisabled: The deployment request failed because it would bring the total number of vCores to 4, which exceeds the limit of 0 allowed for the requested hardware family in your subscription. Please submit a support request to extend the quota using the Azure portal: aka.ms/sql-mi-obtain-larger-quota'
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-AvmTerraformTestE2e' {
    BeforeEach {
        InModuleScope Avm.Authoring {
            Mock Get-AvmTerraformAuthenticationEnvironment { @{} + $Environment }
        }
        $script:moduleDir = Join-Path $TestDrive ("tf-e2e-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:moduleDir -Force | Out-Null

        $script:context = [pscustomobject][ordered]@{
            Kind      = 'terraform-module-repo'
            Root      = $script:moduleDir
            Ecosystem = 'terraform'
            Source    = 'path-heuristic'
        }
    }

    It 'rejects a non-terraform context' {
        $bicepCtx = [pscustomobject][ordered]@{
            Kind = 'bicep-module'; Root = $TestDrive; Ecosystem = 'bicep'; Source = 'path-heuristic'
        }
        {
            InModuleScope 'Avm.Authoring' -Parameters @{ C = $bicepCtx } {
                param($C)
                Invoke-AvmTerraformTestE2e -Context $C
            }
        } | Should -Throw -ExceptionType ([System.ArgumentException])
    }

    It 'reports missing authentication before Terraform and still runs the post hook' {
        $example = Join-Path $script:moduleDir 'examples' 'default'
        $null = New-Item -ItemType Directory -Path $example -Force
        Set-Content -LiteralPath (Join-Path $example 'main.tf') -Value 'terraform {}'
        InModuleScope Avm.Authoring -Parameters @{ C = $script:context } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = 'terraform'; Version = 'test'; Path = 'never-executed'; Source = 'cache' }
            }
            Mock Invoke-AvmE2eHook {
                if ($HookPath -like '*pre.ps1') {
                    Set-Content -LiteralPath (Join-Path $WorkingDirectory '.env') -Value 'ARM_USE_CLI=false'
                }
            }
            Mock Get-AvmTerraformAuthenticationEnvironment {
                $Environment.ARM_USE_CLI | Should -Be 'false'
                throw [AvmConfigurationException]::new('Terraform Azure authentication is not configured.')
            }
            Mock Invoke-AvmProcess { throw 'Terraform must not run' }

            $result = Invoke-AvmTerraformTestE2e -Context $C
            $result.Status | Should -Be 'fail'
            $result.Issues | Should -HaveCount 1
            $result.Issues[0].Message | Should -Match 'Terraform Azure authentication'
            Should -Invoke Get-AvmTerraformAuthenticationEnvironment -Exactly 1
            Should -Invoke Invoke-AvmProcess -Exactly 0
            Should -Invoke Invoke-AvmE2eHook -Exactly 1 -ParameterFilter { $HookPath -like '*post.ps1' }
        }
    }

    It 'F40: reports skipped, not pass, and never shells out when there are no runnable examples' {
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform'
                }
            }
            Mock Invoke-AvmProcess { throw 'should not shell out' }
            Invoke-AvmTerraformTestE2e -Context $C
        }
        $result.Status         | Should -Be 'skipped'
        $result.FilesProcessed | Should -Be 0
        $result.Issues         | Should -BeNullOrEmpty

        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmProcess -Times 0 -Exactly
        }
    }

    It 'runs init/apply/plan/destroy for one example and returns pass with the expected argv' {
        New-Item -ItemType Directory -Path (Join-Path $script:moduleDir 'examples' 'default') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'main.tf') -Value '# example' -Encoding utf8
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform'
                }
            }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Invoke-AvmTerraformTestE2e -Context $C
        }
        $result.Status         | Should -Be 'pass'
        $result.Engine         | Should -Be 'terraform'
        $result.Tool           | Should -Be 'terraform/test'
        $result.ToolPath       | Should -Be '/fake/terraform'
        $result.ToolSource     | Should -Be 'cache'
        $result.FilesProcessed | Should -Be 1
        $result.Issues         | Should -BeNullOrEmpty

        InModuleScope 'Avm.Authoring' {
            # Real backend init: -input=false but NOT -backend=false.
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -eq 'init' -and ($ArgumentList -contains '-input=false') -and
                ($ArgumentList -contains '-upgrade') -and
                (-not ($ArgumentList -contains '-backend=false')) -and $StreamOutput
            }
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -eq 'apply' -and ($ArgumentList -contains '-auto-approve') -and $StreamOutput
            }
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -eq 'plan' -and ($ArgumentList -contains '-detailed-exitcode') -and $StreamOutput
            }
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -eq 'destroy' -and ($ArgumentList -contains '-auto-approve') -and $StreamOutput
            }
        }
    }

    It 'tags state resource groups and destroys only during explicit cancellation cleanup' {
        $example = Join-Path $script:moduleDir 'examples' 'default'
        $null = New-Item -ItemType Directory -Path (Join-Path $example '.terraform') -Force
        Set-Content -LiteralPath (Join-Path $example 'main.tf') -Value '# example' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $example 'terraform.tfstate') -Value '{}' -Encoding utf8
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            $script:tagCalls = [Collections.Generic.List[object]]::new()
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform'
                }
            }
            Mock Resolve-AvmAzureCli {
                [pscustomobject]@{ Path = '/fake/az'; ArgumentPrefix = @(); EnvVars = @{} }
            }
            Mock Invoke-AvmE2eHook {}
            Mock Invoke-AvmProcess {
                if ($FilePath -eq '/fake/az') {
                    $script:tagCalls.Add(@($ArgumentList))
                    return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
                }
                if ($ArgumentList[0] -ceq 'show') {
                    return [pscustomobject]@{
                        ExitCode = 0; StdErr = ''
                        StdOut = ConvertTo-Json -Depth 20 -Compress -InputObject @{
                            values = @{
                                root_module = @{
                                    resources = @(@{
                                            mode = 'managed'; type = 'azurerm_resource_group'
                                            values = @{ id = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/azurerm-group' }
                                        })
                                    child_modules = @(@{
                                            resources = @(@{
                                                    mode = 'managed'; type = 'azapi_resource'
                                                    values = @{
                                                        type = 'Microsoft.Resources/resourceGroups@2024-03-01'
                                                        id = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/azapi-group'
                                                    }
                                                })
                                        })
                                }
                            }
                        }
                    }
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            $previousModulePath = $env:AVM_TEST_MODULE_PATH
            $env:AVM_TEST_MODULE_PATH = 'test'
            try {
                $cleanup = Invoke-AvmTerraformTestE2e -Context $C -Example default -Phase Cleanup
            }
            finally {
                $env:AVM_TEST_MODULE_PATH = $previousModulePath
            }
            $cleanup.Status | Should -BeExactly 'pass'
            $script:tagCalls | Should -HaveCount 2
            foreach ($arguments in $script:tagCalls) {
                $arguments | Should -Contain '--operation'
                $arguments | Should -Contain 'Merge'
                $arguments | Should -Contain 'avm-module=test'
                $arguments | Should -Contain 'avm-test=default'
                ($arguments | Where-Object { $_ -like 'avm-created=*' }) | Should -HaveCount 1
            }
            $cleanup
        }
        $result.Status | Should -BeExactly 'pass'
        InModuleScope Avm.Authoring {
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter { $ArgumentList[0] -eq 'destroy' }
            Should -Invoke Invoke-AvmProcess -Exactly 0 -ParameterFilter { $ArgumentList[0] -in @('init', 'apply', 'plan') }
            Should -Invoke Invoke-AvmE2eHook -Exactly 0
        }
    }

    It 'still destroys after a resource-group tag write fails and reports the incomplete lineage' {
        $example = Join-Path $script:moduleDir 'examples' 'default'
        $null = New-Item -ItemType Directory -Path $example -Force
        Set-Content -LiteralPath (Join-Path $example 'main.tf') -Value '# example' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $example 'terraform.tfstate') -Value '{}' -Encoding utf8
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = 'terraform'; Version = 'test'; Source = 'cache'; Path = '/fake/terraform' }
            }
            Mock Resolve-AvmAzureCli {
                [pscustomobject]@{ Path = '/fake/az'; ArgumentPrefix = @(); EnvVars = @{} }
            }
            Mock Invoke-AvmE2eHook {}
            Mock Invoke-AvmProcess {
                if ($FilePath -eq '/fake/az') { throw [IO.IOException]::new('Tag write failed.') }
                if ($ArgumentList[0] -ceq 'show') {
                    return [pscustomobject]@{
                        ExitCode = 0; StdErr = ''
                        StdOut = ConvertTo-Json -Depth 10 -Compress -InputObject @{
                            values = @{ root_module = @{ resources = @(@{
                                mode = 'managed'; type = 'azurerm_resource_group'
                                values = @{ id = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/fixture' }
                            }) } }
                        }
                    }
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformTestE2e -Context $C -Example default -Phase Cleanup
        }
        $result.Status | Should -BeExactly 'pass'
        $result.Issues | Should -HaveCount 1
        $result.Issues[0].Severity | Should -BeExactly 'warning'
        $result.Issues[0].Message | Should -Match 'origin tagging was incomplete'
        InModuleScope Avm.Authoring {
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter { $ArgumentList[0] -eq 'destroy' }
        }
    }

    It 'skips example directories carrying a .e2eignore marker' {
        New-Item -ItemType Directory -Path (Join-Path $script:moduleDir 'examples' 'keep') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'keep' 'main.tf') -Value '# keep' -Encoding utf8
        New-Item -ItemType Directory -Path (Join-Path $script:moduleDir 'examples' 'skip') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'skip' 'main.tf') -Value '# skip' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'skip' '.e2eignore') -Value '' -Encoding utf8
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform'
                }
            }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Invoke-AvmTerraformTestE2e -Context $C
        }
        $result.Status         | Should -Be 'pass'
        $result.FilesProcessed | Should -Be 1

        InModuleScope 'Avm.Authoring' {
            # Exactly one example processed => one init.
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter { $ArgumentList[0] -eq 'init' }
        }
    }

    It 'ignores generated telemetry updates in the second plan and still checks other changes' {
        New-Item -ItemType Directory -Path (Join-Path $script:moduleDir 'examples' 'default') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'main.tf') -Value '# example' -Encoding utf8
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform'
                }
            }
            Mock Invoke-AvmProcess {
                param($FilePath, $ArgumentList)
                if ($ArgumentList[0] -eq 'plan') {
                    return [pscustomobject]@{ ExitCode = 2; StdOut = ''; StdErr = '' }
                }
                if ($ArgumentList[0] -eq 'show') {
                    $json = @{
                        resource_changes = @(
                            @{
                                address = 'module.child.azapi_resource.telemetry[0]'
                                change = @{ actions = @('update') }
                            }
                            @{
                                address = 'module.child.terraform_data.telemetry[0]'
                                change = @{ actions = @('no-op') }
                            }
                        )
                        output_changes = @{}
                    } | ConvertTo-Json -Depth 10 -Compress
                    return [pscustomobject]@{ ExitCode = 0; StdOut = $json; StdErr = '' }
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformTestE2e -Context $C
        }
        $result.Status         | Should -Be 'pass'
        $result.Issues         | Should -BeNullOrEmpty

        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -eq 'show' -and $ArgumentList[1] -eq '-json'
            }
        }
    }

    It 'records an idempotency failure for non-telemetry changes and still destroys' {
        New-Item -ItemType Directory -Path (Join-Path $script:moduleDir 'examples' 'default') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'main.tf') -Value '# example' -Encoding utf8
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform'
                }
            }
            Mock Invoke-AvmProcess {
                param($FilePath, $ArgumentList)
                if ($ArgumentList[0] -eq 'plan') { return [pscustomobject]@{ ExitCode = 2; StdOut = ''; StdErr = '' } }
                if ($ArgumentList[0] -eq 'show') {
                    $json = @{
                        resource_changes = @(
                            @{
                                address = 'azurerm_resource_group.example'
                                change = @{ actions = @('update') }
                            }
                        )
                        output_changes = @{}
                    } | ConvertTo-Json -Depth 10 -Compress
                    return [pscustomobject]@{ ExitCode = 0; StdOut = $json; StdErr = '' }
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformTestE2e -Context $C
        }
        $result.Status            | Should -Be 'fail'
        $result.FilesProcessed    | Should -Be 1
        $result.Issues.Count      | Should -Be 1
        $result.Issues[0].File    | Should -Be 'examples/default'
        $result.Issues[0].Message | Should -Match 'idempotency'

        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter { $ArgumentList[0] -eq 'destroy' }
        }
    }

    It 'skips the idempotency plan when apply fails but still destroys' {
        New-Item -ItemType Directory -Path (Join-Path $script:moduleDir 'examples' 'default') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'main.tf') -Value '# example' -Encoding utf8
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform'
                }
            }
            Mock Invoke-AvmProcess {
                param($FilePath, $ArgumentList)
                if ($ArgumentList[0] -eq 'apply') { return [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'apply boom' } }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformTestE2e -Context $C
        }
        $result.Status            | Should -Be 'fail'
        $result.Issues.Count      | Should -Be 1
        $result.Issues[0].Message | Should -Match 'apply'

        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmProcess -Times 0 -Exactly -ParameterFilter { $ArgumentList[0] -eq 'plan' }
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter { $ArgumentList[0] -eq 'destroy' }
        }
    }

    It 'records an init failure and runs nothing else for that example' {
        New-Item -ItemType Directory -Path (Join-Path $script:moduleDir 'examples' 'default') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'main.tf') -Value '# example' -Encoding utf8
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform'
                }
            }
            Mock Invoke-AvmProcess {
                param($FilePath, $ArgumentList)
                if ($ArgumentList[0] -eq 'init') { return [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'init boom' } }
                throw "should not run $($ArgumentList[0]) after a failed init"
            }
            Invoke-AvmTerraformTestE2e -Context $C
        }
        $result.Status            | Should -Be 'fail'
        $result.Issues.Count      | Should -Be 1
        $result.Issues[0].Message | Should -Match 'init'

        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmProcess -Times 0 -Exactly -ParameterFilter { $ArgumentList[0] -eq 'apply' }
            Should -Invoke Invoke-AvmProcess -Times 0 -Exactly -ParameterFilter { $ArgumentList[0] -eq 'destroy' }
        }
    }

    It 'marks Status=fail when destroy fails' {
        New-Item -ItemType Directory -Path (Join-Path $script:moduleDir 'examples' 'default') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'main.tf') -Value '# example' -Encoding utf8
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform'
                }
            }
            Mock Invoke-AvmProcess {
                param($FilePath, $ArgumentList)
                if ($ArgumentList[0] -eq 'destroy') { return [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'destroy boom' } }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformTestE2e -Context $C
        }
        $result.Status            | Should -Be 'fail'
        $result.Issues.Count      | Should -Be 1
        $result.Issues[0].Message | Should -Match 'destroy'
    }

    It 'runs the pre.ps1 hook before terraform and the post.ps1 hook after' {
        New-Item -ItemType Directory -Path (Join-Path $script:moduleDir 'examples' 'default') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'main.tf') -Value '# example' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'pre.ps1') -Value 'exit 0' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'post.ps1') -Value 'exit 0' -Encoding utf8
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform'
                }
            }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Invoke-AvmTerraformTestE2e -Context $C
        }
        $result.Status         | Should -Be 'pass'
        $result.FilesProcessed | Should -Be 1
        $result.Issues         | Should -BeNullOrEmpty

        InModuleScope 'Avm.Authoring' {
            # Hooks run as 'pwsh ... -File <hook>' subprocesses, one each.
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                ($ArgumentList -contains '-File') -and (($ArgumentList -join ' ') -like '*pre.ps1')
            }
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                ($ArgumentList -contains '-File') -and (($ArgumentList -join ' ') -like '*post.ps1')
            }
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter { $ArgumentList[0] -eq 'init' }
        }
    }

    It 'still runs the post.ps1 hook after a terraform init failure' {
        New-Item -ItemType Directory -Path (Join-Path $script:moduleDir 'examples' 'default') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'main.tf') -Value '# example' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'post.ps1') -Value 'exit 0' -Encoding utf8
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform'
                }
            }
            Mock Invoke-AvmProcess {
                param($FilePath, $ArgumentList)
                if ($ArgumentList[0] -eq 'init') { return [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'init boom' } }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformTestE2e -Context $C
        }
        $result.Status            | Should -Be 'fail'
        $result.Issues.Count      | Should -Be 1
        $result.Issues[0].Message | Should -Match 'init'

        InModuleScope 'Avm.Authoring' {
            # post.ps1 always runs, even though init failed.
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                ($ArgumentList -contains '-File') -and (($ArgumentList -join ' ') -like '*post.ps1')
            }
            Should -Invoke Invoke-AvmProcess -Times 0 -Exactly -ParameterFilter { $ArgumentList[0] -eq 'apply' }
        }
    }

    It 'skips terraform when the pre.ps1 hook fails but still runs post.ps1' {
        New-Item -ItemType Directory -Path (Join-Path $script:moduleDir 'examples' 'default') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'main.tf') -Value '# example' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'pre.ps1') -Value 'exit 3' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'post.ps1') -Value 'exit 0' -Encoding utf8
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform'
                }
            }
            Mock Invoke-AvmProcess {
                param($FilePath, $ArgumentList)
                if (($ArgumentList -join ' ') -like '*pre.ps1')  { return [pscustomobject]@{ ExitCode = 3; StdOut = ''; StdErr = 'pre boom' } }
                if (($ArgumentList -join ' ') -like '*post.ps1') { return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
                throw "terraform must not run after a failed pre-hook: $($ArgumentList[0])"
            }
            Invoke-AvmTerraformTestE2e -Context $C
        }
        $result.Status            | Should -Be 'fail'
        $result.Issues.Count      | Should -Be 1
        $result.Issues[0].File    | Should -Be 'examples/default/pre.ps1'
        $result.Issues[0].Message | Should -Match 'pre\.ps1 hook failed'

        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmProcess -Times 0 -Exactly -ParameterFilter { $ArgumentList[0] -eq 'init' }
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                ($ArgumentList -contains '-File') -and (($ArgumentList -join ' ') -like '*post.ps1')
            }
        }
    }

    It 'records an Issue when the post.ps1 hook exits non-zero' {
        New-Item -ItemType Directory -Path (Join-Path $script:moduleDir 'examples' 'default') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'main.tf') -Value '# example' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'post.ps1') -Value 'exit 4' -Encoding utf8
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform'
                }
            }
            Mock Invoke-AvmProcess {
                param($FilePath, $ArgumentList)
                if (($ArgumentList -join ' ') -like '*post.ps1') { return [pscustomobject]@{ ExitCode = 4; StdOut = ''; StdErr = 'post boom' } }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformTestE2e -Context $C
        }
        $result.Status            | Should -Be 'fail'
        $result.Issues.Count      | Should -Be 1
        $result.Issues[0].File    | Should -Be 'examples/default/post.ps1'
        $result.Issues[0].Message | Should -Match 'post\.ps1 hook failed'
    }

    It 'throws a configuration error when a shell hook is present' {
        New-Item -ItemType Directory -Path (Join-Path $script:moduleDir 'examples' 'default') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'main.tf') -Value '# example' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'pre.sh') -Value 'echo hi' -Encoding utf8
        $ctx = $script:context
        InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform'
                }
            }
            Mock Invoke-AvmProcess { throw 'should not shell out when a .sh hook is rejected' }
            { Invoke-AvmTerraformTestE2e -Context $C } |
                Should -Throw -ExceptionType ([AvmConfigurationException]) -ExpectedMessage '*Refactor*'
            Should -Invoke Invoke-AvmProcess -Times 0 -Exactly
        }
    }

    It 'rejects a shell hook that has a PowerShell counterpart' {
        New-Item -ItemType Directory -Path (Join-Path $script:moduleDir 'examples' 'default') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'main.tf') -Value '# example' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'pre.sh') -Value 'echo hi' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'pre.ps1') -Value 'exit 0' -Encoding utf8
        $ctx = $script:context
        InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform'
                }
            }
            Mock Invoke-AvmProcess { throw 'should not shell out when a .sh hook is rejected' }
            { Invoke-AvmTerraformTestE2e -Context $C } |
                Should -Throw -ExceptionType ([AvmConfigurationException]) -ExpectedMessage '*pre.sh*'
            Should -Invoke Invoke-AvmProcess -Times 0 -Exactly
        }
    }

    It 'parses a .env file and passes its values to every terraform step via -EnvVars' {
        New-Item -ItemType Directory -Path (Join-Path $script:moduleDir 'examples' 'default') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'main.tf') -Value '# example' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' '.env') -Value @(
            '# secrets written by pre.ps1'
            'ARM_SUBSCRIPTION_ID=00000000-0000-0000-0000-000000000000'
            'export TF_VAR_name="quoted value"'
        ) -Encoding utf8
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform'
                }
            }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Invoke-AvmTerraformTestE2e -Context $C
        }
        $result.Status | Should -Be 'pass'

        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -eq 'init' -and
                $EnvVars['ARM_SUBSCRIPTION_ID'] -eq '00000000-0000-0000-0000-000000000000' -and
                $EnvVars['TF_VAR_name'] -eq 'quoted value'
            }
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -eq 'apply' -and
                $EnvVars['ARM_SUBSCRIPTION_ID'] -eq '00000000-0000-0000-0000-000000000000' -and
                $EnvVars['TF_VAR_name'] -eq 'quoted value'
            }
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -eq 'plan' -and
                $EnvVars['ARM_SUBSCRIPTION_ID'] -eq '00000000-0000-0000-0000-000000000000' -and
                $EnvVars['TF_VAR_name'] -eq 'quoted value'
            }
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -eq 'destroy' -and
                $EnvVars['ARM_SUBSCRIPTION_ID'] -eq '00000000-0000-0000-0000-000000000000' -and
                $EnvVars['TF_VAR_name'] -eq 'quoted value'
            }
        }
    }

    It 'retries a transient capacity failure, destroying first, and reports it as a warning' {
        New-Item -ItemType Directory -Path (Join-Path $script:moduleDir 'examples' 'default') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'main.tf') -Value '# example' -Encoding utf8
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx; S = @{ Apply = 0 } } {
            param($C, $S)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform'
                }
            }
            Mock Invoke-AvmProcess {
                param($FilePath, $ArgumentList)
                if ($ArgumentList[0] -eq 'apply') {
                    $S.Apply++
                    if ($S.Apply -eq 1) {
                        return [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'Error: creating VM: SkuNotAvailable' }
                    }
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformTestE2e -Context $C
        }
        $result.Status             | Should -Be 'pass'
        $result.Issues.Count       | Should -Be 1
        $result.Issues[0].Severity | Should -Be 'warning'
        $result.Issues[0].Message  | Should -Match 'transient capacity error'
        $result.Issues[0].Message  | Should -Match 'retrying \(1 of 2\)'

        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmProcess -Exactly 2 -ParameterFilter { $ArgumentList[0] -eq 'apply' }
            # one destroy to clear the failed attempt, one to tear the example down.
            Should -Invoke Invoke-AvmProcess -Exactly 2 -ParameterFilter { $ArgumentList[0] -eq 'destroy' }
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter { $ArgumentList[0] -eq 'plan' }
        }
    }

    It 'destroys and re-applies an example after Azure rejects the selected region' {
        New-Item -ItemType Directory -Path (Join-Path $script:moduleDir 'examples' 'default') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'main.tf') -Value '# example' -Encoding utf8
        $ctx = $script:context
        $state = @{ Apply = 0; Labels = [System.Collections.Generic.List[string]]::new() }
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx; S = $state; Failure = $script:locationIneligibleOutput } {
            param($C, $S, $Failure)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform'
                }
            }
            Mock Invoke-AvmProcess {
                param($FilePath, $ArgumentList, $Label)
                $S.Labels.Add($Label)
                if ($ArgumentList[0] -eq 'apply') {
                    $S.Apply++
                    if ($S.Apply -eq 1) {
                        return [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = $Failure }
                    }
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformTestE2e -Context $C
        }
        $result.Status             | Should -Be 'pass'
        $result.Issues.Count       | Should -Be 1
        $result.Issues[0].Severity | Should -Be 'warning'
        $result.Issues[0].Message  | Should -Match 'retrying \(1 of 2\)'
        ($state.Labels -join ',') | Should -Be (@(
                'examples/default: terraform init'
                'examples/default: terraform apply'
                'examples/default: terraform destroy (retry 1)'
                'examples/default: terraform apply'
                'examples/default: terraform plan (idempotency)'
                'examples/default: terraform destroy'
            ) -join ',')
    }

    It 'destroys and re-applies an example after a SQL Managed Instance quota failure' {
        New-Item -ItemType Directory -Path (Join-Path $script:moduleDir 'examples' 'default') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'main.tf') -Value '# example' -Encoding utf8
        $state = @{ Apply = 0; Labels = [System.Collections.Generic.List[string]]::new() }
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $script:context; S = $state; Failure = $script:sqlQuotaOutput } {
            param($C, $S, $Failure)
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = 'terraform'; Version = 'test'; Source = 'cache'; Path = '/fake/terraform' }
            }
            Mock Invoke-AvmProcess {
                param($ArgumentList, $Label)
                $S.Labels.Add($Label)
                if ($ArgumentList[0] -eq 'apply' -and ++$S.Apply -eq 1) {
                    return [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = $Failure }
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformTestE2e -Context $C
        }
        $result.Status | Should -Be 'pass'
        $result.Issues | Should -HaveCount 1
        $result.Issues[0].Severity | Should -Be 'warning'
        ($state.Labels -join ',') | Should -Be (@(
                'examples/default: terraform init'
                'examples/default: terraform apply'
                'examples/default: terraform destroy (retry 1)'
                'examples/default: terraform apply'
                'examples/default: terraform plan (idempotency)'
                'examples/default: terraform destroy'
            ) -join ',')
    }

    It 'retries an in-place rule without destroying between applies' {
        New-Item -ItemType Directory -Path (Join-Path $script:moduleDir 'examples' 'default') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'main.tf') -Value '# example' -Encoding utf8
        $state = @{ Apply = 0; Labels = [System.Collections.Generic.List[string]]::new() }
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $script:context; S = $state } {
            param($C, $S)
            Mock Get-AvmTerraformRetryPolicy {
                @{ fresh = @(); inPlace = @(@{ id = 'test'; integration = $false; anyOf = @('temporary test failure') }) }
            }
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = 'terraform'; Version = 'test'; Source = 'cache'; Path = '/fake/terraform' }
            }
            Mock Invoke-AvmProcess {
                param($ArgumentList, $Label)
                $S.Labels.Add($Label)
                if ($ArgumentList[0] -eq 'apply' -and ++$S.Apply -eq 1) {
                    return [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'temporary test failure' }
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Get-AvmTerraformRetryMode -Output 'temporary test failure' -BuiltInOnly | Should -BeNullOrEmpty
            Invoke-AvmTerraformTestE2e -Context $C
        }
        $result.Status | Should -Be 'pass'
        $result.Issues | Should -HaveCount 1
        $result.Issues[0].Message | Should -Match 'retrying in place'
        ($state.Labels -join ',') | Should -Be (@(
                'examples/default: terraform init'
                'examples/default: terraform apply'
                'examples/default: terraform apply'
                'examples/default: terraform plan (idempotency)'
                'examples/default: terraform destroy'
            ) -join ',')
    }

    It 'still performs final cleanup after in-place retries are exhausted' {
        New-Item -ItemType Directory -Path (Join-Path $script:moduleDir 'examples' 'default') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'main.tf') -Value '# example' -Encoding utf8
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $script:context } {
            param($C)
            Mock Get-AvmTerraformRetryPolicy {
                @{ fresh = @(); inPlace = @(@{ id = 'test'; integration = $false; anyOf = @('temporary test failure') }) }
            }
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = 'terraform'; Version = 'test'; Source = 'cache'; Path = '/fake/terraform' }
            }
            Mock Invoke-AvmProcess {
                param($ArgumentList)
                if ($ArgumentList[0] -eq 'apply') {
                    return [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'temporary test failure' }
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            $result = Invoke-AvmTerraformTestE2e -Context $C -MaxRetry 1
            Should -Invoke Invoke-AvmProcess -Exactly 2 -ParameterFilter { $ArgumentList[0] -eq 'apply' }
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter { $ArgumentList[0] -eq 'destroy' }
            Should -Invoke Invoke-AvmProcess -Exactly 0 -ParameterFilter { $ArgumentList[0] -eq 'plan' }
            $result
        }
        $result.Status | Should -Be 'fail'
        ($result.Issues | Where-Object Severity -eq 'error').Message | Should -Match 'after 1 retries'
    }

    It 'does not retry an apply failure that is not a transient capacity error' {
        New-Item -ItemType Directory -Path (Join-Path $script:moduleDir 'examples' 'default') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'main.tf') -Value '# example' -Encoding utf8
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform'
                }
            }
            Mock Invoke-AvmProcess {
                param($FilePath, $ArgumentList)
                if ($ArgumentList[0] -eq 'apply') {
                    return [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'Error: OperationNotAllowed: cannot delete resource while nested resources exist' }
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformTestE2e -Context $C
        }
        $result.Status             | Should -Be 'fail'
        $result.Issues.Count       | Should -Be 1
        $result.Issues[0].Severity | Should -Be 'error'
        $result.Issues[0].Message  | Should -Not -Match 'after \d+ retries'

        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter { $ArgumentList[0] -eq 'apply' }
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter { $ArgumentList[0] -eq 'destroy' }
        }
    }

    It 'does not combine request and quota from separate Terraform output streams' {
        New-Item -ItemType Directory -Path (Join-Path $script:moduleDir 'examples' 'default') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'main.tf') -Value '# example' -Encoding utf8
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $script:context } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = 'terraform'; Version = 'test'; Source = 'cache'; Path = '/fake/terraform' }
            }
            Mock Invoke-AvmProcess {
                param($ArgumentList)
                if ($ArgumentList[0] -eq 'apply') {
                    return [pscustomobject]@{ ExitCode = 1; StdOut = 'The request failed.'; StdErr = 'Error: quota unavailable.' }
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            $result = Invoke-AvmTerraformTestE2e -Context $C
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter { $ArgumentList[0] -eq 'apply' }
            $result
        }
        $result.Status | Should -Be 'fail'
        $result.Issues | Should -HaveCount 1
        $result.Issues[0].Severity | Should -Be 'error'
    }

    It 'fails after the retry budget is exhausted' {
        New-Item -ItemType Directory -Path (Join-Path $script:moduleDir 'examples' 'default') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'main.tf') -Value '# example' -Encoding utf8
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform'
                }
            }
            Mock Invoke-AvmProcess {
                param($FilePath, $ArgumentList)
                if ($ArgumentList[0] -eq 'apply') {
                    return [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'Error: AllocationFailed' }
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformTestE2e -Context $C
        }
        $result.Status       | Should -Be 'fail'
        $result.Issues.Count | Should -Be 3
        ($result.Issues | Where-Object { $_.Severity -eq 'warning' }).Count | Should -Be 2
        ($result.Issues | Where-Object { $_.Severity -eq 'error' }).Message | Should -Match 'after 2 retries'

        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmProcess -Exactly 3 -ParameterFilter { $ArgumentList[0] -eq 'apply' }
            Should -Invoke Invoke-AvmProcess -Times 0 -Exactly -ParameterFilter { $ArgumentList[0] -eq 'plan' }
        }
    }

    It 'aborts the retry rather than redeploying when the retry destroy fails' {
        New-Item -ItemType Directory -Path (Join-Path $script:moduleDir 'examples' 'default') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'main.tf') -Value '# example' -Encoding utf8
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform'
                }
            }
            Mock Invoke-AvmProcess {
                param($FilePath, $ArgumentList)
                if ($ArgumentList[0] -eq 'apply') {
                    return [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'Error: Capacity Restrictions' }
                }
                if ($ArgumentList[0] -eq 'destroy') {
                    return [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'destroy boom' }
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformTestE2e -Context $C
        }
        $result.Status | Should -Be 'fail'
        ($result.Issues | Where-Object { $_.Message -match 'refusing to redeploy over partial state' }).Count | Should -Be 1

        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter { $ArgumentList[0] -eq 'apply' }
        }
    }

    It 'skips retries entirely when MaxRetry is 0' {
        New-Item -ItemType Directory -Path (Join-Path $script:moduleDir 'examples' 'default') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'default' 'main.tf') -Value '# example' -Encoding utf8
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform'
                }
            }
            Mock Invoke-AvmProcess {
                param($FilePath, $ArgumentList)
                if ($ArgumentList[0] -eq 'apply') {
                    return [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'Error: SkuNotAvailable' }
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformTestE2e -Context $C -MaxRetry 0
        }
        $result.Status       | Should -Be 'fail'
        $result.Issues.Count | Should -Be 1

        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter { $ArgumentList[0] -eq 'apply' }
        }
    }
}

Describe 'Test-AvmTerraformTransientError' {
    It 'rejects an invalid packaged retry policy' {
        InModuleScope 'Avm.Authoring' {
            Remove-Variable -Name AvmTerraformRetryPolicy -Scope Script -ErrorAction Ignore
            Mock Test-Json { $false }
            { Get-AvmTerraformRetryPolicy } | Should -Throw '*Terraform retry policy is invalid*'
        }
    }

    It 'requires both criteria in each all-match policy' -ForEach @(
        @{ Id = 'location-ineligible' }
        @{ Id = 'quota-request' }
    ) {
        $root = Join-Path $script:moduleRoot 'Resources' 'terraform'
        $policy = Get-Content -LiteralPath (Join-Path $root 'retry-policy.json') -Raw | ConvertFrom-Json -AsHashtable
        $rule = $policy['fresh'] | Where-Object { $_['id'] -eq $Id }
        $rule['allOf'] = @($rule['allOf'][0])
        $json = ConvertTo-Json -InputObject $policy -Depth 10
        $schema = Get-Content -LiteralPath (Join-Path $root 'retry-policy.schema.json') -Raw
        Test-Json -Json $json -Schema $schema -ErrorAction SilentlyContinue | Should -BeFalse
    }

    It 'allows in-place rules only outside integration retries' -ForEach @(
        @{ Integration = $false; Expected = $true }
        @{ Integration = $true; Expected = $false }
    ) {
        $root = Join-Path $script:moduleRoot 'Resources' 'terraform'
        $policy = Get-Content -LiteralPath (Join-Path $root 'retry-policy.json') -Raw | ConvertFrom-Json -AsHashtable
        $policy['inPlace'] = @(@{ id = 'test'; integration = $Integration; anyOf = @('temporary test failure') })
        $json = ConvertTo-Json -InputObject $policy -Depth 10
        $schema = Get-Content -LiteralPath (Join-Path $root 'retry-policy.schema.json') -Raw
        Test-Json -Json $json -Schema $schema -ErrorAction SilentlyContinue | Should -Be $Expected
    }

    It 'recognizes request and quota in either order within one E2E error block' {
        $wrapped = $script:sqlQuotaOutput -replace 'number of vCores', "number of`nvCores" -replace 'which exceeds', "which`nexceeds"
        $outputs = @($script:sqlQuotaOutput, $wrapped, 'Error: quota exceeded for the request.', "REQUEST failed`nquota exceeded")
        InModuleScope 'Avm.Authoring' -Parameters @{ Outputs = $outputs } {
            param($Outputs)
            foreach ($output in $Outputs) {
                Test-AvmTerraformTransientError -Output $output | Should -BeTrue
                Test-AvmTerraformTransientError -Output $output -BuiltInOnly | Should -BeFalse
            }
        }
    }

    It 'does not retry unrelated SQL provisioning errors' -ForEach @(
        @{ Output = 'ProvisioningDisabled: SQL Managed Instance provisioning is disabled for this subscription.' }
        @{ Output = 'ProvisioningDisabled: The requested hardware family is unavailable in your subscription.' }
        @{ Output = 'ProvisioningDisabled: request denied for a reason unrelated to capacity.' }
        @{ Output = 'ProvisioningDisabled: quota is not enabled for this subscription.' }
        @{ Output = "Error: the request was invalid.`n`nError: the quota is unavailable." }
    ) {
        InModuleScope 'Avm.Authoring' -Parameters @{ Output = $Output } {
            param($Output)
            Test-AvmTerraformTransientError -Output $Output | Should -BeFalse
        }
    }

    It 'classifies known capacity failures as retryable' {
        InModuleScope 'Avm.Authoring' {
            Test-AvmTerraformTransientError -Output 'Error: SkuNotAvailable'                              | Should -BeTrue
            Test-AvmTerraformTransientError -Output 'due to Capacity Restrictions in this region'         | Should -BeTrue
            Test-AvmTerraformTransientError -Output 'the size is currently not available in location uks' | Should -BeTrue
            Test-AvmTerraformTransientError -Output 'sku_selector found no deployable VM size'            | Should -BeTrue
            Test-AvmTerraformTransientError -Output 'AllocationFailed'                                    | Should -BeTrue
            Test-AvmTerraformTransientError -Output 'Allocation Failed'                                   | Should -BeTrue
            Test-AvmTerraformTransientError -Output 'results in exceeding approved quota'                 | Should -BeTrue
            Test-AvmTerraformTransientError -Output 'ERROR: skunotavailable'                              | Should -BeTrue
            Test-AvmTerraformTransientError -Output "Error: creating Resource Group failed with LocationNotAvailableForResourceGroup: The provided location 'eastus2euap' is not available for resource group." | Should -BeTrue
            Test-AvmTerraformTransientError -Output 'Sorry, we are currently experiencing high demand in North Europe region, and cannot fulfill your request at this time' | Should -BeTrue
        }
    }

    It 'does not classify unrelated failures as retryable' {
        InModuleScope 'Avm.Authoring' {
            Test-AvmTerraformTransientError -Output ''                                                    | Should -BeFalse
            Test-AvmTerraformTransientError -Output '   '                                                 | Should -BeFalse
            Test-AvmTerraformTransientError -Output 'Error: Invalid value for variable'                   | Should -BeFalse
            # OperationNotAllowed also covers non-transient delete ordering, so it must not match.
            Test-AvmTerraformTransientError -Output 'OperationNotAllowed: cannot delete resource'         | Should -BeFalse
        }
    }

    It 'classifies a region that is not accepting new customers as retryable' {
        InModuleScope 'Avm.Authoring' -Parameters @{ Output = $script:locationIneligibleOutput } {
            param($Output)
            Test-AvmTerraformTransientError -Output $Output              | Should -BeTrue
            Test-AvmTerraformTransientError -Output $Output -BuiltInOnly | Should -BeTrue
        }
    }

    It 'does not classify <Name> as retryable' -ForEach @(
        @{
            Name   = 'a different RequestDisallowedByAzure denial'
            Output = 'unexpected status 403 (403 Forbidden) with error: RequestDisallowedByAzure: Resource ''example'' was disallowed by Azure: This policy maintains a set of best available regions where your subscription can deploy resources.'
        }
        @{
            Name   = 'a policy denial'
            Output = 'unexpected status 403 (403 Forbidden) with error: RequestDisallowedByPolicy: Resource ''example'' was disallowed by policy. Policy identifiers: ''[{"policyAssignment":{"name":"Allowed locations"}}]''.'
        }
        @{
            Name   = 'an authorization failure'
            Output = 'unexpected status 403 (403 Forbidden) with error: AuthorizationFailed: The client does not have authorization to perform action ''Microsoft.Network/virtualNetworks/write''.'
        }
        @{
            Name   = 'the region-ineligible link without RequestDisallowedByAzure'
            Output = '403: request denied; https://aka.ms/locationineligible'
        }
    ) {
        InModuleScope 'Avm.Authoring' -Parameters @{ Output = $Output } {
            param($Output)
            Test-AvmTerraformTransientError -Output $Output | Should -BeFalse
        }
    }

    It 'adds AVM_E2E_RETRY_PATTERN to the built-in list without replacing it' {
        InModuleScope 'Avm.Authoring' {
            try {
                $env:AVM_E2E_RETRY_PATTERN = 'ZonalAllocationFailure'
                Test-AvmTerraformTransientError -Output 'Error: ZonalAllocationFailure' | Should -BeTrue
                Test-AvmTerraformTransientError -Output 'Error: SkuNotAvailable'        | Should -BeTrue
                Test-AvmTerraformTransientError -Output 'Error: something else'         | Should -BeFalse
            }
            finally {
                Remove-Item Env:\AVM_E2E_RETRY_PATTERN -ErrorAction SilentlyContinue
            }
        }
    }
}

Describe 'Invoke-AvmTerraformTestE2e per-example targeting (F26/F27)' {
    BeforeEach {
        InModuleScope Avm.Authoring {
            Mock Get-AvmTerraformAuthenticationEnvironment { @{} + $Environment }
        }
        $script:moduleDir = Join-Path $TestDrive ("tf-tgt-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        foreach ($name in @('example-a', 'example-b', 'skipped')) {
            $dir = Join-Path $script:moduleDir 'examples' $name
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $dir 'main.tf') -Value '# example' -Encoding utf8
        }
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'examples' 'skipped' '.e2eignore') -Value '' -Encoding utf8

        $script:context = [pscustomobject][ordered]@{
            Kind      = 'terraform-module-repo'
            Root      = $script:moduleDir
            Ecosystem = 'terraform'
            Source    = 'path-heuristic'
        }
    }

    It 'runs every runnable example when -Example is omitted' {
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = 'terraform'; Version = 'test'; Platform = 'linux-amd64'; Source = 'cache'; Path = '/fake/terraform' }
            }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Invoke-AvmTerraformTestE2e -Context $C
        }
        $result.Status         | Should -Be 'pass'
        $result.FilesProcessed | Should -Be 2
    }

    It 'runs only the named example when -Example is supplied' {
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = 'terraform'; Version = 'test'; Platform = 'linux-amd64'; Source = 'cache'; Path = '/fake/terraform' }
            }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Invoke-AvmTerraformTestE2e -Context $C -Example 'example-b'
        }
        $result.Status         | Should -Be 'pass'
        $result.FilesProcessed | Should -Be 1
    }

    It 'accepts a repo-relative example path' {
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = 'terraform'; Version = 'test'; Platform = 'linux-amd64'; Source = 'cache'; Path = '/fake/terraform' }
            }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Invoke-AvmTerraformTestE2e -Context $C -Example 'examples/example-a'
        }
        $result.FilesProcessed | Should -Be 1
    }

    It 'hard-fails on an unknown example instead of passing with FilesProcessed=0' {
        $ctx = $script:context
        $err = $null
        try {
            InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
                param($C)
                Mock Resolve-AvmTool { throw 'should not resolve a tool' }
                Mock Invoke-AvmProcess { throw 'should not shell out' }
                Invoke-AvmTerraformTestE2e -Context $C -Example 'exampel-a'
            }
        }
        catch { $err = $_.Exception }

        $err                | Should -Not -BeNullOrEmpty
        $err.GetType().Name | Should -Be 'AvmConfigurationException'
        $err.Message        | Should -Match 'example-a, example-b'
    }

    It 'hard-fails when the named example carries .e2eignore' {
        $ctx = $script:context
        $err = $null
        try {
            InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
                param($C)
                Mock Resolve-AvmTool { throw 'should not resolve a tool' }
                Mock Invoke-AvmProcess { throw 'should not shell out' }
                Invoke-AvmTerraformTestE2e -Context $C -Example 'skipped'
            }
        }
        catch { $err = $_.Exception }

        $err                | Should -Not -BeNullOrEmpty
        $err.GetType().Name | Should -Be 'AvmConfigurationException'
        $err.Message        | Should -Match '\.e2eignore'
    }

    It 'emits a compact JSON array of runnable examples for -List without resolving a tool' {
        $ctx = $script:context
        $json = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool { throw 'should not resolve a tool' }
            Mock Invoke-AvmProcess { throw 'should not shell out' }
            Invoke-AvmTerraformTestE2e -Context $C -List
        }
        $json | Should -BeOfType ([string])
        $json | Should -Be '["example-a","example-b"]'
        (ConvertFrom-Json $json) | Should -Be @('example-a', 'example-b')
    }

    It 'emits [] for -List when there are no runnable examples' {
        $empty = Join-Path $TestDrive ("tf-empty-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $empty -Force | Out-Null
        $ctx = [pscustomobject]@{ Kind = 'terraform-module-repo'; Root = $empty; Ecosystem = 'terraform'; Source = 'path-heuristic' }
        $json = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool { throw 'should not resolve a tool' }
            Invoke-AvmTerraformTestE2e -Context $C -List
        }
        $json | Should -Be '[]'
    }

    It 'omits .e2eignore examples from -List' {
        $ctx = $script:context
        $json = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Invoke-AvmTerraformTestE2e -Context $C -List
        }
        # F47: the positive assertions are load-bearing. -List returning nothing
        # would satisfy the omission check on its own, and an empty discovery
        # surface silently collapses the CI matrix to zero e2e legs.
        $json | Should -Match 'example-a'
        (ConvertFrom-Json $json).Count | Should -BeGreaterThan 0
        $json | Should -Not -Match 'skipped'
    }

    It 'keeps -List output fromJson-clean under GITHUB_ACTIONS' {
        $ctx = $script:context
        $previous = $env:GITHUB_ACTIONS
        try {
            $env:GITHUB_ACTIONS = 'true'
            $json = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
                param($C)
                Invoke-AvmTerraformTestE2e -Context $C -List
            }
        }
        finally {
            $env:GITHUB_ACTIONS = $previous
        }
        # The workflow feeds this straight to fromJson() to build the e2e matrix,
        # so a single ::group:: marker leaking onto the same channel collapses
        # every e2e leg. Pin the whole string, not just its contents.
        $json | Should -Be '["example-a","example-b"]'
        $json | Should -Not -Match '::'
        (ConvertFrom-Json $json).Count | Should -Be 2
    }
}
