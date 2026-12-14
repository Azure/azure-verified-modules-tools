#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $script:moduleRoot = Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' 'src' 'Avm.Authoring')
    Import-Module (Join-Path $script:moduleRoot 'Avm.Authoring.psd1') -Force
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Copy-AvmTerraformModuleTree' -Tag Component {
    It 'copies source bytes without progress and preserves verbose diagnostics with verbose=<VerboseMode>' -ForEach @(
        @{ VerboseMode = $false }
        @{ VerboseMode = $true }
    ) {
        param($VerboseMode)
        $source = Join-Path $TestDrive 'copy-source'
        $destination = Join-Path $TestDrive 'copy-destination'
        $null = New-Item -ItemType Directory -Path (Join-Path $source 'modules' 'child') -Force
        $file = Join-Path $source 'modules' 'child' 'main.tf'
        [System.IO.File]::WriteAllText($file, "locals { value = `"copied`" }`n")

        InModuleScope Avm.Authoring -Parameters @{
            Source = $source; Destination = $destination; VerboseMode = $VerboseMode
        } {
            param($Source, $Destination, $VerboseMode)
            $script:stagingCopyCommand = Get-Command -Name 'Microsoft.PowerShell.Management\Copy-Item' -CommandType Cmdlet
            Mock Copy-Item { & $script:stagingCopyCommand @PesterBoundParameters }
            $ProgressPreference = 'Continue'

            $records = @(Copy-AvmTerraformModuleTree -SourceRoot $Source -DestinationRoot $Destination `
                    -Verbose:$VerboseMode 4>&1)

            $ProgressPreference | Should -Be 'Continue'
            if ($VerboseMode) {
                @($records | Where-Object { $_.Message -like 'module-tree: copied 1 file(s)*' }).Count |
                    Should -Be 1
            }
            else {
                $records | Should -BeNullOrEmpty
            }
            Should -Invoke Copy-Item -Exactly 1 -ParameterFilter {
                $ProgressAction -eq 'SilentlyContinue' -and $ErrorAction -eq 'Stop' -and $Force
            }
        }

        (Get-FileHash -LiteralPath (Join-Path $destination 'modules' 'child' 'main.tf')).Hash |
            Should -BeExactly (Get-FileHash -LiteralPath $file).Hash
    }

    It 'propagates staging copy failures' {
        $source = Join-Path $TestDrive 'failing-copy-source'
        $destination = Join-Path $TestDrive 'failing-copy-destination'
        $null = New-Item -ItemType Directory -Path $source -Force
        Set-Content -LiteralPath (Join-Path $source 'main.tf') -Value 'locals {}'

        InModuleScope Avm.Authoring -Parameters @{ Source = $source; Destination = $destination } {
            param($Source, $Destination)
            Mock Copy-Item { throw [System.IO.IOException]::new('staging copy failed') }

            { Copy-AvmTerraformModuleTree -SourceRoot $Source -DestinationRoot $Destination } |
                Should -Throw -ExceptionType ([System.IO.IOException]) -ExpectedMessage '*staging copy failed*'
        }
    }
}

Describe 'Get-AvmConftestOverrideWarning' -Tag Component {
    It 'reports one warning per rule and exception file' {
        $root = Join-Path $TestDrive 'conftest-warning-root'
        $exceptions = Join-Path $root 'examples' 'default' 'exceptions'
        New-Item -ItemType Directory -Path $exceptions -Force | Out-Null
        @'
package avmsec

exception contains rules if {
  rules = ["AVM_SEC_223", "AVM_SEC_224"]
}

exception contains rules if {
  rules = ["AVM_SEC_223"]
}

allow if {
  rules = ["NOT_AN_EXCEPTION"]
}
'@ | Set-Content -LiteralPath (Join-Path $exceptions 'avmsec.rego') -Encoding utf8

        $warnings = InModuleScope 'Avm.Authoring' -Parameters @{
            R = $root
            E = @(Join-Path $root 'examples' 'default')
        } {
            param($R, $E)
            Get-AvmConftestOverrideWarning -Root $R -ExamplePath $E
        }

        @($warnings).Count | Should -Be 2
        $warnings[0].File | Should -Be 'examples/default/exceptions/avmsec.rego'
        $warnings[0].Rule | Should -Be 'AVM_SEC_223'
        $warnings[1].File | Should -Be 'examples/default/exceptions/avmsec.rego'
        $warnings[1].Rule | Should -Be 'AVM_SEC_224'
    }

    It 'uses a distinct message when exception rules cannot be parsed' {
        $root = Join-Path $TestDrive 'conftest-unknown-warning-root'
        $exceptions = Join-Path $root 'examples' 'default' 'exceptions'
        New-Item -ItemType Directory -Path $exceptions -Force | Out-Null
        @'
package avmsec

exception contains rules if {
  rule_set = input.rules
}
'@ | Set-Content -LiteralPath (Join-Path $exceptions 'unknown.rego') -Encoding utf8

        $warnings = InModuleScope 'Avm.Authoring' -Parameters @{
            R = $root
            E = @(Join-Path $root 'examples' 'default')
        } {
            param($R, $E)
            Get-AvmConftestOverrideWarning -Root $R -ExamplePath $E
        }

        @($warnings).Count | Should -Be 1
        $warnings[0].File | Should -Be 'examples/default/exceptions/unknown.rego'
        $warnings[0].Rule | Should -Be ''
        $warnings[0].Message | Should -Be 'Conftest override file found, but no exempted rules could be parsed.'
    }
}

Describe 'Invoke-AvmTerraformCheckPolicy' -Tag Component {
    BeforeEach {
        InModuleScope Avm.Authoring {
            Mock Get-AvmTerraformAuthenticationEnvironment { @{} + $Environment }
            Mock Initialize-AvmTerraformPolicyStage {
                $null = Invoke-AvmTerraformInit -TerraformPath $TerraformPath -WorkingDirectory $WorkingDirectory `
                    -EnvVars $EnvVars -NoColor -SkipPluginCacheLock -PreserveDependencySelections
            }
        }
        $script:moduleDir = Join-Path $TestDrive ('tf-mod-' + [guid]::NewGuid().ToString('N'))
        $script:exampleDir = Join-Path $script:moduleDir 'examples' 'default'
        $script:cacheDir = Join-Path $TestDrive ('cache-' + [guid]::NewGuid().ToString('N'))
        $script:aprlDir = Join-Path $TestDrive ('aprl-' + [guid]::NewGuid().ToString('N'))
        $script:avmsecDir = Join-Path $TestDrive ('avmsec-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:exampleDir -Force
        $null = New-Item -ItemType Directory -Path $script:cacheDir -Force
        $null = New-Item -ItemType Directory -Path $script:aprlDir -Force
        $null = New-Item -ItemType Directory -Path $script:avmsecDir -Force
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'main.tf') -Value 'variable "x" {}' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $script:exampleDir 'main.tf') -Value 'module "test" { source = "../.." }' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $script:exampleDir '.terraform.lock.hcl') -Value '# fixture lock' -Encoding utf8
        $moduleCache = Join-Path -Path $script:exampleDir -ChildPath '.terraform' -AdditionalChildPath 'modules'
        $null = New-Item -ItemType Directory -Path (Join-Path $moduleCache 'cached') -Force
        Set-Content -LiteralPath (Join-Path $moduleCache 'cached' 'main.tf') -Value 'locals {}' -Encoding utf8
        @{
            Modules = @(
                @{ Key = ''; Source = ''; Dir = '.' }
                @{ Key = 'cached'; Source = 'registry.example/cached'; Dir = '.terraform/modules/cached' }
            )
        } | ConvertTo-Json -Depth 10 |
            Set-Content -LiteralPath (Join-Path $moduleCache 'modules.json') -Encoding utf8
        Set-Content -LiteralPath (Join-Path $script:avmsecDir 'avm_exceptions.rego.bak') -Value 'package avmsec' -Encoding utf8

        $script:context = [pscustomobject][ordered]@{
            Kind      = 'terraform-module-repo'
            Root      = $script:moduleDir
            Ecosystem = 'terraform'
            Source    = 'path-heuristic'
        }
    }

    It 'rejects a non-terraform context' {
        $bicepContext = [pscustomobject]@{ Root = $TestDrive; Ecosystem = 'bicep' }
        {
            InModuleScope 'Avm.Authoring' -Parameters @{ C = $bicepContext } {
                param($C)
                Invoke-AvmTerraformCheckPolicy -Context $C
            }
        } | Should -Throw -ExceptionType ([System.ArgumentException])
    }

    It 'checks hook-provided authentication before Terraform and still runs post cleanup on failure' {
        InModuleScope Avm.Authoring -Parameters @{ Root = $script:exampleDir; Stage = $script:cacheDir } {
            param($Root, $Stage)
            $example = [pscustomobject]@{
                Name = 'default'; RelativePath = 'examples/default'; StagedPath = $Root
                StageRoot = $Stage; CleanupStarted = $false; CleanupCompleted = $false
            }
            Mock Invoke-AvmScriptHook {
                if ($HookPath -like '*pre.ps1') {
                    Set-Content -LiteralPath (Join-Path $WorkingDirectory '.env') -Value 'ARM_USE_CLI=false'
                }
            }
            Mock Get-AvmTerraformAuthenticationEnvironment {
                $Environment.ARM_USE_CLI | Should -Be 'false'
                throw [AvmConfigurationException]::new('Terraform Azure authentication is not configured.')
            }
            Mock Invoke-AvmProcess { throw 'Terraform must not run' }
            Mock Lock-AvmTerraformPluginCache { throw 'Cache must not be locked' }

            { Invoke-AvmTerraformPolicyExample -Example $example -Options @{} } |
                Should -Throw '*Terraform Azure authentication*'
            $example.CleanupCompleted | Should -BeTrue
            Should -Invoke Get-AvmTerraformAuthenticationEnvironment -Exactly 1
            Should -Invoke Invoke-AvmProcess -Exactly 0
            Should -Invoke Invoke-AvmScriptHook -Exactly 1 -ParameterFilter { $HookPath -like '*post.ps1' }
        }
    }

    It 'runs the complete plan-JSON lifecycle for every active example' {
        $preHook = Join-Path $script:exampleDir 'pre.ps1'
        $postHook = Join-Path $script:exampleDir 'post.ps1'
        $exceptionsDir = Join-Path $script:exampleDir 'exceptions'
        $ignoredDir = Join-Path $script:moduleDir 'examples' 'ignored'
        $null = New-Item -ItemType Directory -Path $exceptionsDir -Force
        $null = New-Item -ItemType Directory -Path $ignoredDir -Force
        Set-Content -LiteralPath $preHook -Value '$null = 1' -Encoding utf8
        Set-Content -LiteralPath $postHook -Value '$null = 1' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $exceptionsDir 'custom.rego') -Value 'package avmsec' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $ignoredDir 'main.tf') -Value 'variable "ignored" {}' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $ignoredDir '.e2eignore') -Value '' -Encoding utf8

        $probe = InModuleScope 'Avm.Authoring' -Parameters @{
            C = $script:context
            Cache = $script:cacheDir
            Aprl = $script:aprlDir
            Avmsec = $script:avmsecDir
        } {
            param($C, $Cache, $Aprl, $Avmsec)
            $calls = [System.Collections.Generic.List[object]]::new()
            $script:policyCopyCommand = Get-Command -Name 'Microsoft.PowerShell.Management\Copy-Item' -CommandType Cmdlet
            Mock Copy-Item { & $script:policyCopyCommand @PesterBoundParameters }
            $script:providerCacheLock = $null
            Mock Resolve-AvmTool {
                if ($Name -eq 'conftest') {
                    [pscustomobject]@{ Name = 'conftest'; Version = 'test'; Source = 'cache'; Path = '/fake/conftest' }
                }
                else {
                    [pscustomobject]@{ Name = 'terraform'; Version = 'test'; Source = 'cache'; Path = '/fake/terraform' }
                }
            }
            Mock Resolve-AvmPolicyBundle {
                if ($Name -eq 'avm-policy-aprl') {
                    [pscustomobject]@{ Name = $Name; Path = $Aprl }
                }
                else {
                    [pscustomobject]@{ Name = $Name; Path = $Avmsec }
                }
            }
            Mock Get-AvmFolder { $Cache }
            Mock Lock-AvmTerraformPluginCache {
                $EnvVars.TF_PLUGIN_CACHE_DIR | Should -BeExactly (Join-Path $Cache 'terraform-plugin-cache')
                $script:providerCacheLock = [System.IO.MemoryStream]::new()
                $script:providerCacheLock
            }
            Mock Invoke-AvmProcess {
                $calls.Add([pscustomobject]@{
                        FilePath         = $FilePath
                        Arguments        = @($ArgumentList)
                        WorkingDirectory = $WorkingDirectory
                        EnvVars          = @{} + $EnvVars
                        PlanJsonExists   = Test-Path -LiteralPath (Join-Path $WorkingDirectory 'tfplan.json')
                        ModuleCacheSeeded = (
                            $null -ne $EnvVars -and
                            $EnvVars.ContainsKey('TF_DATA_DIR') -and
                            (Test-Path -LiteralPath (Join-Path $EnvVars.TF_DATA_DIR 'modules' 'cached' 'main.tf'))
                        )
                        RetryNetworkFailure = [bool]$RetryNetworkFailure
                        CacheLockHeld    = (
                            $null -ne $script:providerCacheLock -and
                            $script:providerCacheLock.CanRead
                        )
                    })
                if ($ArgumentList[-1] -like '*pre.ps1') {
                    Set-Content -LiteralPath (Join-Path $WorkingDirectory '.env') -Value 'ARM_SUBSCRIPTION_ID=example-sub' -Encoding utf8
                }
                if ($FilePath -eq '/fake/terraform' -and $ArgumentList[0] -eq 'show') {
                    return [pscustomobject]@{ ExitCode = 0; StdOut = '{"format_version":"1.2"}'; StdErr = '' }
                }
                if ($FilePath -eq '/fake/conftest') {
                    return [pscustomobject]@{
                        ExitCode = 0
                        StdOut   = '[{"filename":"tfplan.json","namespace":"policy","successes":130}]'
                        StdErr   = ''
                    }
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }

            $result = Invoke-AvmTerraformCheckPolicy -Context $C
            Should -Invoke Copy-Item -Exactly 1 -ParameterFilter {
                $LiteralPath -eq (Join-Path $Avmsec 'avm_exceptions.rego.bak') -and
                $ProgressAction -eq 'SilentlyContinue' -and $ErrorAction -eq 'Stop'
            }
            Should -Invoke Copy-Item -Exactly 0 -ParameterFilter {
                $ProgressAction -ne 'SilentlyContinue'
            }
            [pscustomobject]@{
                Result = $result
                Calls  = $calls.ToArray()
                Cache  = $Cache
            }
        }

        $probe.Result.Status | Should -Be 'pass'
        $probe.Result.Evaluated | Should -Be 260
        $probe.Result.Issues.Count | Should -Be 0
        $probe.Calls.Count | Should -Be 7
        $probe.Calls[0].Arguments[-1] | Should -BeLike '*pre.ps1'
        $probe.Calls[1].Arguments | Should -Be @('init', '-input=false', '-no-color')
        $probe.Calls[2].Arguments | Should -Be @('plan', '-out=tfplan', '-input=false', '-no-color')
        $probe.Calls[2].RetryNetworkFailure | Should -BeTrue
        $probe.Calls[3].Arguments | Should -Be @('show', '-json', 'tfplan')
        foreach ($terraformCall in @($probe.Calls[1], $probe.Calls[2], $probe.Calls[3])) {
            $terraformCall.CacheLockHeld | Should -BeTrue
            $terraformCall.ModuleCacheSeeded | Should -BeTrue
            $terraformCall.EnvVars.TF_PLUGIN_CACHE_DIR | Should -BeExactly (Join-Path $probe.Cache 'terraform-plugin-cache')
            $terraformCall.EnvVars.ARM_SKIP_PROVIDER_REGISTRATION | Should -Be 'true'
            $terraformCall.EnvVars.ARM_RESOURCE_PROVIDER_REGISTRATIONS | Should -Be 'legacy'
            $terraformCall.EnvVars.TF_DATA_DIR | Should -BeLike '*policy-stage*data'
        }
        $probe.Calls[4].FilePath | Should -Be '/fake/conftest'
        $probe.Calls[5].FilePath | Should -Be '/fake/conftest'
        $probe.Calls[4].CacheLockHeld | Should -BeFalse
        $probe.Calls[5].CacheLockHeld | Should -BeFalse
        $probe.Calls[6].Arguments[-1] | Should -BeLike '*post.ps1'
        foreach ($policyCall in @($probe.Calls[4], $probe.Calls[5])) {
            $policyCall.EnvVars.ContainsKey('TF_DATA_DIR') | Should -BeFalse
            $policyCall.Arguments | Should -Contain '--all-namespaces'
            $policyCall.Arguments | Should -Contain '--output'
            $policyCall.Arguments | Should -Contain 'json'
            $policyCall.Arguments[-1] | Should -Be 'tfplan.json'
            $policyCall.PlanJsonExists | Should -BeTrue
            $policyCall.EnvVars['ARM_SUBSCRIPTION_ID'] | Should -Be 'example-sub'
            @($policyCall.Arguments | Where-Object { $_ -like '*default_exceptions*' }).Count | Should -Be 1
            @($policyCall.Arguments | Where-Object { $_ -like '*examples*default*exceptions' }).Count | Should -Be 1
        }
        @($probe.Calls | Where-Object WorkingDirectory -like '*ignored*').Count | Should -Be 0
        $probe.Calls[4].Arguments | Should -Contain $script:aprlDir
        $probe.Calls[4].Arguments | Should -Not -Contain $script:avmsecDir
        $probe.Calls[5].Arguments | Should -Contain $script:avmsecDir
        $probe.Calls[5].Arguments | Should -Not -Contain $script:aprlDir
        Test-Path -LiteralPath (Join-Path $probe.Cache 'policy-stage') |
            Should -BeTrue
        @(Get-ChildItem -LiteralPath (Join-Path $probe.Cache 'policy-stage') -Force).Count |
            Should -Be 0
    }

    It 'emits warnings for local conftest exception overrides' {
        $exceptionsDir = Join-Path $script:exampleDir 'exceptions'
        $null = New-Item -ItemType Directory -Path $exceptionsDir -Force
        @'
package avmsec

exception contains rules if {
  rules = ["AVM_SEC_223"]
}
'@ | Set-Content -LiteralPath (Join-Path $exceptionsDir 'avmsec.rego') -Encoding utf8

        InModuleScope 'Avm.Authoring' -Parameters @{
            C = $script:context
            Cache = $script:cacheDir
            Aprl = $script:aprlDir
            Avmsec = $script:avmsecDir
        } {
            param($C, $Cache, $Aprl, $Avmsec)
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = $Name; Version = 'test'; Source = 'cache'; Path = "/fake/$Name" }
            }
            Mock Resolve-AvmPolicyBundle {
                [pscustomobject]@{ Name = $Name; Path = $(if ($Name -eq 'avm-policy-aprl') { $Aprl } else { $Avmsec }) }
            }
            Mock Get-AvmFolder { $Cache }
            Mock Write-AvmLog
            Mock Invoke-AvmProcess {
                if ($FilePath -eq '/fake/conftest') {
                    return [pscustomobject]@{ ExitCode = 0; StdOut = '[]'; StdErr = '' }
                }
                if ($ArgumentList[0] -eq 'show') {
                    return [pscustomobject]@{ ExitCode = 0; StdOut = '{}'; StdErr = '' }
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }

            $null = Invoke-AvmTerraformCheckPolicy -Context $C

            Should -Invoke Write-AvmLog -Exactly 1 -ParameterFilter {
                $Level -eq 'Warning' -and
                $File -eq 'examples/default/exceptions/avmsec.rego' -and
                $Message -eq "Conftest override exempts rule 'AVM_SEC_223'."
            }
        }
    }

    It 'keeps local policy exceptions scoped to their own example' {
        $secondExample = Join-Path $script:moduleDir 'examples' 'secondary'
        $firstExceptions = Join-Path $script:exampleDir 'exceptions'
        $secondExceptions = Join-Path $secondExample 'exceptions'
        $null = New-Item -ItemType Directory -Path $firstExceptions -Force
        $null = New-Item -ItemType Directory -Path $secondExceptions -Force
        Set-Content -LiteralPath (Join-Path $secondExample 'main.tf') -Value 'module "test" { source = "../.." }' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $firstExceptions 'first.rego') -Value 'package first' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $secondExceptions 'second.rego') -Value 'package second' -Encoding utf8

        $calls = InModuleScope 'Avm.Authoring' -Parameters @{
            C = $script:context
            Cache = $script:cacheDir
            Aprl = $script:aprlDir
            Avmsec = $script:avmsecDir
        } {
            param($C, $Cache, $Aprl, $Avmsec)
            $seen = [System.Collections.Generic.List[object]]::new()
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = $Name; Version = 'test'; Source = 'cache'; Path = "/fake/$Name" }
            }
            Mock Resolve-AvmPolicyBundle {
                [pscustomobject]@{ Name = $Name; Path = $(if ($Name -eq 'avm-policy-aprl') { $Aprl } else { $Avmsec }) }
            }
            Mock Get-AvmFolder { $Cache }
            Mock Invoke-AvmProcess {
                if ($FilePath -eq '/fake/conftest') {
                    $seen.Add([pscustomobject]@{ WorkingDirectory = $WorkingDirectory; Arguments = @($ArgumentList) })
                    return [pscustomobject]@{ ExitCode = 0; StdOut = '[]'; StdErr = '' }
                }
                if ($ArgumentList[0] -eq 'show') {
                    return [pscustomobject]@{ ExitCode = 0; StdOut = '{}'; StdErr = '' }
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }

            $null = Invoke-AvmTerraformCheckPolicy -Context $C
            $seen.ToArray()
        }

        $calls.Count | Should -Be 4
        foreach ($call in $calls) {
            $call.Arguments[6] | Should -Be '--policy'
            $localExceptions = $call.Arguments[7]
            $stageRoot = Split-Path -Path (Split-Path -Path $call.WorkingDirectory -Parent) -Parent
            $localExceptions | Should -Be (Join-Path $call.WorkingDirectory 'exceptions')
            $localExceptions | Should -BeLike "$stageRoot*"
            $localExceptions | Should -Not -BeLike "$($script:moduleDir)*"
            [System.IO.Path]::GetPathRoot($localExceptions) |
                Should -Be ([System.IO.Path]::GetPathRoot($stageRoot))
        }
    }

    It 'surfaces real conftest failures against the example plan JSON' {
        $result = InModuleScope 'Avm.Authoring' -Parameters @{
            C = $script:context
            Cache = $script:cacheDir
            Aprl = $script:aprlDir
            Avmsec = $script:avmsecDir
        } {
            param($C, $Cache, $Aprl, $Avmsec)
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = $Name; Version = 'test'; Source = 'cache'; Path = "/fake/$Name" }
            }
            Mock Resolve-AvmPolicyBundle {
                [pscustomobject]@{ Name = $Name; Path = $(if ($Name -eq 'avm-policy-aprl') { $Aprl } else { $Avmsec }) }
            }
            Mock Get-AvmFolder { $Cache }
            Mock Invoke-AvmProcess {
                if ($FilePath -eq '/fake/conftest' -and $ArgumentList -contains $Aprl) {
                    return [pscustomobject]@{
                        ExitCode = 1
                        StdOut   = '[{"filename":"tfplan.json","namespace":"Azure_Proactive_Resiliency_Library_v2","successes":129,"failures":[{"msg":"zone redundancy required"}]}]'
                        StdErr   = ''
                    }
                }
                if ($FilePath -eq '/fake/conftest') {
                    return [pscustomobject]@{
                        ExitCode = 0
                        StdOut   = '[{"filename":"tfplan.json","namespace":"avmsec","successes":100}]'
                        StdErr   = ''
                    }
                }
                if ($ArgumentList[0] -eq 'show') {
                    return [pscustomobject]@{ ExitCode = 0; StdOut = '{}'; StdErr = '' }
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformCheckPolicy -Context $C
        }

        $result.Status | Should -Be 'fail'
        $result.Evaluated | Should -Be 230
        $result.Issues.Count | Should -Be 1
        $result.Issues[0].Code | Should -Be 'Azure_Proactive_Resiliency_Library_v2'
        $result.Issues[0].Severity | Should -Be 'error'
        $result.Issues[0].File | Should -Be 'examples/default/tfplan.json'
        $result.Issues[0].Message | Should -Be 'zone redundancy required'
    }

    It 'preserves a Terraform plan failure when the post hook also fails' {
        Set-Content -LiteralPath (Join-Path $script:exampleDir 'post.ps1') -Value '$null = 1' -Encoding utf8
        $probe = InModuleScope 'Avm.Authoring' -Parameters @{
            C = $script:context
            Cache = $script:cacheDir
            Aprl = $script:aprlDir
            Avmsec = $script:avmsecDir
        } {
            param($C, $Cache, $Aprl, $Avmsec)
            $script:postRan = $false
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = $Name; Version = 'test'; Source = 'cache'; Path = "/fake/$Name" }
            }
            Mock Resolve-AvmPolicyBundle {
                [pscustomobject]@{ Name = $Name; Path = $(if ($Name -eq 'avm-policy-aprl') { $Aprl } else { $Avmsec }) }
            }
            Mock Get-AvmFolder { $Cache }
            Mock Write-AvmLog
            Mock Invoke-AvmProcess {
                if ($ArgumentList[-1] -like '*post.ps1') {
                    $script:postRan = $true
                    throw [AvmConfigurationException]::new('post hook failed')
                }
                if ($ArgumentList[0] -eq 'plan') {
                    throw [AvmProcessException]::new('terraform plan failed')
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }

            $caught = $null
            try {
                $null = Invoke-AvmTerraformCheckPolicy -Context $C
            }
            catch {
                $caught = $_
            }
            [pscustomobject]@{
                ErrorName = $caught.Exception.GetType().Name
                Message   = $caught.Exception.Message
                PostRan   = $script:postRan
            }

            Should -Invoke Write-AvmLog -Exactly 1 -ParameterFilter {
                $Level -eq 'Warning' -and
                $File -like '*examples*default*post.ps1' -and
                $Message -match 'AvmConfigurationException' -and
                $Message -match 'preserving the primary error'
            }
        }

        $probe.ErrorName | Should -Be 'AvmProcessException'
        $probe.Message | Should -Match 'terraform plan failed'
        $probe.Message | Should -Not -Match 'post hook failed'
        $probe.PostRan | Should -BeTrue
    }

    It 'surfaces a post hook failure when policy evaluation succeeds' {
        Set-Content -LiteralPath (Join-Path $script:exampleDir 'post.ps1') -Value '$null = 1' -Encoding utf8
        $probe = InModuleScope 'Avm.Authoring' -Parameters @{
            C = $script:context
            Cache = $script:cacheDir
            Aprl = $script:aprlDir
            Avmsec = $script:avmsecDir
        } {
            param($C, $Cache, $Aprl, $Avmsec)
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = $Name; Version = 'test'; Source = 'cache'; Path = "/fake/$Name" }
            }
            Mock Resolve-AvmPolicyBundle {
                [pscustomobject]@{ Name = $Name; Path = $(if ($Name -eq 'avm-policy-aprl') { $Aprl } else { $Avmsec }) }
            }
            Mock Get-AvmFolder { $Cache }
            Mock Invoke-AvmProcess {
                if ($ArgumentList[-1] -like '*post.ps1') {
                    throw [AvmConfigurationException]::new('post hook failed')
                }
                if ($ArgumentList[0] -eq 'show') {
                    return [pscustomobject]@{ ExitCode = 0; StdOut = '{}'; StdErr = '' }
                }
                if ($ArgumentList[0] -eq 'test') {
                    return [pscustomobject]@{
                        ExitCode = 0
                        StdOut   = '[{"filename":"tfplan.json","namespace":"main","successes":1}]'
                        StdErr   = ''
                    }
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }

            try {
                $null = Invoke-AvmTerraformCheckPolicy -Context $C
            }
            catch {
                [pscustomobject]@{
                    ErrorName = $_.Exception.GetType().Name
                    Message   = $_.Exception.Message
                }
            }
        }

        $probe.ErrorName | Should -Be 'AvmConfigurationException'
        $probe.Message | Should -Match 'post hook failed'
    }

    It 'preserves recovery artifacts for incomplete cleanup: <FailurePoint>, post failure <PostFails>, removal failure <RemovalFails>' -TestCases @(
        @{ FailurePoint = 'none'; PostFails = $false; RemovalFails = $false }
        @{ FailurePoint = 'plan'; PostFails = $false; RemovalFails = $false }
        @{ FailurePoint = 'none'; PostFails = $true; RemovalFails = $false }
        @{ FailurePoint = 'plan'; PostFails = $true; RemovalFails = $false }
        @{ FailurePoint = 'pre'; PostFails = $true; RemovalFails = $false }
        @{ FailurePoint = 'none'; PostFails = $false; RemovalFails = $true }
        @{ FailurePoint = 'plan'; PostFails = $false; RemovalFails = $true }
    ) {
        param($FailurePoint, $PostFails, $RemovalFails)

        if ($FailurePoint -eq 'plan') {
            $secondary = Join-Path $script:moduleDir 'examples' 'secondary'
            $null = New-Item -ItemType Directory -Path $secondary
            Set-Content -LiteralPath (Join-Path $secondary 'main.tf') -Value 'locals {}'
        }

        $probe = InModuleScope 'Avm.Authoring' -Parameters @{
            C = $script:context
            Cache = $script:cacheDir
            Aprl = $script:aprlDir
            Avmsec = $script:avmsecDir
            FailurePoint = $FailurePoint
            PostFails = $PostFails
            RemovalFails = $RemovalFails
        } {
            param($C, $Cache, $Aprl, $Avmsec, $FailurePoint, $PostFails, $RemovalFails)
            $primary = [AvmProcessException]::new('synthetic primary failure')
            $post = [AvmConfigurationException]::new('SYNTHETIC-SECRET-POST-DIAGNOSTIC')
            $removal = [System.IO.IOException]::new('SYNTHETIC-SECRET-REMOVAL-DIAGNOSTIC')
            $removeItem = Get-Command Remove-Item -CommandType Cmdlet
            $paths = @{}
            $messages = [System.Collections.Generic.List[string]]::new()
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = $Name; Version = 'test'; Source = 'cache'; Path = "/fake/$Name" }
            }
            Mock Resolve-AvmPolicyBundle {
                [pscustomobject]@{ Name = $Name; Path = $(if ($Name -eq 'avm-policy-aprl') { $Aprl } else { $Avmsec }) }
            }
            Mock Get-AvmFolder { $Cache }
            Mock Write-AvmLog { $messages.Add($Message) }
            Mock Remove-Item { & $removeItem @PesterBoundParameters }
            Mock Remove-Item { throw $removal } -ParameterFilter {
                $RemovalFails -and $LiteralPath -like '*policy-stage*avm-policy-*'
            }
            Mock Lock-AvmTerraformPluginCache { $null }
            Mock Initialize-AvmTerraformPolicyStage
            Mock Invoke-AvmScriptHook {
                $paths.WorkingDirectory = $WorkingDirectory
                if ($HookPath -like '*pre.ps1') {
                    [System.IO.File]::WriteAllText((Join-Path $WorkingDirectory 'terraform.tfstate'), 'SYNTHETIC-STATE-ONLY')
                    [System.IO.File]::WriteAllText((Join-Path $WorkingDirectory '.env'), 'SYNTHETIC_VALUE=SYNTHETIC-ENV-ONLY')
                    if ($FailurePoint -eq 'pre') { throw $primary }
                }
                else {
                    if ($PostFails) { throw $post }
                }
            }
            Mock Invoke-AvmProcess {
                if ($ArgumentList[0] -eq 'plan') {
                    [System.IO.File]::WriteAllText((Join-Path $WorkingDirectory 'tfplan'), 'SYNTHETIC-PLAN-ONLY')
                    if ($FailurePoint -eq 'plan') { throw $primary }
                }
                if ($ArgumentList[0] -eq 'show') {
                    return [pscustomobject]@{ ExitCode = 0; StdOut = '{}'; StdErr = '' }
                }
                if ($ArgumentList[0] -eq 'test') {
                    return [pscustomobject]@{ ExitCode = 0; StdOut = '[]'; StdErr = '' }
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            $caught = $null
            $result = $null
            try {
                $result = Invoke-AvmTerraformCheckPolicy -Context $C
            }
            catch {
                $caught = $_
            }
            Should -Invoke Invoke-AvmScriptHook -Exactly 2
            $stages = @(Get-ChildItem -LiteralPath (Join-Path $Cache 'policy-stage') -Directory)
            if ($PostFails -or $RemovalFails) {
                $stages.Count | Should -Be 1
                $caught.Exception.Data['AvmPolicyStagePath'] | Should -Be $stages[0].FullName
                [System.IO.File]::ReadAllText((Join-Path $paths.WorkingDirectory 'terraform.tfstate')) |
                    Should -Be 'SYNTHETIC-STATE-ONLY'
                [System.IO.File]::ReadAllText((Join-Path $paths.WorkingDirectory '.env')) |
                    Should -Be 'SYNTHETIC_VALUE=SYNTHETIC-ENV-ONLY'
                Test-Path -LiteralPath (Join-Path $stages[0].FullName '0' 'data' 'modules' 'cached' 'main.tf') |
                    Should -BeTrue
                if ($FailurePoint -ne 'pre') {
                    [System.IO.File]::ReadAllText((Join-Path $paths.WorkingDirectory 'tfplan')) |
                        Should -Be 'SYNTHETIC-PLAN-ONLY'
                }
                if ($PostFails) {
                    ($messages -join "`n") | Should -Match 'Recovery staging is retained'
                }
                elseif ($FailurePoint -ne 'none') {
                    ($messages -join "`n") | Should -Match 'staging removal also failed'
                    [object]::ReferenceEquals($caught.Exception.Data['AvmPolicyStageCleanupError'].Exception, $removal) |
                        Should -BeTrue
                }
            }
            else {
                $stages.Count | Should -Be 0
            }
            if ($FailurePoint -ne 'none') {
                [object]::ReferenceEquals($caught.Exception, $primary) | Should -BeTrue
                if ($PostFails) {
                    [object]::ReferenceEquals($caught.Exception.Data['AvmPolicyPostError'].Exception, $post) |
                        Should -BeTrue
                }
            }
            elseif ($PostFails) {
                [object]::ReferenceEquals($caught.Exception, $post) | Should -BeTrue
            }
            elseif ($RemovalFails) {
                [object]::ReferenceEquals($caught.Exception, $removal) | Should -BeTrue
            }
            else {
                $result.Status | Should -Be 'pass'
                $caught | Should -BeNullOrEmpty
            }
            ($messages -join "`n") | Should -Not -Match 'SYNTHETIC-(SECRET|STATE|ENV|PLAN)'
            [pscustomobject]@{ Error = $caught; Result = $result }
        }
        if ($PostFails -or $RemovalFails -or $FailurePoint -ne 'none') {
            $probe.Error | Should -Not -BeNullOrEmpty
            $probe.Result | Should -BeNullOrEmpty
        }
    }

    It 'rejects all shell hooks before process execution' {
        foreach ($hookName in @('pre', 'post')) {
            Set-Content -LiteralPath (Join-Path $script:exampleDir "$hookName.sh") -Value '#!/bin/sh' -Encoding utf8
            Set-Content -LiteralPath (Join-Path $script:exampleDir "$hookName.ps1") -Value '$null = 1' -Encoding utf8
        }
        $probe = InModuleScope 'Avm.Authoring' -Parameters @{
            C = $script:context
            Cache = $script:cacheDir
            Aprl = $script:aprlDir
            Avmsec = $script:avmsecDir
        } {
            param($C, $Cache, $Aprl, $Avmsec)
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = $Name; Version = 'test'; Source = 'cache'; Path = "/fake/$Name" }
            }
            Mock Resolve-AvmPolicyBundle {
                [pscustomobject]@{ Name = $Name; Path = $(if ($Name -eq 'avm-policy-aprl') { $Aprl } else { $Avmsec }) }
            }
            Mock Get-AvmFolder { $Cache }
            Mock Invoke-AvmProcess {
                throw 'A shell hook must fail before any process starts.'
            }

            try {
                $null = Invoke-AvmTerraformCheckPolicy -Context $C
            }
            catch {
                [pscustomobject]@{
                    ErrorName = $_.Exception.GetType().Name
                    Message = $_.Exception.Message
                }
            }

            Should -Invoke Invoke-AvmProcess -Exactly 0
        }

        $probe.ErrorName | Should -Be 'AvmConfigurationException'
        $probe.Message | Should -Match 'Refactor'
        $probe.Message | Should -Match '\.ps1'
        $probe.Message | Should -Match 'pre\.sh'
        $probe.Message | Should -Match 'post\.sh'
    }

    It 'returns skipped when every example is ignored' {
        Set-Content -LiteralPath (Join-Path $script:exampleDir '.e2eignore') -Value '' -Encoding utf8
        $result = InModuleScope 'Avm.Authoring' -Parameters @{
            C = $script:context
            Aprl = $script:aprlDir
            Avmsec = $script:avmsecDir
        } {
            param($C, $Aprl, $Avmsec)
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = $Name; Version = 'test'; Source = 'cache'; Path = "/fake/$Name" }
            }
            Mock Resolve-AvmPolicyBundle {
                [pscustomobject]@{ Name = $Name; Path = $(if ($Name -eq 'avm-policy-aprl') { $Aprl } else { $Avmsec }) }
            }
            Mock Invoke-AvmProcess { throw 'should not run' }
            Invoke-AvmTerraformCheckPolicy -Context $C
        }

        $result.Status | Should -Be 'skipped'
        $result.Evaluated | Should -Be 0
        $result.Issues.Count | Should -Be 0
        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmProcess -Exactly 0
        }
    }

    It 'rejects a pinned AVMSEC bundle without its default exemption policy' {
        Remove-Item -LiteralPath (Join-Path $script:avmsecDir 'avm_exceptions.rego.bak') -Force
        $exceptionName = ''
        try {
            InModuleScope 'Avm.Authoring' -Parameters @{
                C = $script:context
                Aprl = $script:aprlDir
                Avmsec = $script:avmsecDir
            } {
                param($C, $Aprl, $Avmsec)
                Mock Resolve-AvmTool {
                    [pscustomobject]@{ Name = $Name; Version = 'test'; Source = 'cache'; Path = "/fake/$Name" }
                }
                Mock Resolve-AvmPolicyBundle {
                    [pscustomobject]@{ Name = $Name; Path = $(if ($Name -eq 'avm-policy-aprl') { $Aprl } else { $Avmsec }) }
                }
                Invoke-AvmTerraformCheckPolicy -Context $C
            }
        }
        catch {
            $exceptionName = $_.Exception.GetType().Name
        }
        $exceptionName | Should -Be 'AvmConfigurationException'
    }

    It 'throws when conftest exits without a policy result' {
        $probe = InModuleScope 'Avm.Authoring' -Parameters @{
                C = $script:context
                Cache = $script:cacheDir
                Aprl = $script:aprlDir
                Avmsec = $script:avmsecDir
            } {
                param($C, $Cache, $Aprl, $Avmsec)
                Mock Resolve-AvmTool {
                    [pscustomobject]@{ Name = $Name; Version = 'test'; Source = 'cache'; Path = "/fake/$Name" }
                }
                Mock Resolve-AvmPolicyBundle {
                    [pscustomobject]@{ Name = $Name; Path = $(if ($Name -eq 'avm-policy-aprl') { $Aprl } else { $Avmsec }) }
                }
                Mock Get-AvmFolder { $Cache }
                Mock Invoke-AvmProcess {
                    if ($FilePath -eq '/fake/conftest') {
                        return [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'load failed' }
                    }
                    if ($ArgumentList[0] -eq 'show') {
                        return [pscustomobject]@{ ExitCode = 0; StdOut = '{}'; StdErr = '' }
                    }
                    [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
                }
                $exception = $null
                try {
                    $null = Invoke-AvmTerraformCheckPolicy -Context $C
                }
                catch {
                    $exception = $_.Exception
                }
                $exception
            }
        $probe.GetType().Name | Should -Be 'AvmProcessException'
        $probe.Message | Should -Match 'load failed'
    }
}
