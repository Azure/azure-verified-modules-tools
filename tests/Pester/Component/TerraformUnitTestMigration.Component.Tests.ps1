#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..' '..' '..' 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force
    . (Join-Path $PSScriptRoot '..' 'Helpers' 'TerraformUnitMigration.ps1')
}
AfterAll { Remove-Module Avm.Authoring -Force }

Describe 'Terraform unit-test migration filesystem and process contracts' -Tag Component {
BeforeEach {
        $script:fixture = New-UnitMigrationFixture
        Mock Get-FileHash -ModuleName Avm.Authoring { [pscustomobject]@{ Hash = 'before' } }
        Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
            [pscustomobject]@{ ExitCode = 0; StdOut = $EnvVars['AVM_TEST_INSPECTION_JSON']; StdErr = '' }
        }
    }

Context 'native provider inspection' {
        It 'inspects the selected target through the existing module profile' {
            $script:fixture.Options.EnvVars['AVM_TEST_INSPECTION_JSON'] =
                '{"random":{"source":"hashicorp/random","version":"~> 3.0"}}'
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                param($Fixture)
                $result = Get-AvmTerraformUnitTestRequiredProvider -Path $Fixture.Child -Options $Fixture.Options
                $result.random.source | Should -BeExactly 'hashicorp/random'
                Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                    $ArgumentList -join '|' -ceq
                    ('debug|--tf-dir|' + $Fixture.Child + '|--mptf-dir|' +
                        $Fixture.Options.ProfileDirs.module + '|--eval|data.terraform.this.required_providers') -and
                    $WorkingDirectory -ceq $Fixture.Child
                }
            }
        }

        It 'rejects malformed or unavailable provider metadata' -TestCases @(
            @{ Json = 'null' }
            @{ Json = '[]' }
            @{ Json = 'true' }
            @{ Json = '{"random":null}' }
            @{ Json = '{"random":{"source":42}}' }
            @{ Json = 'invalid JSON' }
        ) {
            param($Json)
            $script:fixture.Options.EnvVars['AVM_TEST_INSPECTION_JSON'] = $Json
            {
                InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                    param($Fixture)
                    Get-AvmTerraformUnitTestRequiredProvider -Path $Fixture.Child -Options $Fixture.Options
                }
            } | Should -Throw '*Cannot inspect provider requirements*'
        }
    }

Context 'configuration provider trees' {
        BeforeEach {
            $script:fixture.Child = Join-Path $script:fixture.Child ([guid]::NewGuid().ToString('N'))
            $script:fixture.Targets[1].Path = $script:fixture.Child
            $null = New-Item -ItemType Directory -Path $script:fixture.Child -Force
            Mock Invoke-AvmTerraformInit -ModuleName Avm.Authoring {}
            Mock Invoke-AvmProcess -ModuleName Avm.Authoring {} -ParameterFilter { $ArgumentList[0] -ceq 'get' }
        }

        It 'keeps configuration dependencies but excludes tests and state-only providers' {
            $text = @"
Providers required by configuration:
.
`u{251c}`u{2500}`u{2500} test.tests/unit/selected
`u{2502}   `u{2514}`u{2500}`u{2500} run.clock
`u{2502}       `u{2514}`u{2500}`u{2500} provider[registry.terraform.io/hashicorp/time] 0.13.1
`u{251c}`u{2500}`u{2500} provider[registry.terraform.io/azure/azapi] ~> 2.12
`u{2514}`u{2500}`u{2500} module.dependency
    `u{2514}`u{2500}`u{2500} provider[registry.terraform.io/hashicorp/random] ~> 3.0

Providers required by state:

    provider[registry.terraform.io/azure/modtm]
"@
            $script:fixture.Options.EnvVars['AVM_TEST_INSPECTION_JSON'] = $text
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                param($Fixture)
                $result = @(Get-AvmTerraformUnitTestProviderSource -Path $Fixture.Child `
                        -ModuleTargets $Fixture.Targets -Options $Fixture.Options)
                $result | Should -HaveCount 2
                $result | Should -Contain 'registry.terraform.io/azure/azapi'
                $result | Should -Contain 'registry.terraform.io/hashicorp/random'
                Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                    $FilePath -ceq $Fixture.Options.TerraformPath -and
                    $ArgumentList -join '|' -ceq 'providers|-no-color|-test-directory=tests' -and
                    $WorkingDirectory -ceq $Fixture.Child
                }
                Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                    $FilePath -ceq $Fixture.Options.TerraformPath -and
                    $ArgumentList -join '|' -ceq 'get|-no-color' -and [bool]$RetryNetworkFailure -and
                    $WorkingDirectory -ceq $Fixture.Child -and
                    $EnvVars.TF_DATA_DIR.StartsWith($Fixture.Options.InspectionRoot)
                }
                Should -Invoke Invoke-AvmTerraformInit -Exactly 0
            }
        }

        It 'falls back to terraform init when cached terraform get times out' {
            $script:fixture.Options | Add-Member -NotePropertyName InspectionModuleCache `
                -NotePropertyValue ([hashtable]::new([StringComparer]::Ordinal)) -Force
            $script:fixture.Options.EnvVars['AVM_TEST_INSPECTION_JSON'] = "Providers required by configuration:`n."
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                param($Fixture)
                Mock Initialize-AvmTerraformInspectionModule -ModuleName Avm.Authoring { 1 }
                Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                    throw [System.TimeoutException]::new('terraform get timed out')
                } -ParameterFilter { $ArgumentList[0] -ceq 'get' }
                Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                    [pscustomobject]@{ ExitCode = 0; StdOut = "Providers required by configuration:`n."; StdErr = '' }
                } -ParameterFilter { $ArgumentList[0] -ceq 'providers' }
                Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                    [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
                }
                Mock Invoke-AvmTerraformInit -ModuleName Avm.Authoring {}
                Mock Write-AvmLog -ModuleName Avm.Authoring
                @(Get-AvmTerraformUnitTestProviderSource -Path $Fixture.Child `
                        -ModuleTargets $Fixture.Targets -Options $Fixture.Options) | Should -HaveCount 0
                Should -Invoke Initialize-AvmTerraformInspectionModule -Exactly 1
                Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                    $ArgumentList -join '|' -ceq 'get|-no-color' -and [bool]$RetryNetworkFailure -and
                    $TimeoutSec -eq 180
                }
                Should -Invoke Invoke-AvmTerraformInit -Exactly 1 -ParameterFilter {
                    [bool]$PreserveDependencySelections -and $Label -ceq 'terraform init (unit-test provider dependencies retry)'
                }
                Should -Invoke Write-AvmLog -Exactly 1 -ParameterFilter {
                    $Level -ceq 'Warning' -and $Message -like '*terraform get timed out*seeded modules*'
                }
            }
        }

        It 'falls back to terraform init when terraform get times out without seeded modules' {
            $script:fixture.Options.EnvVars['AVM_TEST_INSPECTION_JSON'] = "Providers required by configuration:`n."
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                param($Fixture)
                Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                    throw [System.TimeoutException]::new('terraform get timed out')
                } -ParameterFilter { $ArgumentList[0] -ceq 'get' }
                Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                    [pscustomobject]@{ ExitCode = 0; StdOut = "Providers required by configuration:`n."; StdErr = '' }
                } -ParameterFilter { $ArgumentList[0] -ceq 'providers' }
                Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                    [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
                }
                Mock Invoke-AvmTerraformInit -ModuleName Avm.Authoring {}
                Mock Write-AvmLog -ModuleName Avm.Authoring
                @(Get-AvmTerraformUnitTestProviderSource -Path $Fixture.Child `
                        -ModuleTargets $Fixture.Targets -Options $Fixture.Options) | Should -HaveCount 0
                Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                    $ArgumentList -join '|' -ceq 'get|-no-color' -and [bool]$RetryNetworkFailure -and
                    $TimeoutSec -eq 180
                }
                Should -Invoke Invoke-AvmTerraformInit -Exactly 1 -ParameterFilter {
                    [bool]$PreserveDependencySelections -and $Label -ceq 'terraform init (unit-test provider dependencies retry)'
                }
                Should -Invoke Write-AvmLog -Exactly 1 -ParameterFilter {
                    $Level -ceq 'Warning' -and $Message -like '*terraform get timed out*seeded modules: 0*'
                }
            }
        }

        It 'falls back to terraform init when terraform get exits abruptly' {
            $script:fixture.Options.EnvVars['AVM_TEST_INSPECTION_JSON'] = "Providers required by configuration:`n."
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                param($Fixture)
                Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                    throw [System.Exception]::new('terraform get failed with exit code -1073741510')
                } -ParameterFilter { $ArgumentList[0] -ceq 'get' }
                Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                    [pscustomobject]@{ ExitCode = 0; StdOut = "Providers required by configuration:`n."; StdErr = '' }
                } -ParameterFilter { $ArgumentList[0] -ceq 'providers' }
                Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                    [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
                }
                Mock Invoke-AvmTerraformInit -ModuleName Avm.Authoring {}
                Mock Write-AvmLog -ModuleName Avm.Authoring
                @(Get-AvmTerraformUnitTestProviderSource -Path $Fixture.Child `
                        -ModuleTargets $Fixture.Targets -Options $Fixture.Options) | Should -HaveCount 0
                Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                    $ArgumentList -join '|' -ceq 'get|-no-color' -and [bool]$RetryNetworkFailure
                }
                Should -Invoke Invoke-AvmTerraformInit -Exactly 1 -ParameterFilter {
                    [bool]$PreserveDependencySelections -and $Label -ceq 'terraform init (unit-test provider dependencies retry)'
                }
                Should -Invoke Write-AvmLog -Exactly 1 -ParameterFilter {
                    $Level -ceq 'Warning' -and $Message -like '*terraform get exited abruptly*seeded modules: 0*'
                }
            }
        }

        It 'rejects a missing inspection scope before native work: <Shape>' -TestCases @(
            @{ Shape = 'absent' }
            @{ Shape = 'null'; Value = $null }
            @{ Shape = 'blank'; Value = ' ' }
        ) {
            param($Shape, $Value)
            if ($Shape -ceq 'absent') {
                $script:fixture.Options.PSObject.Properties.Remove('InspectionRoot')
            }
            else {
                $script:fixture.Options.InspectionRoot = $Value
            }
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                param($Fixture)
                { Get-AvmTerraformUnitTestProviderSource -Path $Fixture.Child `
                        -ModuleTargets $Fixture.Targets -Options $Fixture.Options } |
                    Should -Throw '*requires an owned temporary InspectionRoot*'
                Should -Invoke Invoke-AvmProcess -Exactly 0
                Should -Invoke Invoke-AvmTerraformInit -Exactly 0
            }
        }

        It 'accepts CRLF and nonbreaking-space indentation' {
            $text = "Providers required by configuration:`r`n.`r`n" +
            "`u{2514}`u{2500}`u{2500} module.child`r`n" +
            "`u{00a0}`u{00a0}`u{00a0}`u{00a0}`u{2514}`u{2500}`u{2500} provider[registry.terraform.io/hashicorp/random]`r`n"
            InModuleScope Avm.Authoring -Parameters @{ Text = $text } {
                param($Text)
                @(ConvertFrom-AvmTerraformProviderTree -Text $Text -Path 'target') |
                    Should -Be @('registry.terraform.io/hashicorp/random')
            }
        }

        It 'surfaces a redundant empty configuration without permitting other diagnostics: <Diagnostic>' -ForEach @(
            @{ Diagnostic = ''; Repair = $false; Accept = $true }
            @{ Diagnostic = 'Warning: Missing required provider configuration'; Repair = $true; Accept = $true }
            @{ Diagnostic = 'Warning: Missing required provider configuration'; Repair = $false; Accept = $false }
            @{ Diagnostic = 'Warning: Unknown alias'; Repair = $true; Accept = $false }
            @{ Diagnostic = 'Error: Provider type mismatch'; Repair = $true; Accept = $false }
        ) {
            $text = "Providers required by configuration:`n.`n" +
            "`u{2514}`u{2500}`u{2500} provider[registry.terraform.io/azure/modtm]`n`n" +
            "Warning: Redundant empty provider block`n$Diagnostic`n"
            InModuleScope Avm.Authoring -Parameters @{ Text = $text; Repair = $Repair; Accept = $Accept; Diagnostic = $Diagnostic } {
                param($Text, $Repair, $Accept, $Diagnostic)
                Mock Write-AvmLog
                $warnings = @{}
                if ($Accept) {
                    @(ConvertFrom-AvmTerraformProviderTree -Text $Text -Path target `
                            -AllowMissingProviderConfiguration:$Repair -ProviderWarnings $warnings) |
                        Should -Be @('registry.terraform.io/azure/modtm')
                    Should -Invoke Write-AvmLog -Exactly 1 -ParameterFilter { $Level -ceq 'Warning' }
                    $warnings.ContainsKey('target') | Should -Be ($Diagnostic -ne '')
                }
                else {
                    { ConvertFrom-AvmTerraformProviderTree -Text $Text -Path target `
                            -AllowMissingProviderConfiguration:$Repair -ProviderWarnings $warnings } |
                        Should -Throw -ExceptionType ([AvmConfigurationException])
                    Should -Invoke Write-AvmLog -Exactly 0 -ParameterFilter { $Level -ceq 'Warning' }
                }
            }
        }

        It 'fails before Terraform for potentially stateful or uninspectable configuration: <Shape>' -TestCases @(
            @{ Shape = 'inline backend'; File = 'main.tf'; Text = 'terraform { backend "azurerm" {} }' }
            @{ Shape = 'backend separated by comments'; File = 'backend.tf'; Text = 'terraform { backend /* preserve */ "azurerm" {} }' }
            @{ Shape = 'cloud execution'; File = 'main.tf'; Text = "terraform { cloud # authored`n { organization = `"example`" } }" }
            @{ Shape = 'state store'; File = 'main.tf'; Text = 'terraform { state_store "azure" "example" {} }' }
            @{ Shape = 'state-store provider'; File = 'main.tf'; Text = 'terraform { state_store_provider "azure" {} }' }
            @{ Shape = 'unterminated HCL comment'; File = 'main.tf'; Text = 'locals { value = /*' }
            @{ Shape = 'JSON backend'; File = 'main.tf.json'; Text = '{"terraform":{"backend":{"azurerm":{}}}}' }
            @{ Shape = 'JSON cloud'; File = 'main.tf.json'; Text = '{"terraform":{"cloud":{"organization":"example"}}}' }
            @{ Shape = 'JSON provider'; File = 'main.tf.json'; Text = '{"provider":{"modtm":{}}}' }
            @{ Shape = 'JSON requirements'; File = 'main.tf.json'; Text = '{"terraform":{"required_providers":{}}}' }
            @{ Shape = 'JSON module'; File = 'main.tf.json'; Text = '{"locals":{},"module":{"remote":{"source":"Azure/example/azurerm"}}}' }
            @{ Shape = 'malformed JSON'; File = 'main.tf.json'; Text = '{"locals":' }
            @{ Shape = 'JSON comments'; File = 'main.tf.json'; Text = '{"locals":{/* comment */}}' }
            @{ Shape = 'JSON trailing comma'; File = 'main.tf.json'; Text = '{"locals":{},}' }
            @{ Shape = 'nonobject JSON'; File = 'main.tf.json'; Text = '[]' }
            @{ Shape = 'nonobject locals'; File = 'main.tf.json'; Text = '{"locals":null}' }
            @{ Shape = 'malformed locals array'; File = 'main.tf.json'; Text = '{"locals":[{},null]}' }
            @{ Shape = 'miscased locals'; File = 'main.tf.json'; Text = '{"Locals":{}}' }
            @{ Shape = 'JSON test'; File = 'root.tftest.json'; Text = '{}' }
        ) {
            param($File, $Text)
            Set-Content -LiteralPath (Join-Path $script:fixture.Child $File) -Value $Text -Encoding utf8NoBOM
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                param($Fixture)
                { Get-AvmTerraformUnitTestProviderSource -Path $Fixture.Child `
                        -ModuleTargets $Fixture.Targets -Options $Fixture.Options } |
                    Should -Throw '*review*'
                Should -Invoke Invoke-AvmProcess -Exactly 0
                Should -Invoke Invoke-AvmTerraformInit -Exactly 0
                $Fixture.Options.InspectionRoot | Should -Not -Exist
            }
        }

        It 'ignores remote-state words in comments and strings' {
            Set-Content -LiteralPath (Join-Path $script:fixture.Child 'main.tf') -Encoding utf8NoBOM -Value @'
locals = {
  # backend
  // state_store is not a declaration in this comment.
  /* cloud is not a declaration in this comment. */
  # The quoted map key below is not a backend declaration.
  "state_key" = "value"
  state_hint = "cloud { organization = example }"
}
'@
            $script:fixture.Options.EnvVars['AVM_TEST_INSPECTION_JSON'] = "Providers required by configuration:`n."
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                param($Fixture)
                @(Get-AvmTerraformUnitTestProviderSource -Path $Fixture.Child `
                        -ModuleTargets $Fixture.Targets -Options $Fixture.Options) | Should -HaveCount 0
                Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter { $ArgumentList[0] -ceq 'get' }
                Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter { $ArgumentList[0] -ceq 'providers' }
                Should -Invoke Invoke-AvmTerraformInit -Exactly 0
            }
        }

        It 'inspects an empty Terraform file without treating it as remote state' {
            [System.IO.File]::WriteAllText(
                (Join-Path $script:fixture.Child 'main.tf'), '', [System.Text.UTF8Encoding]::new($false))
            $script:fixture.Options.EnvVars['AVM_TEST_INSPECTION_JSON'] = "Providers required by configuration:`n."
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                param($Fixture)
                @(Get-AvmTerraformUnitTestProviderSource -Path $Fixture.Child `
                        -ModuleTargets $Fixture.Targets -Options $Fixture.Options) | Should -HaveCount 0
                Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter { $ArgumentList[0] -ceq 'get' }
                Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter { $ArgumentList[0] -ceq 'providers' }
                Should -Invoke Invoke-AvmTerraformInit -Exactly 0
            }
        }

        It 'inspects providers with <Shape> without changing JSON' -TestCases @(
            @{ Shape = 'locals-only region data'; Json = '{"locals":{"geo_codes_by_name":{"eastus":"US"}}}' }
            @{ Shape = 'locals-only block arrays'; Json = '{"locals":[{"region":"eastus"},{"code":"${local.region}"}]}' }
            @{ Shape = 'provider-like local values'; Json = '{"locals":{"terraform":{"backend":{}},"provider":{"modtm":{}}}}' }
            @{ Shape = 'an empty JSON configuration'; Json = '{}' }
            @{ Shape = 'multiple locals-only files'; Json = '{"locals":{}}'; AdditionalJson = '{"locals":{"region":"eastus"}}' }
        ) {
            param($Json, $AdditionalJson)
            $path = Join-Path $script:fixture.Child 'locals.geo.codes.tf.json'
            [System.IO.File]::WriteAllText($path, "$Json`r`n", [System.Text.UTF8Encoding]::new($false))
            $bytes = [System.IO.File]::ReadAllBytes($path)
            if ($AdditionalJson) {
                Set-Content -LiteralPath (Join-Path $script:fixture.Child 'locals.extra.tf.json') `
                    -Value $AdditionalJson -Encoding utf8NoBOM
            }
            $script:fixture.Options.EnvVars['AVM_TEST_INSPECTION_JSON'] = "Providers required by configuration:`n."
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                param($Fixture)
                @(Get-AvmTerraformUnitTestProviderSource -Path $Fixture.Child `
                        -ModuleTargets $Fixture.Targets -Options $Fixture.Options) | Should -HaveCount 0
                Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter { $ArgumentList[0] -ceq 'get' }
                Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter { $ArgumentList[0] -ceq 'providers' }
                Should -Invoke Invoke-AvmTerraformInit -Exactly 0
            }
            [System.IO.File]::ReadAllBytes($path) | Should -Be $bytes
        }

        It 'does not access an initialized backend even when its declaration was removed' {
            $directory = Join-Path $script:fixture.Child '.terraform'
            $null = New-Item -ItemType Directory -Path $directory -Force
            Set-Content -LiteralPath (Join-Path $directory 'terraform.tfstate') -Value '{}' -Encoding utf8NoBOM
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                param($Fixture)
                { Get-AvmTerraformUnitTestProviderSource -Path $Fixture.Child `
                        -ModuleTargets $Fixture.Targets -Options $Fixture.Options } |
                    Should -Throw '*initialized backend requires review*'
                Should -Invoke Invoke-AvmProcess -Exactly 0
                Should -Invoke Invoke-AvmTerraformInit -Exactly 0
            }
        }

        It 'validates default-directory and root test targets before installing dependencies' -TestCases @(
            @{ Directory = '' }
            @{ Directory = 'tests' }
        ) {
            param($Directory)
            $directoryPath = Join-Path $script:fixture.Child $Directory
            $null = New-Item -ItemType Directory -Path $directoryPath -Force
            Set-Content -LiteralPath (Join-Path $directoryPath 'selected.tftest.hcl') -Value '' -Encoding utf8NoBOM
            Mock Get-AvmTerraformUnitTestInspection -ModuleName Avm.Authoring {
                throw [System.InvalidOperationException]::new('unknown test target')
            }
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                param($Fixture)
                { Get-AvmTerraformUnitTestProviderSource -Path $Fixture.Child `
                        -ModuleTargets $Fixture.Targets -Options $Fixture.Options } |
                    Should -Throw '*unknown test target*'
                Should -Invoke Get-AvmTerraformUnitTestInspection -Exactly 1 -ParameterFilter {
                    $Scope.Owner.Path -ceq $Fixture.Child -and
                    $ModuleTargets.Count -eq $Fixture.Targets.Count
                }
                Should -Invoke Invoke-AvmProcess -Exactly 0
                Should -Invoke Invoke-AvmTerraformInit -Exactly 0
            }
        }

        It 'propagates dependency installation failure without reading provider requirements' {
            Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                throw [System.InvalidOperationException]::new('module installation failed')
            } -ParameterFilter { $ArgumentList[0] -ceq 'get' }
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                param($Fixture)
                { Get-AvmTerraformUnitTestProviderSource -Path $Fixture.Child `
                        -ModuleTargets $Fixture.Targets -Options $Fixture.Options } |
                    Should -Throw '*module installation failed*'
                Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter { $ArgumentList[0] -ceq 'get' }
                Should -Invoke Invoke-AvmTerraformInit -Exactly 0
                Should -Invoke Invoke-AvmProcess -Exactly 0 -ParameterFilter { $ArgumentList[0] -ceq 'providers' }
            }
        }

        It 'isolates dependency inspection arguments without changing the caller environment' {
            Set-Content -LiteralPath (Join-Path $script:fixture.Child 'main.tf') -Encoding utf8NoBOM `
                -Value 'module "backend" { source = "../backend" }'
            foreach ($name in @('TF_DATA_DIR', 'TF_CLI_ARGS', 'TF_CLI_ARGS_init', 'TF_CLI_ARGS_get', 'TF_CLI_ARGS_providers', 'GIT_DIR')) {
                $script:fixture.Options.EnvVars[$name] = 'authored'
            }
            $script:fixture.Options.EnvVars['AVM_TEST_INSPECTION_JSON'] = "Providers required by configuration:`n."
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                param($Fixture)
                @(Get-AvmTerraformUnitTestProviderSource -Path $Fixture.Child `
                        -ModuleTargets $Fixture.Targets -Options $Fixture.Options) | Should -HaveCount 0
                Should -Invoke Invoke-AvmProcess -Exactly 2 -ParameterFilter {
                    $EnvVars.TF_DATA_DIR.StartsWith($Fixture.Options.InspectionRoot + [IO.Path]::DirectorySeparatorChar) -and
                    $null -eq $EnvVars.TF_CLI_ARGS -and
                    $null -eq $EnvVars.TF_CLI_ARGS_init -and $null -eq $EnvVars.TF_CLI_ARGS_get -and
                    $null -eq $EnvVars.TF_CLI_ARGS_providers -and
                    $null -eq $EnvVars.GIT_DIR
                }
                $Fixture.Options.EnvVars.TF_DATA_DIR | Should -BeExactly 'authored'
                $Fixture.Options.EnvVars.TF_CLI_ARGS_init | Should -BeExactly 'authored'
                $Fixture.Options.EnvVars.TF_CLI_ARGS_get | Should -BeExactly 'authored'
                $Fixture.Options.EnvVars.GIT_DIR | Should -BeExactly 'authored'
            }
        }

        It 'restores the original lock or its absence after inspection: <ExistingLock>, <Failure>' -TestCases @(
            @{ ExistingLock = $true; Failure = $false }
            @{ ExistingLock = $false; Failure = $false }
            @{ ExistingLock = $true; Failure = $true }
            @{ ExistingLock = $false; Failure = $true }
            @{ ExistingLock = $true; Failure = $false; EmptyLock = $true }
        ) {
            param($ExistingLock, $Failure, $EmptyLock = $false)
            $lockPath = Join-Path $script:fixture.Child '.terraform.lock.hcl'
            [byte[]]$original = @(1, 2, 3, 13, 10)
            if ($EmptyLock) { $original = @() }
            if ($ExistingLock) {
                [System.IO.File]::WriteAllBytes($lockPath, $original)
                $null = New-Item -ItemType Directory -Path (
                    Join-Path -Path $script:fixture.Child -ChildPath '.terraform' -AdditionalChildPath 'providers') -Force
            }
            $script:fixture.Options.EnvVars['AVM_TEST_FAIL_GET'] = $Failure
            $script:fixture.Options.EnvVars['AVM_TEST_INSPECTION_JSON'] = "Providers required by configuration:`n."
            $manifestPath = Join-Path -Path $script:fixture.Child -ChildPath '.terraform' -AdditionalChildPath 'modules', 'modules.json'
            $null = New-Item -ItemType Directory -Path (Split-Path -Parent $manifestPath) -Force
            $manifestBytes = [System.Text.Encoding]::UTF8.GetBytes(
                "{`r`n  `"Modules`": [{`"Key`":`"`",`"Dir`":`".`"},{`"Key`":`"published`",`"Dir`":`".terraform/modules/published`",`"Source`":`"Azure/example/azurerm`",`"Version`":`"0.1.0`"}]`r`n}`r`n")
            [System.IO.File]::WriteAllBytes($manifestPath, $manifestBytes)
            Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                Set-Content -LiteralPath (Join-Path $WorkingDirectory '.terraform.lock.hcl') -Value 'updated lock'
                $directory = Join-Path $EnvVars.TF_DATA_DIR 'modules'
                $null = New-Item -ItemType Directory -Path $directory -Force
                Set-Content -LiteralPath (Join-Path $directory 'modules.json') -Value '{"Modules":[]}'
                if ($EnvVars.AVM_TEST_FAIL_GET) {
                    throw [System.InvalidOperationException]::new('module installation failed')
                }
            } -ParameterFilter { $ArgumentList[0] -ceq 'get' }
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture; Failure = $Failure } {
                param($Fixture, $Failure)
                if ($Failure) {
                    { Get-AvmTerraformUnitTestProviderSource -Path $Fixture.Child `
                            -ModuleTargets $Fixture.Targets -Options $Fixture.Options } |
                        Should -Throw '*module installation failed*'
                    Should -Invoke Invoke-AvmProcess -Exactly 0 -ParameterFilter { $ArgumentList[0] -ceq 'providers' }
                }
                else {
                    @(Get-AvmTerraformUnitTestProviderSource -Path $Fixture.Child `
                            -ModuleTargets $Fixture.Targets -Options $Fixture.Options) | Should -HaveCount 0
                }
            }
            if ($ExistingLock) {
                Test-Path -LiteralPath $lockPath | Should -BeTrue
                [System.IO.File]::ReadAllBytes($lockPath) | Should -Be $original
            }
            else {
                Test-Path -LiteralPath $lockPath | Should -BeFalse
            }
            [System.IO.File]::ReadAllBytes($manifestPath) | Should -Be $manifestBytes
        }

        It 'initializes locked providers only when absent, preserving isolation: <Failure>' -TestCases @(
            @{ Failure = $false }
            @{ Failure = $true }
        ) {
            param($Failure)
            $lockPath = Join-Path $script:fixture.Child '.terraform.lock.hcl'
            [byte[]]$original = @(0, 13, 10, 255)
            [System.IO.File]::WriteAllBytes($lockPath, $original)
            $script:fixture.Options.EnvVars['AVM_TEST_FAIL_INIT'] = $Failure
            $script:fixture.Options.EnvVars['AVM_TEST_INSPECTION_JSON'] = "Providers required by configuration:`n."
            Mock Invoke-AvmTerraformInit -ModuleName Avm.Authoring {
                Set-Content -LiteralPath (Join-Path $WorkingDirectory '.terraform.lock.hcl') -Value 'updated lock'
                $null = New-Item -ItemType Directory -Path (Join-Path $EnvVars.TF_DATA_DIR 'providers') -Force
                if ($EnvVars.AVM_TEST_FAIL_INIT) {
                    throw [System.InvalidOperationException]::new('locked initialization failed')
                }
            }
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture; Failure = $Failure } {
                param($Fixture, $Failure)
                $inspect = {
                    Get-AvmTerraformUnitTestProviderSource -Path $Fixture.Child `
                        -ModuleTargets $Fixture.Targets -Options $Fixture.Options
                }
                if ($Failure) { $inspect | Should -Throw '*locked initialization failed*' }
                else { & $inspect }
                Should -Invoke Invoke-AvmTerraformInit -Exactly 1 -ParameterFilter {
                    $TerraformPath -ceq $Fixture.Options.TerraformPath -and
                    $WorkingDirectory -ceq $Fixture.Child -and
                    $EnvVars.TF_DATA_DIR.StartsWith($Fixture.Options.InspectionRoot + [IO.Path]::DirectorySeparatorChar) -and
                    [bool]$BackendFalse -and [bool]$NoColor -and [bool]$PreserveDependencySelections
                }
                Should -Invoke Invoke-AvmProcess -Exactly 0 -ParameterFilter { $ArgumentList[0] -ceq 'get' }
                Should -Invoke Invoke-AvmProcess -Exactly $(if ($Failure) { 0 } else { 1 }) `
                    -ParameterFilter { $ArgumentList[0] -ceq 'providers' }
            }
            [System.IO.File]::ReadAllBytes($lockPath) | Should -Be $original
            Test-Path -LiteralPath (Join-Path $script:fixture.Child '.terraform') | Should -BeFalse
        }

        It 'accepts an empty configuration tree without including state requirements' {
            InModuleScope Avm.Authoring {
                @(ConvertFrom-AvmTerraformProviderTree `
                    -Text "Providers required by configuration:`n.`n`nProviders required by state:`nprovider[registry.terraform.io/hashicorp/random]" `
                    -Path 'target') | Should -HaveCount 0
            }
        }

        It 'leaves <TargetName> initialization data unchanged: <ExistingData>, <Failure>' -TestCases @(
            foreach ($targetName in @('root', 'setup')) {
                foreach ($existingData in @($false, $true)) {
                    foreach ($failure in @('none', 'get', 'providers')) {
                        @{ TargetName = $targetName; ExistingData = $existingData; Failure = $failure }
                    }
                }
            }
        ) {
            param($TargetName, $ExistingData, $Failure)
            if ($TargetName -ceq 'setup') {
                $script:fixture.Child = Join-Path -Path $script:fixture.Child -ChildPath 'tests' -AdditionalChildPath 'unit', 'setup'
                $script:fixture.Targets[1].Path = $script:fixture.Child
                $null = New-Item -ItemType Directory -Path $script:fixture.Child -Force
            }
            $data = Join-Path $script:fixture.Child '.terraform'
            $lockPath = Join-Path $script:fixture.Child '.terraform.lock.hcl'
            [byte[]]$lockBytes = @(0, 13, 10, 255)
            $original = @{}
            if ($ExistingData) {
                [System.IO.File]::WriteAllBytes($lockPath, $lockBytes)
                foreach ($relative in @('modules/modules.json', 'providers/existing/provider.bin')) {
                    $path = Join-Path $data $relative
                    $null = New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force
                    [System.IO.File]::WriteAllBytes($path, [byte[]]@(0, 13, 10, 255))
                    $original[$path] = (Get-FileHash -LiteralPath $path).Hash
                }
            }
            $script:fixture.Options.EnvVars['AVM_TEST_FAILURE'] = $Failure
            Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                $directory = Join-Path $EnvVars.TF_DATA_DIR 'modules'
                $null = New-Item -ItemType Directory -Path $directory -Force
                Set-Content -LiteralPath (Join-Path $directory 'modules.json') -Value '{"Modules":[{"Key":"","Dir":"."}]}'
                [System.IO.File]::WriteAllBytes((Join-Path $EnvVars.TF_DATA_DIR 'provider.bin'), [byte[]]@(1, 2, 3))
                Set-Content -LiteralPath (Join-Path $WorkingDirectory '.terraform.lock.hcl') -Value 'temporary lock'
                if ($EnvVars.AVM_TEST_FAILURE -ceq 'get') {
                    throw [System.InvalidOperationException]::new('inspection get failed')
                }
            } -ParameterFilter { $ArgumentList[0] -ceq 'get' }
            Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                if ($EnvVars.AVM_TEST_FAILURE -ceq 'providers') {
                    throw [System.InvalidOperationException]::new('inspection providers failed')
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = "Providers required by configuration:`n."; StdErr = '' }
            }
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture; Failure = $Failure } {
                param($Fixture, $Failure)
                $inspect = {
                    Get-AvmTerraformUnitTestProviderSource -Path $Fixture.Child `
                        -ModuleTargets $Fixture.Targets -Options $Fixture.Options
                }
                if ($Failure -ceq 'none') { & $inspect }
                else { $inspect | Should -Throw "*inspection $Failure failed*" }
                Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                    $ArgumentList -join '|' -ceq 'get|-no-color' -and
                    $WorkingDirectory -ceq $Fixture.Child -and
                    $EnvVars.TF_DATA_DIR.StartsWith($Fixture.Options.InspectionRoot + [IO.Path]::DirectorySeparatorChar)
                }
                Should -Invoke Invoke-AvmProcess -Exactly $(if ($Failure -ceq 'get') { 0 } else { 1 }) `
                    -ParameterFilter { $ArgumentList[0] -ceq 'providers' }
                Should -Invoke Invoke-AvmTerraformInit -Exactly 0
            }
            if ($ExistingData) {
                [System.IO.File]::ReadAllBytes($lockPath) | Should -Be $lockBytes
                @(Get-ChildItem -LiteralPath $data -Recurse -File).Count | Should -Be $original.Count
                foreach ($path in $original.Keys) {
                    (Get-FileHash -LiteralPath $path).Hash | Should -BeExactly $original[$path]
                }
            }
            else {
                Test-Path -LiteralPath $lockPath | Should -BeFalse
                Test-Path -LiteralPath $data | Should -BeFalse
            }
        }

        It 'rejects incomplete or unfamiliar tree output: <Shape>' -TestCases @(
            @{ Shape = 'no configuration header'; Text = '.' }
            @{ Shape = 'no root'; Text = 'Providers required by configuration:' }
            @{ Shape = 'unknown node'; Text = "Providers required by configuration:`n.`n    unexpected.node" }
            @{ Shape = 'incorrect depth'; Text = "Providers required by configuration:`n.`n  provider[registry.terraform.io/hashicorp/random]" }
            @{ Shape = 'invalid address'; Text = "Providers required by configuration:`n.`n    provider[random]" }
            @{ Shape = 'unexpected run'; Text = "Providers required by configuration:`n.`n    run.other" }
        ) {
            param($Text)
            InModuleScope Avm.Authoring -Parameters @{ Text = $Text } {
                param($Text)
                { ConvertFrom-AvmTerraformProviderTree -Text $Text -Path 'target' } |
                    Should -Throw '*Cannot inspect provider dependencies*'
            }
        }

        It 'matches declared provider sources and inferred HashiCorp names without unrelated mocks' {
            InModuleScope Avm.Authoring {
                $result = @(Get-AvmTerraformUnitTestMockProviderName `
                    -ProviderNames @('azapi', 'azapi.alternate', 'random', 'time', 'custom') `
                    -RequiredProviders @{
                        azapi = @{ source = 'Azure/azapi' }
                        custom = @{ source = 'example.com/team/custom' }
                    } `
                    -ProviderSources @(
                        'registry.terraform.io/azure/azapi',
                        'registry.terraform.io/hashicorp/random',
                        'example.com/team/custom'
                    ))
                $result | Should -Be @('azapi', 'azapi.alternate', 'random', 'custom')
            }
        }

        It 'never infers a HashiCorp source for a transitive ModTM mock' {
            InModuleScope Avm.Authoring {
                { Get-AvmTerraformUnitTestMockProviderName -ProviderNames @('modtm') -RequiredProviders @{} `
                        -ProviderSources @('registry.terraform.io/azure/modtm') } |
                    Should -Throw '*proven explicit Azure/modtm source*'
                @(Get-AvmTerraformUnitTestMockProviderName -ProviderNames @('modtm') -RequiredProviders @{} `
                        -ProviderSources @('registry.terraform.io/hashicorp/modtm')) | Should -HaveCount 0
            }
        }

        It 'groups configuration providers by their direct module call without tests or state' {
            InModuleScope Avm.Authoring {
                $text = "Providers required by configuration:`n.`n" +
                "`u{251c}`u{2500}`u{2500} module.published`n" +
                "`u{2502}   `u{2514}`u{2500}`u{2500} module.interfaces`n" +
                "`u{2502}       `u{2514}`u{2500}`u{2500} provider[registry.terraform.io/azure/modtm] 0.3.5`n" +
                "`u{251c}`u{2500}`u{2500} test.tests/other`n" +
                "`u{2502}   `u{2514}`u{2500}`u{2500} provider[registry.terraform.io/hashicorp/random]`n" +
                "`u{2514}`u{2500}`u{2500} provider[registry.terraform.io/azure/azapi]`n"
                $modules = @{}
                $sources = @(ConvertFrom-AvmTerraformProviderTree -Text $text -Path target -ModuleProviderSources $modules)
                $sources | Should -HaveCount 2
                $modules.Keys | Should -Be @('published')
                @($modules.published) | Should -Be @('registry.terraform.io/azure/modtm')
            }
        }
    }

Context 'literal source-backed client defaults' {
            BeforeEach {
                $script:sourceRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
                $script:sourceDir = Join-Path $script:sourceRoot 'tests' 'mocks'
                $null = New-Item -ItemType Directory -Path $script:sourceDir -Force
                Set-Content -LiteralPath (Join-Path $script:sourceDir 'client.tfmock.hcl') -Encoding utf8NoBOM `
                    -Value 'mock_data "azapi_client_config" { defaults = { subscription_id = "11111111-1111-1111-1111-111111111111" } }'
                $script:fixture.Options.EnvVars['AVM_TEST_INSPECTION_JSON'] =
                    '{"mptf":{"attributes":{}},"mock_data":[{"mptf":{"block_labels":["azapi_client_config"],"attributes":{"defaults":{"subscription_id":"11111111-1111-1111-1111-111111111111","tenant_id":"22222222-2222-2222-2222-222222222222"}}}}]}'
                Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                    $json = $EnvVars.AVM_TEST_INSPECTION_JSON
                    if ($json -ne 'not JSON') {
                        $metadata = ConvertFrom-Json -InputObject $json -AsHashtable
                        $content = [System.IO.File]::ReadAllText((Join-Path $WorkingDirectory 'source.tftest.hcl'))
                        $metadata.mptf.range = @{
                            start_line = 1
                            end_line = @($content.TrimEnd() -split '\r?\n').Count
                        }
                        $json = ConvertTo-Json -InputObject $metadata -Depth 30 -Compress
                    }
                    [pscustomobject]@{ ExitCode = 0; StdOut = $json; StdErr = '' }
                }
            }

            It 'reflects local source defaults natively without changing their original bytes' {
                $file = Join-Path $script:sourceDir 'client.tfmock.hcl'
                $bytes = [System.IO.File]::ReadAllBytes($file)
                InModuleScope Avm.Authoring -Parameters @{ Root = $script:sourceRoot; Options = $script:fixture.Options } {
                    param($Root, $Options)
                    $defaults = Get-AvmTerraformSourceMockClientDefault -Source 'tests/mocks' -ModuleRoot $Root -Path fixture -Options $Options
                    $defaults.subscription_id | Should -BeExactly '11111111-1111-1111-1111-111111111111'
                    $defaults.tenant_id | Should -BeExactly '22222222-2222-2222-2222-222222222222'
                    Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                        $ArgumentList[0] -ceq 'debug' -and $ArgumentList -ccontains 'source.tftest.hcl' -and
                        $ArgumentList[-1] -ceq 'data.test_file.this.result.mock_providers.azapi'
                    }
                }
                [System.IO.File]::ReadAllBytes($file) | Should -Be $bytes
            }

            It 'rejects unsafe or missing source paths before invoking the parser: <Source>' -TestCases @(
                @{ Source = '../outside' }
                @{ Source = 'missing' }
                @{ Source = '${var.source}' }
                @{ Source = 'https://example.com/mocks' }
            ) {
                param($Source)
                {
                    InModuleScope Avm.Authoring -Parameters @{ Root = $script:sourceRoot; Options = $script:fixture.Options; Source = $Source } {
                        param($Root, $Options, $Source)
                        Get-AvmTerraformSourceMockClientDefault -Source $Source -ModuleRoot $Root -Path fixture -Options $Options
                    }
                } | Should -Throw '*Cannot automatically migrate unit test*'
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
            }

            It 'retains explicit rejection for ambiguous source metadata: <Shape>' -TestCases @(
                @{ Shape = 'computed'; Json = '{"mptf":{"attributes":{}},"mock_data":[{"mptf":{"block_labels":["azapi_client_config"],"attributes":{"defaults":"${var.defaults}"}}}]}' }
                @{ Shape = 'duplicate'; Json = '{"mptf":{"attributes":{}},"mock_data":[{"mptf":{"block_labels":["azapi_client_config"],"attributes":{"defaults":{}}}},{"mptf":{"block_labels":["azapi_client_config"],"attributes":{"defaults":{}}}}]}' }
                @{ Shape = 'override'; Json = '{"mptf":{"attributes":{}},"override_data":[]}' }
                @{ Shape = 'malformed'; Json = '{"mptf":{"attributes":{}},"mock_data":[{}]}' }
                @{ Shape = 'invalid JSON'; Json = 'not JSON' }
            ) {
                param($Json)
                $script:fixture.Options.EnvVars['AVM_TEST_INSPECTION_JSON'] = $Json
                {
                    InModuleScope Avm.Authoring -Parameters @{ Root = $script:sourceRoot; Options = $script:fixture.Options } {
                        param($Root, $Options)
                        Get-AvmTerraformSourceMockClientDefault -Source 'tests/mocks' -ModuleRoot $Root -Path fixture -Options $Options
                    }
                } | Should -Throw '*source-based mock*'
            }
        }

Context 'migration decisions' {
        BeforeEach {
            Mock Get-AvmTerraformUnitTestInspection -ModuleName Avm.Authoring { $Scope.Inspection }
            Mock Get-AvmTerraformUnitTestRequiredProvider -ModuleName Avm.Authoring {
                @{ azapi = @{ source = 'Azure/azapi' } }
            }
            Mock Get-AvmTerraformUnitTestProviderSource -ModuleName Avm.Authoring {
                @('registry.terraform.io/azure/azapi')
            }
        }

        It 'migrates newly required root and child locations with selected-file cleanup' {
            Invoke-UnitMigrationFixture -Fixture $script:fixture
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                param($Fixture)
                Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                    $ArgumentList[0] -eq 'transform' -and
                    $ArgumentList[2] -ceq $Fixture.Root -and
                    $ArgumentList[4] -ceq $Fixture.Scope.RelativePath -and
                    $ArgumentList[6] -ceq $Fixture.Options.ProfileDirs['unit-test'] -and
                    @(($ArgumentList[8] -replace '^new_location_modules=', '' | ConvertFrom-Json)).Count -eq 2
                }
                Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                    $ArgumentList -join '|' -ceq ('clean-backup|--tf-dir|' + $Fixture.Root +
                        '|--test-file|' + $Fixture.Scope.RelativePath)
                }
            }
        }

        Context 'customized telemetry mocks' {
                BeforeEach {
                    Mock Get-AvmTerraformUnitTestInspection -ModuleName Avm.Authoring { $Scope.Inspection }
                    Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                        [pscustomobject]@{ ExitCode = 0; StdOut = 'true'; StdErr = '' }
                    } -ParameterFilter { $ArgumentList[0] -eq 'debug' }
                    foreach ($target in $script:fixture.Targets) {
                        $script:fixture.Before.modules[$target.Path].variables.location = @{ required = $true }
                    }
                    $script:fixture.After.test.mock_providers.azapi = New-CustomTelemetryMock
                }

                It 'adds a native missing-field patch using <Source> without changing inspected defaults' -TestCases @(
                    @{ Source = 'the synthetic subscription'; Defaults = @{}; Id = '00000000-0000-0000-0000-000000000000' }
                    @{
                        Source = 'an authored subscription'
                        Defaults = @{
                            subscription_id = 'A1111111-1111-1111-1111-111111111111'
                            tenant_id = '${var.authored_tenant}'
                            object_id = '22222222-2222-2222-2222-222222222222'
                        }
                        Id = 'A1111111-1111-1111-1111-111111111111'
                    }
                ) {
                    param($Defaults, $Id)
                    $script:fixture.After.test.mock_providers.azapi = New-CustomTelemetryMock -Defaults $Defaults
                    $before = $script:fixture.After.test | ConvertTo-Json -Depth 20 -Compress
                    Invoke-UnitMigrationFixture -Fixture $script:fixture
                    ($script:fixture.After.test | ConvertTo-Json -Depth 20 -Compress) | Should -BeExactly $before
                    InModuleScope Avm.Authoring -Parameters @{ ResourceId = "/subscriptions/$Id" } {
                        param($ResourceId)
                        Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                            $ArgumentList[0] -eq 'transform' -and
                            $ArgumentList[8] -ceq 'new_location_modules=[]' -and
                            $ArgumentList[10] -ceq ('telemetry_subscription_resource_ids=' +
                                (ConvertTo-Json -InputObject @{ azapi = $ResourceId } -Compress))
                        }
                        Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter { $ArgumentList[0] -eq 'clean-backup' }
                    }
                }

                It 'plans a missing client-config block or defaults object' -TestCases @(
                    @{ Missing = 'block' }
                    @{ Missing = 'defaults' }
                ) {
                    param($Missing)
                    $mock = $script:fixture.After.test.mock_providers.azapi
                    if ($Missing -eq 'block') {
                        $mock.mock_data = @($mock.mock_data[1])
                    }
                    else {
                        $mock.mock_data[0].mptf.attributes.Remove('defaults')
                    }
                    Invoke-UnitMigrationFixture -Fixture $script:fixture
                    Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                        $ArgumentList[0] -eq 'transform' -and
                        $ArgumentList[10] -ceq 'telemetry_subscription_resource_ids={"azapi":"/subscriptions/00000000-0000-0000-0000-000000000000"}'
                    }
                }

                It 'patches semantically empty mocks through the native profile' {
                    $script:fixture.After.test.mock_providers.azapi = @{
                        mptf = @{ is_empty = $true; attributes = @{} }
                    }
                    Invoke-UnitMigrationFixture -Fixture $script:fixture
                    Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                        $ArgumentList[0] -eq 'debug'
                    }
                    Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                        $ArgumentList[0] -eq 'transform' -and
                        $ArgumentList[8] -ceq 'new_location_modules=[]' -and
                        $ArgumentList[10] -ceq 'telemetry_subscription_resource_ids={"azapi":"/subscriptions/00000000-0000-0000-0000-000000000000"}'
                    }
                }

                It 'preserves complete same-name bindings while adding a missing client resource ID' {
                    $script:fixture.After.test.runs.root.mptf.attributes.providers = '{ azapi = azapi }'
                    Invoke-UnitMigrationFixture -Fixture $script:fixture
                    $script:fixture.After.test.runs.root.mptf.attributes.providers | Should -BeExactly '{ azapi = azapi }'
                    Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                        $ArgumentList[0] -eq 'transform' -and
                        $ArgumentList -ccontains 'telemetry_subscription_resource_ids={"azapi":"/subscriptions/00000000-0000-0000-0000-000000000000"}'
                    }
                }

                It 'never overwrites an authored resource ID even when it is null or invalid' -TestCases @(
                    @{ Value = '/subscriptions/33333333-3333-3333-3333-333333333333' }
                    @{ Value = '${var.resource_id}' }
                    @{ Value = $null }
                    @{ Value = 'invalid-authored-value' }
                ) {
                    param($Value)
                    $script:fixture.After.test.mock_providers.azapi =
                        New-CustomTelemetryMock -Defaults @{ subscription_resource_id = $Value }
                    Invoke-UnitMigrationFixture -Fixture $script:fixture
                    Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
                }

                It 'rejects defaults that cannot be merged without replacing authored expressions' -TestCases @(
                    @{ Value = $null }
                    @{ Value = '${var.client_defaults}' }
                    @{ Value = @('not', 'an object') }
                ) {
                    param($Value)
                    $script:fixture.After.test.mock_providers.azapi = New-CustomTelemetryMock -Defaults $Value
                    { Invoke-UnitMigrationFixture -Fixture $script:fixture } | Should -Throw '*defaults must be a statically inspectable object literal*'
                    Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
                }

                It 'rejects subscription IDs that cannot supply a matching resource ID' -TestCases @(
                    @{ Value = $null }
                    @{ Value = '${var.subscription_id}' }
                    @{ Value = '' }
                    @{ Value = 1 }
                    @{ Value = "11111111-1111-1111-1111-111111111111`n" }
                    @{ Value = '/subscriptions/11111111-1111-1111-1111-111111111111' }
                ) {
                    param($Value)
                    $script:fixture.After.test.mock_providers.azapi =
                        New-CustomTelemetryMock -Defaults @{ subscription_id = $Value }
                    { Invoke-UnitMigrationFixture -Fixture $script:fixture } | Should -Throw '*subscription_id is not a literal GUID*'
                    Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
                }

                It 'rejects incomplete customized-mock inspection' -TestCases @(
                    @{ Missing = 'provider metadata' }
                    @{ Missing = 'provider attributes' }
                    @{ Missing = 'data labels' }
                    @{ Missing = 'data attributes' }
                ) {
                    param($Missing)
                    $mock = $script:fixture.After.test.mock_providers.azapi
                    switch ($Missing) {
                        'provider metadata' { $mock.Remove('mptf') }
                        'provider attributes' { $mock.mptf.Remove('attributes') }
                        'data labels' { $mock.mock_data[0].mptf.Remove('block_labels') }
                        'data attributes' { $mock.mock_data[0].mptf.Remove('attributes') }
                    }
                    { Invoke-UnitMigrationFixture -Fixture $script:fixture } | Should -Throw '*invalid AzAPI*'
                }

                It 'does not augment mocks for targets without telemetry' {
                    foreach ($target in $script:fixture.Targets) {
                        $target.Profiles = @('module', 'common')
                    }
                    Invoke-UnitMigrationFixture -Fixture $script:fixture
                    Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
                }

                It 'rejects unsafe binaries or profiles before changing any test file' -TestCases @(
                    @{ Response = 'false' }
                    @{ Response = '{}' }
                    @{ Response = 'null' }
                    @{ Response = 'invalid JSON' }
                ) {
                    param($Response)
                    $script:fixture.Options.EnvVars['AVM_TEST_CAPABILITY_RESPONSE'] = $Response
                    Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                        [pscustomobject]@{ ExitCode = 0; StdOut = $EnvVars['AVM_TEST_CAPABILITY_RESPONSE']; StdErr = '' }
                    } -ParameterFilter { $ArgumentList[0] -eq 'debug' }
                    { Invoke-UnitMigrationFixture -Fixture $script:fixture } | Should -Throw '*label-safe*'
                    Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0 -ParameterFilter {
                        $ArgumentList[0] -in @('transform', 'clean-backup')
                    }
                }

                It 'does not change customized mocks under WhatIf' {
                    Invoke-UnitMigrationFixture -Fixture $script:fixture -WhatIf
                    Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
                }
        }

        Context 'supported AzAPI aliases' {
            BeforeEach {
                foreach ($target in $script:fixture.Targets) {
                    $script:fixture.Before.modules[$target.Path].variables.location = @{ required = $true }
                }
                $script:fixture.After.test.mock_providers.azapi = New-CustomTelemetryMock -Defaults @{
                    subscription_id = '11111111-1111-1111-1111-111111111111'
                    tenant_id = 'default-tenant'
                }
                $script:fixture.After.test.mock_providers['azapi.alternate'] = New-CustomTelemetryMock -Alias alternate -Defaults @{
                    subscription_id = '22222222-2222-2222-2222-222222222222'
                    tenant_id = 'alternate-tenant'
                }
                $script:fixture.After.test.mock_providers.modtm = @{ mptf = @{ is_empty = $true } }
                $script:fixture.After.test.mock_providers.random = @{ mptf = @{ is_empty = $true } }
                Mock Test-AvmTerraformScopedRandomProviderInUse -ModuleName Avm.Authoring { $false }
                Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                    [pscustomobject]@{ ExitCode = 0; StdOut = 'true'; StdErr = '' }
                } -ParameterFilter { $ArgumentList[0] -eq 'debug' }
            }

            It 'accepts an alias-only mock when every run explicitly binds that known alias' {
                $script:fixture.After.test.mock_providers.Remove('azapi')
                $script:fixture.After.test.mock_providers.Remove('modtm')
                foreach ($run in $script:fixture.After.test.runs.Values) {
                    $run.mptf.attributes.providers = '{ azapi = azapi.alternate }'
                }
                Invoke-UnitMigrationFixture -Fixture $script:fixture
            }

            It 'preserves already complete alias bindings and client defaults without a native rewrite' {
                foreach ($name in @('azapi', 'azapi.alternate')) {
                    $script:fixture.After.test.mock_providers[$name].mock_data[0].mptf.attributes.defaults.subscription_resource_id =
                        '/subscriptions/33333333-3333-3333-3333-333333333333'
                }
                $script:fixture.After.test.runs.root.mptf.attributes.providers = '{ azapi = azapi.alternate }'
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
            }

            It 'does not generate an aliased target key when binding inherited defaults' {
                Mock Test-AvmTerraformScopedRandomProviderInUse -ModuleName Avm.Authoring { $true }
                Mock Get-AvmTerraformUnitTestProviderSource -ModuleName Avm.Authoring {
                    @('registry.terraform.io/azure/azapi', 'registry.terraform.io/hashicorp/random')
                }
                Invoke-UnitMigrationFixture -Fixture $script:fixture
            }

            It 'rejects unproven alias metadata before any write: <Invalid>' -TestCases @(
                @{ Invalid = 'address' }
                @{ Invalid = 'alias' }
                @{ Invalid = 'labels' }
                @{ Invalid = 'type' }
                @{ Invalid = 'source'; Expected = '*mock source must be an existing local directory*' }
                @{ Invalid = 'empty' }
            ) {
                param($Invalid, $Expected = '*AzAPI alias*requires literal*')
                $mock = $script:fixture.After.test.mock_providers['azapi.alternate']
                switch ($Invalid) {
                    address { $mock.mptf.block_address = 'mock_provider.azapi' }
                    alias { $mock.mptf.attributes.alias = '${var.alias}' }
                    labels { $mock.mptf.block_labels = @('azapi', 'alternate') }
                    type { $mock.mptf.block_type = 'provider' }
                    source { $mock.mptf.attributes.source = './mocks' }
                    empty { $mock.mptf.is_empty = $true }
                }
                { Invoke-UnitMigrationFixture -Fixture $script:fixture } | Should -Throw $Expected
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
            }
        }

        It 'supplies test locations when telemetry introduces a null default: <InputState>' -TestCases @(
            @{ InputState = 'absent' }
            @{ InputState = 'required' }
            @{ InputState = 'non-null default' }
        ) {
            param($InputState)
            foreach ($target in $script:fixture.Targets) {
                if ($InputState -eq 'required') {
                    $script:fixture.Before.modules[$target.Path].variables.location = @{ required = $true; default = $null }
                }
                elseif ($InputState -eq 'non-null default') {
                    $script:fixture.Before.modules[$target.Path].variables.location = @{ required = $false; default = '"uksouth"' }
                }
                $script:fixture.After.modules[$target.Path].variables.location = @{
                    required = $false
                    type = 'string'
                    default = 'null'
                }
                $script:fixture.After.modules[$target.Path].variables.enable_telemetry = @{ required = $false; default = 'true' }
            }
            Invoke-UnitMigrationFixture -Fixture $script:fixture
            Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -eq 'transform'
            }
        }

        It 'preserves existing null defaults during repeated transforms: <Default>' -TestCases @(
            @{ Default = $null }
            @{ Default = 'null' }
        ) {
            param($Default)
            foreach ($target in $script:fixture.Targets) {
                foreach ($snapshot in @($script:fixture.Before, $script:fixture.After)) {
                    $snapshot.modules[$target.Path].variables.location = @{
                        required = $false
                        type = 'string'
                        default = $Default
                    }
                    $snapshot.modules[$target.Path].variables.enable_telemetry = @{ required = $false; default = 'true' }
                }
            }
            Invoke-UnitMigrationFixture -Fixture $script:fixture
            Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
        }

        It 'does not repair a pre-existing input or invent a value for an optional or absent input' -TestCases @(
            @{ InputState = 'pre-existing' }
            @{ InputState = 'optional' }
            @{ InputState = 'absent' }
        ) {
            param($InputState)
            foreach ($target in $script:fixture.Targets) {
                switch ($InputState) {
                    pre-existing { $script:fixture.Before.modules[$target.Path].variables.location = @{ required = $true } }
                    optional { $script:fixture.After.modules[$target.Path].variables.location.required = $false }
                    absent { $script:fixture.After.modules[$target.Path].variables.Remove('location') }
                }
            }
            Invoke-UnitMigrationFixture -Fixture $script:fixture
            Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
        }

        It 'preserves authored global location values and complete mocks' -TestCases @(
            @{ Value = 'uksouth' }
            @{ Value = $null }
            @{ Value = '${var.authored_location}' }
        ) {
            param($Value)
            $script:fixture.After.test.variables = @{ mptf = @{ attributes = @{ location = $Value } } }
            $mocks = $script:fixture.After.test.mock_providers | ConvertTo-Json -Depth 20 -Compress
            Invoke-UnitMigrationFixture -Fixture $script:fixture
            Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
            $script:fixture.After.test.variables.mptf.attributes.location | Should -Be $Value
            ($script:fixture.After.test.mock_providers | ConvertTo-Json -Depth 20 -Compress) | Should -BeExactly $mocks
        }

        It 'does not let an authored global location hide unmocked telemetry' {
            $script:fixture.After.test.variables = @{ mptf = @{ attributes = @{ location = 'uksouth' } } }
            foreach ($target in $script:fixture.Targets) {
                $script:fixture.After.modules[$target.Path].variables.location = @{
                    required = $false; type = 'string'; default = 'null'
                }
                $script:fixture.After.modules[$target.Path].variables.enable_telemetry = @{
                    required = $false; default = 'true'
                }
            }
            $script:fixture.After.test.mock_providers.Clear()
            { Invoke-UnitMigrationFixture -Fixture $script:fixture } | Should -Throw '*Cannot automatically migrate unit test*'
            Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
        }

        It 'selects only the target whose run lacks an authored location' -TestCases @(
            @{ Value = 'uksouth' }
            @{ Value = $null }
            @{ Value = '${run.setup.location}' }
        ) {
            param($Value)
            $script:fixture.After.test.runs.root.variables = @(@{ mptf = @{ attributes = @{ location = $Value } } })
            Invoke-UnitMigrationFixture -Fixture $script:fixture
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                param($Fixture)
                Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                    $ArgumentList[0] -eq 'transform' -and
                    $ArgumentList[8] -ceq ('new_location_modules=' +
                        (ConvertTo-Json -InputObject @($Fixture.Child) -Compress))
                }
            }
        }

        It 'requires review for real, mapped, aliased or missing replacement providers' -TestCases @(
            @{ Unsafe = 'unmocked' }
            @{ Unsafe = 'azurerm-only' }
            @{ Unsafe = 'real-azapi' }
            @{ Unsafe = 'real-azurerm' }
            @{ Unsafe = 'mapping' }
            @{ Unsafe = 'alias' }
        ) {
            param($Unsafe)
            switch ($Unsafe) {
                unmocked { $script:fixture.After.test.mock_providers.Clear() }
                azurerm-only {
                    $script:fixture.After.test.mock_providers.Clear()
                    $script:fixture.After.test.mock_providers.azurerm = @{ mptf = @{ is_empty = $true } }
                }
                real-azapi { $script:fixture.After.test.providers.azapi = @{} }
                real-azurerm { $script:fixture.After.test.providers['azurerm.live'] = @{} }
                mapping { $script:fixture.After.test.runs.child.mptf.attributes.providers = '{ azapi = azapi.alternate }' }
                alias { $script:fixture.After.test.mock_providers['azapi.alternate'] = @{ mptf = @{ is_empty = $false } } }
            }
            { Invoke-UnitMigrationFixture -Fixture $script:fixture } | Should -Throw '*Cannot automatically migrate unit test*'
            Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
        }

        It 'requires complete original mock coverage before adding an introduced binding: <UnmockedSource>' -TestCases @(
            @{ UnmockedSource = $false }
            @{ UnmockedSource = $true }
        ) {
            param($UnmockedSource)
            $script:fixture.After.test.mock_providers.azurerm = @{ mptf = @{ is_empty = $true } }
            $script:fixture.Before.test.mock_providers.azurerm = @{ mptf = @{ is_empty = $true } }
            $script:fixture.After.test.runs.child.mptf.attributes.providers = '{ azurerm = azurerm /* retain */ }'
            $script:fixture.Before.test.runs.child.mptf.attributes.providers = '{ azurerm = azurerm /* retain */ }'
            $script:fixture.Snapshots[0] | Add-Member -NotePropertyName ProviderRequirements -NotePropertyValue @{
                $script:fixture.Child = @{ azurerm = @{ source = 'hashicorp/azurerm' } }
            }
            $script:fixture.Snapshots[0] | Add-Member -NotePropertyName ProviderSources -NotePropertyValue @{
                $script:fixture.Child = @('registry.terraform.io/hashicorp/azurerm')
            }
            if ($UnmockedSource) {
                $script:fixture.Snapshots[0].ProviderSources[$script:fixture.Child] += 'registry.terraform.io/hashicorp/time'
            }
            Mock Get-AvmTerraformUnitTestRequiredProvider -ModuleName Avm.Authoring {
                @{ azapi = @{ source = 'Azure/azapi' }; azurerm = @{ source = 'hashicorp/azurerm' } }
            }
            Mock Get-AvmTerraformUnitTestProviderSource -ModuleName Avm.Authoring {
                @('registry.terraform.io/azure/azapi', 'registry.terraform.io/hashicorp/azurerm')
            }
            Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                [pscustomobject]@{ ExitCode = 0; StdOut = 'true'; StdErr = '' }
            }
            if ($UnmockedSource) {
                { Invoke-UnitMigrationFixture -Fixture $script:fixture } | Should -Throw '*Cannot automatically migrate unit test*'
            }
            else {
                Invoke-UnitMigrationFixture -Fixture $script:fixture
            }
        }

        It 'does not demand an AzAPI mock for a non-telemetry AzureRM helper' {
            foreach ($target in $script:fixture.Targets) {
                $target.Profiles = @('module', 'common')
            }
            $script:fixture.After.test.mock_providers.Clear()
            $script:fixture.After.test.mock_providers.azurerm = @{ mptf = @{ is_empty = $true } }
            Mock Get-AvmTerraformUnitTestRequiredProvider -ModuleName Avm.Authoring {
                @{ azurerm = @{ source = 'hashicorp/azurerm' } }
            }
            Mock Get-AvmTerraformUnitTestProviderSource -ModuleName Avm.Authoring {
                @('registry.terraform.io/hashicorp/azurerm')
            }
            Invoke-UnitMigrationFixture -Fixture $script:fixture
            Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter { $ArgumentList[0] -eq 'transform' }
        }

        It 'preserves uninstrumented identifier assertions without retiring their provider mocks' {
            foreach ($target in $script:fixture.Targets) {
                $target.Profiles = @('module', 'common')
                $script:fixture.Before.modules[$target.Path].variables.location = @{ required = $true }
            }
            $script:fixture.After.test.runs.root.assert = @(@{
                    mptf = @{ attributes = @{ condition = 'length(random_uuid.telemetry[0].result) == 36' } }
                })
            Invoke-UnitMigrationFixture -Fixture $script:fixture
            Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
        }

        It 'rejects a concurrently changed test file' {
            Mock Get-FileHash -ModuleName Avm.Authoring { [pscustomobject]@{ Hash = 'changed' } }
            { Invoke-UnitMigrationFixture -Fixture $script:fixture } | Should -Throw '*changed while its modules were transformed*'
            Should -Invoke Get-AvmTerraformUnitTestInspection -ModuleName Avm.Authoring -Exactly 0
        }

        It 'rejects changed or removed run targets before modifying any test' -TestCases @(
            @{ Change = 'target' }
            @{ Change = 'removed' }
        ) {
            param($Change)
            if ($Change -eq 'target') {
                $script:fixture.After.test.run_modules.child.dir = $script:fixture.Root
            }
            else {
                $script:fixture.After.test.run_modules.Remove('child')
            }
            { Invoke-UnitMigrationFixture -Fixture $script:fixture } | Should -Throw '*changed*target*during migration*'
            Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
        }

        It 'honours WhatIf without modifying mocks or running a native transform' {
            Invoke-UnitMigrationFixture -Fixture $script:fixture -WhatIf
            Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
        }

        It 'surfaces native transform and backup cleanup failures' -TestCases @(
            @{ Command = 'transform' }
            @{ Command = 'clean-backup' }
        ) {
            param($Command)
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture; FailedCommand = $Command } {
                param($Fixture, $FailedCommand)
                Mock Invoke-AvmProcess {
                    throw [System.InvalidOperationException]::new('native migration failed')
                } -ParameterFilter { $ArgumentList[0] -eq $FailedCommand }
                {
                    Invoke-AvmTerraformUnitTestMigration -Root $Fixture.Root -ModuleTargets $Fixture.Targets `
                        -Snapshots $Fixture.Snapshots -Options $Fixture.Options
                } | Should -Throw '*native migration failed*'
                Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter { $ArgumentList[0] -eq 'clean-backup' }
            }
        }
    }
}
