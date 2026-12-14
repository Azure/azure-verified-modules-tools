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
        Mock Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring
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

        It 'carries fresh ModTM records while restoring stale manifest bytes: <Failure>' -TestCases @(
            @{ Failure = 'none' }
            @{ Failure = 'get'; ExpectedError = '*module installation failed*' }
            @{ Failure = 'providers'; ExpectedError = '*missing Terraform configuration tree*' }
            @{ Failure = 'manifest'; ExpectedError = '*not valid JSON*' }
        ) {
            param($Failure, $ExpectedError)
            $manifestPath = Join-Path -Path $script:fixture.Child -ChildPath '.terraform' -AdditionalChildPath 'modules', 'modules.json'
            $dependency = Join-Path $script:fixture.Options.InspectionRoot 'published'
            $null = New-Item -ItemType Directory -Path $dependency, (Split-Path -Parent $manifestPath) -Force
            Set-Content -LiteralPath (Join-Path $dependency 'main.tf') -Value 'terraform {}'
            Set-Content -LiteralPath (Join-Path $script:fixture.Child 'main.tf') -Encoding utf8NoBOM `
                -Value 'module "published" { source = "Azure/example/azurerm" }'
            [byte[]]$manifestBytes = [System.Text.Encoding]::UTF8.GetBytes(
                "{`r`n  `"Modules`": [{`"Key`":`"`",`"Dir`":`".`"},{`"Key`":`"existing`",`"Dir`":`".terraform/modules/existing`",`"Version`":`"0.1.0`"}]`r`n}`r`n")
            [System.IO.File]::WriteAllBytes($manifestPath, $manifestBytes)
            $lockPath = Join-Path $script:fixture.Child '.terraform.lock.hcl'
            [byte[]]$lockBytes = @(1, 2, 3, 13, 10)
            [System.IO.File]::WriteAllBytes($lockPath, $lockBytes)
            $null = New-Item -ItemType Directory -Path (
                Join-Path -Path $script:fixture.Child -ChildPath '.terraform' -AdditionalChildPath 'providers') -Force
            $script:fixture.Options.EnvVars['AVM_TEST_FRESH_MANIFEST'] = @{
                Modules = @(
                    @{ Key = ''; Dir = '.' }
                    @{ Key = 'existing'; Dir = '.terraform/modules/existing'; Version = '0.1.0' }
                    @{ Key = 'published'; Dir = $dependency; Source = 'registry.terraform.io/Azure/example/azurerm'; Version = '0.1.0' }
                )
            } | ConvertTo-Json -Depth 5 -Compress
            $script:fixture.Options.EnvVars['AVM_TEST_FAILURE'] = $Failure
            Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                $payload = if ($EnvVars.AVM_TEST_FAILURE -ceq 'manifest') { 'invalid JSON' } else { $EnvVars.AVM_TEST_FRESH_MANIFEST }
                $directory = Join-Path $EnvVars.TF_DATA_DIR 'modules'
                $null = New-Item -ItemType Directory -Path $directory -Force
                Set-Content -LiteralPath (Join-Path $directory 'modules.json') -Value $payload -Encoding utf8NoBOM -NoNewline
                Set-Content -LiteralPath (Join-Path $WorkingDirectory '.terraform.lock.hcl') -Value 'updated lock'
                if ($EnvVars.AVM_TEST_FAILURE -ceq 'get') {
                    throw [System.InvalidOperationException]::new('module installation failed')
                }
            } -ParameterFilter { $ArgumentList[0] -ceq 'get' }
            Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                $text = if ($ArgumentList[0] -ceq 'providers') {
                    if ($EnvVars.AVM_TEST_FAILURE -ceq 'providers') { 'invalid tree' }
                    else {
                        "Providers required by configuration:`n.`n" +
                        "`u{2514}`u{2500}`u{2500} module.published`n" +
                        "    `u{2514}`u{2500}`u{2500} provider[registry.terraform.io/azure/modtm] 0.3.5`n"
                    }
                }
                else { '{"published":{"source":"Azure/example/azurerm","mptf":{}}}' }
                [pscustomobject]@{ ExitCode = 0; StdOut = $text; StdErr = '' }
            }
            Mock Get-AvmTerraformUnitTestRequiredProvider -ModuleName Avm.Authoring {
                @{ modtm = @{ source = 'Azure/modtm'; version = '= 0.3.5' } }
            }
            InModuleScope Avm.Authoring -Parameters @{
                Fixture = $script:fixture; Failure = $Failure; ExpectedError = $ExpectedError
                ManifestPath = $manifestPath; OriginalManifest = $manifestBytes
            } {
                param($Fixture, $Failure, $ExpectedError, $ManifestPath, $OriginalManifest)
                $modules = @{ $Fixture.Child = @{} }
                $manifests = @{}
                $inspect = {
                    @(Get-AvmTerraformUnitTestProviderSource -Path $Fixture.Child -ModuleTargets $Fixture.Targets `
                            -Options $Fixture.Options -ModuleProviderSources $modules[$Fixture.Child] -ModuleManifests $manifests)
                }
                if ($Failure -cne 'none') {
                    $inspect | Should -Throw $ExpectedError
                    $manifests.Count | Should -Be 0
                }
                else {
                    $sources = & $inspect
                    $manifests[$Fixture.Child] | Should -BeOfType ([string])
                    $manifests[$Fixture.Child] | Should -BeExactly $Fixture.Options.EnvVars.AVM_TEST_FRESH_MANIFEST
                    [System.IO.File]::ReadAllBytes($ManifestPath) | Should -Be $OriginalManifest
                    (Get-Content -LiteralPath $ManifestPath -Raw | ConvertFrom-Json).Modules.Key | Should -Not -Contain 'published'
                    $parameters = @{
                        Path                  = $Fixture.Child
                        ModuleTargets         = $Fixture.Targets
                        Options               = $Fixture.Options
                        RequiredProviders     = @{ $Fixture.Child = @{} }
                        ProviderSources       = @{ $Fixture.Child = $sources }
                        ModuleProviderSources = $modules
                        OriginalRequirements  = @{ $Fixture.Child = @{ modtm = @{ source = 'Azure/modtm'; version = '~> 0.3' } } }
                        Plans                 = @{}
                        PlanningPaths         = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
                    }
                    { Get-AvmTerraformUnitTestModtmRequirementPlan @parameters -ModuleManifests @{} } |
                        Should -Throw '*freshly inspected dependency manifest is missing*'
                    $plan = Get-AvmTerraformUnitTestModtmRequirementPlan @parameters -ModuleManifests $manifests
                    $plan.Arguments | Should -Contain 'unit_test_modtm_dependencies=["published"]'
                    $parameters.RequiredProviders[$Fixture.Child].modtm.source | Should -BeExactly 'Azure/modtm'
                    $parameters.RequiredProviders[$Fixture.Child].modtm.version | Should -BeExactly '~> 0.3'
                    $manifests[$Fixture.Child] | Should -BeExactly $Fixture.Options.EnvVars.AVM_TEST_FRESH_MANIFEST
                }
                Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                    $ArgumentList -join '|' -ceq 'get|-no-color' -and [bool]$RetryNetworkFailure -and
                    $WorkingDirectory -ceq $Fixture.Child
                }
                Should -Invoke Invoke-AvmTerraformInit -Exactly 0
            }
            [System.IO.File]::ReadAllBytes($manifestPath) | Should -Be $manifestBytes
            [System.IO.File]::ReadAllBytes($lockPath) | Should -Be $lockBytes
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

        Context 'JSON dependency safeguards' {
            BeforeEach {
                $dependency = Join-Path $script:fixture.Options.InspectionRoot 'regions'
                $null = New-Item -ItemType Directory -Path $dependency -Force
                $script:dependencyJsonPath = Join-Path $dependency 'locals.geo.codes.tf.json'
                $source = 'registry.terraform.io/azure/modtm'
                $script:dependencyParameters = @{
                    Path                  = $script:fixture.Child
                    ModuleTargets         = $script:fixture.Targets
                    Options               = $script:fixture.Options
                    RequiredProviders     = @{ $script:fixture.Child = @{} }
                    ProviderSources       = @{ $script:fixture.Child = @($source) }
                    ModuleProviderSources = @{ $script:fixture.Child = @{ regions = @($source) } }
                    ModuleManifests       = @{
                        $script:fixture.Child = ConvertTo-Json -Depth 5 -Compress -InputObject @{
                            Modules = @(
                                @{ Key = ''; Dir = '.' }
                                @{ Key = 'regions'; Dir = $dependency; Version = '0.9.0' }
                            )
                        }
                    }
                    OriginalRequirements  = @{}
                    Plans                 = @{}
                    PlanningPaths         = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
                    BindDependencies      = $true
                }
                Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                    [pscustomobject]@{
                        ExitCode = 0
                        StdOut   = '{"regions":{"source":"Azure/avm-utl-regions/azurerm","mptf":{}}}'
                        StdErr   = ''
                    }
                }
                Mock Get-AvmTerraformUnitTestRequiredProvider -ModuleName Avm.Authoring {
                    @{ modtm = @{ source = 'azure/modtm'; version = '~> 0.3' } }
                }
            }

            It 'preserves source, version and bindings for <Shape> without changing JSON' -TestCases @(
                @{ Shape = 'region lookup data'; Json = '{"locals":{"geo_codes_by_name":{"eastus":"US"}}}' }
                @{ Shape = 'multiple locals blocks'; Json = '{"locals":[{"region":"eastus"},{"code":"US"}]}' }
                @{ Shape = 'local expressions'; Json = '{"locals":{"region":"${var.location}"}}' }
                @{ Shape = 'provider-like local data'; Json = '{"locals":{"terraform":{"required_providers":{}},"provider":{"modtm":{}}}}' }
                @{ Shape = 'empty configuration'; Json = '{}' }
                @{ Shape = 'multiple JSON files'; Json = '{"locals":{}}'; AdditionalJson = '{"locals":{"region":"eastus"}}' }
            ) {
                param($Json, $AdditionalJson)
                Set-Content -LiteralPath $script:dependencyJsonPath -Value $Json -Encoding utf8NoBOM
                if ($AdditionalJson) {
                    Set-Content -LiteralPath (Join-Path (Split-Path -Parent $script:dependencyJsonPath) 'extra.tf.json') `
                        -Value $AdditionalJson -Encoding utf8NoBOM
                }
                $bytes = [System.IO.File]::ReadAllBytes($script:dependencyJsonPath)
                InModuleScope Avm.Authoring -Parameters @{ Parameters = $script:dependencyParameters } {
                    param($Parameters)
                    $plan = Get-AvmTerraformUnitTestModtmRequirementPlan @Parameters
                    $plan.Arguments | Should -Contain 'unit_test_modtm_dependencies=["regions"]'
                    $requirement = $Parameters.RequiredProviders[$Parameters.Path].modtm
                    $requirement.source | Should -BeExactly 'registry.terraform.io/azure/modtm'
                    $requirement.version | Should -BeExactly '~> 0.3'
                    Should -Invoke Get-AvmTerraformUnitTestRequiredProvider -Exactly 1
                    Should -Invoke Invoke-AvmProcess -Exactly 0 -ParameterFilter { $ArgumentList[0] -ceq 'transform' }
                    Should -Invoke Invoke-AvmTerraformInit -Exactly 0
                }
                [System.IO.File]::ReadAllBytes($script:dependencyJsonPath) | Should -Be $bytes
            }

            It 'uses the captured descendant graph without modifying unchanged files: <Failure>' -ForEach @(
                @{ Failure = $false }
                @{ Failure = $true }
            ) {
                param($Failure)
                $parameters = $script:dependencyParameters
                $config = Split-Path -Parent $script:dependencyJsonPath
                $nested = Join-Path $config 'nested'
                $null = New-Item -ItemType Directory -Path $nested
                $json = Join-Path $nested 'lookup.tf.json'
                Set-Content -LiteralPath $json -Encoding utf8NoBOM -Value $(if ($Failure) { '{"provider":{"modtm":{}}}' } else { '{"locals":{"region":"eastus"}}' })
                $parameters.ModuleManifests[$parameters.Path] = ConvertTo-Json -Depth 5 -Compress -InputObject @{
                    Modules = @(
                        @{ Key = ''; Dir = '.' }
                        @{ Key = 'regions'; Dir = $config }
                        @{ Key = 'regions.nested'; Dir = $nested }
                    )
                }
                $snapshot = $parameters.ModuleManifests[$parameters.Path]
                $bytes = [IO.File]::ReadAllBytes($json)
                InModuleScope Avm.Authoring -Parameters @{
                    Parameters = $parameters; Config = $config; Nested = $nested; Failure = $Failure
                } {
                    param($Parameters, $Config, $Nested, $Failure)
                    Mock Get-AvmTerraformUnitTestRequiredProvider {
                        if ($Path -ceq $Nested) { return @{ modtm = @{ source = 'Azure/modtm'; version = '= 0.3.5' } } }
                        return @{}
                    }
                    Mock Invoke-AvmProcess {
                        $calls = if ($WorkingDirectory -ceq $Config) { '{"nested":{"source":"./nested","mptf":{}}}' }
                        else { '{"regions":{"source":"./unchanged","mptf":{}}}' }
                        [pscustomobject]@{ StdOut = $calls; ExitCode = 0; StdErr = '' }
                    }
                    if ($Failure) {
                        { Get-AvmTerraformUnitTestModtmRequirementPlan @Parameters } |
                            Should -Throw '*JSON dependency requires review*'
                        $Parameters.Plans.Count | Should -Be 0
                        $Parameters.RequiredProviders[$Parameters.Path].Contains('modtm') | Should -BeFalse
                    }
                    else {
                        $plan = Get-AvmTerraformUnitTestModtmRequirementPlan @Parameters
                        $plan.Arguments | Should -Contain 'unit_test_modtm_dependencies=[]'
                        $Parameters.RequiredProviders[$Parameters.Path].modtm.version | Should -BeExactly '= 0.3.5'
                        $Parameters.RequiredProviders[$Config].Contains('modtm') | Should -BeFalse
                        $Parameters.Plans.Count | Should -Be 1
                    }
                    $Parameters.PlanningPaths.Count | Should -Be 0
                    Should -Invoke Invoke-AvmProcess -Exactly 0 -ParameterFilter { $ArgumentList[0] -cne 'debug' }
                    Should -Invoke Invoke-AvmTerraformInit -Exactly 0
                }
                [IO.File]::ReadAllBytes($json) | Should -Be $bytes
                $parameters.ModuleManifests[$parameters.Path] | Should -BeExactly $snapshot
            }

            It 'rejects <Shape> before inspecting provider requirements or planning writes' -TestCases @(
                @{ Shape = 'malformed JSON'; Json = '{' }
                @{ Shape = 'empty JSON'; Json = '' }
                @{ Shape = 'JSON comments'; Json = '{"locals":{/* comment */}}' }
                @{ Shape = 'trailing commas'; Json = '{"locals":{},}' }
                @{ Shape = 'null document'; Json = 'null' }
                @{ Shape = 'scalar document'; Json = 'true' }
                @{ Shape = 'array document'; Json = '[{"locals":{}}]' }
                @{ Shape = 'null locals'; Json = '{"locals":null}' }
                @{ Shape = 'scalar locals'; Json = '{"locals":"eastus"}' }
                @{ Shape = 'malformed locals block array'; Json = '{"locals":[{},null]}' }
                @{ Shape = 'miscased locals'; Json = '{"Locals":{}}' }
                @{ Shape = 'provider requirements'; Json = '{"terraform":{"required_providers":{"modtm":{"source":"Azure/modtm"}}}}' }
                @{ Shape = 'provider configurations'; Json = '{"provider":{"modtm":{"alias":"other"}}}' }
                @{ Shape = 'module calls'; Json = '{"module":{"other":{"source":"../other"}}}' }
                @{ Shape = 'resources'; Json = '{"resource":{"modtm_telemetry":{"other":{}}}}' }
                @{ Shape = 'data sources'; Json = '{"data":{"modtm_module_source":{"other":{}}}}' }
                @{ Shape = 'backend configuration'; Json = '{"terraform":{"backend":{"azurerm":{}}}}' }
                @{ Shape = 'cloud configuration'; Json = '{"terraform":{"cloud":{"organization":"example"}}}' }
                @{ Shape = 'mixed locals and provider configuration'; Json = '{"locals":{},"provider":{"modtm":{}}}' }
                @{ Shape = 'unknown blocks'; Json = '{"unrecognized":{}}' }
                @{ Shape = 'a second JSON file with provider overrides'; Json = '{"locals":{}}'; AdditionalJson = '{"terraform":{"required_providers":{}}}' }
            ) {
                param($Json, $AdditionalJson)
                Set-Content -LiteralPath $script:dependencyJsonPath -Value $Json -Encoding utf8NoBOM
                if ($AdditionalJson) {
                    Set-Content -LiteralPath (Join-Path (Split-Path -Parent $script:dependencyJsonPath) 'extra_override.tf.json') `
                        -Value $AdditionalJson -Encoding utf8NoBOM
                }
                $bytes = [System.IO.File]::ReadAllBytes($script:dependencyJsonPath)
                InModuleScope Avm.Authoring -Parameters @{ Parameters = $script:dependencyParameters } {
                    param($Parameters)
                    { Get-AvmTerraformUnitTestModtmRequirementPlan @Parameters } |
                        Should -Throw "*JSON dependency 'regions' requires review*"
                    $Parameters.Plans.Count | Should -Be 0
                    $Parameters.RequiredProviders[$Parameters.Path].Contains('modtm') | Should -BeFalse
                    $Parameters.PlanningPaths.Count | Should -Be 0
                    Should -Invoke Get-AvmTerraformUnitTestRequiredProvider -Exactly 0
                    Should -Invoke Invoke-AvmProcess -Exactly 0 -ParameterFilter { $ArgumentList[0] -ceq 'transform' }
                    Should -Invoke Invoke-AvmTerraformInit -Exactly 0
                }
                [System.IO.File]::ReadAllBytes($script:dependencyJsonPath) | Should -Be $bytes
            }
        }

        It 'synthesizes only proven ModTM version constraints: <Case>' -TestCases @(
            @{ Case = 'unchanged published dependency'; Versions = @('= 0.3.5'); Expected = '= 0.3.5' }
            @{ Case = 'known local target'; Versions = @('~> 0.3'); Expected = '~> 0.3'; LocalTarget = $true }
            @{ Case = 'already complete module binding'; Versions = @('= 0.3.5'); Expected = '= 0.3.5'; Bound = $true }
            @{ Case = 'duplicate constraints'; Versions = @('>= 0.3.5', '>= 0.3.5'); Expected = '>= 0.3.5' }
            @{ Case = 'intersected constraints'; Versions = @('>= 0.3.5', '< 0.4.0'); Expected = '< 0.4.0, >= 0.3.5' }
            @{ Case = 'original version precedence'; Versions = @('= 0.3.5'); Expected = '~> 0.3'; OriginalVersion = '~> 0.3' }
            @{ Case = 'blank original version'; Versions = @('= 0.3.5'); Expected = '= 0.3.5'; OriginalVersion = ' ' }
            @{ Case = 'unrelated provider exclusion'; Versions = @('= 0.3.5'); Expected = '= 0.3.5'; Unrelated = $true }
            @{ Case = 'authored versionless requirement'; Versions = @('= 0.3.5'); Existing = $true }
            @{ Case = 'missing version proof'; Versions = @($null); Reject = $true }
            @{ Case = 'whitespace version'; Versions = @(' '); Reject = $true }
            @{ Case = 'nonliteral version'; Versions = @(42); Reject = $true }
            @{ Case = 'computed version'; Versions = @('${var.version}'); Reject = $true }
        ) {
            param($Versions, $Expected, $LocalTarget = $false, $Bound = $false, $OriginalVersion,
                $Unrelated = $false, $Existing = $false, $Reject = $false)
            $caller = $script:fixture.Child
            $source = 'registry.terraform.io/azure/modtm'
            $required = @{ $caller = @{} }
            $modules = @{ $caller = @{} }
            $calls = @{}
            $records = [System.Collections.Generic.List[object]]::new()
            $records.Add(@{ Key = ''; Dir = '.' })
            for ($index = 0; $index -lt $Versions.Count; $index++) {
                $name = "dependency$index"
                $dependency = if ($LocalTarget) {
                    $script:fixture.Root
                }
                else {
                    Join-Path -Path $caller -ChildPath '.terraform' -AdditionalChildPath 'modules', $name
                }
                $null = New-Item -ItemType Directory -Path $dependency -Force
                $required[$dependency] = @{ modtm = @{ source = 'Azure/modtm' } }
                if ($null -ne $Versions[$index]) { $required[$dependency].modtm.version = $Versions[$index] }
                $modules[$caller][$name] = @($source)
                $calls[$name] = @{ source = 'Azure/example/azurerm'; mptf = @{} }
                if ($Bound) { $calls[$name].providers = '{ modtm = modtm }' }
                $records.Add(@{ Key = $name; Dir = $dependency; Version = '0.1.0' })
            }
            if ($Unrelated) {
                $modules[$caller].unrelated = @('registry.terraform.io/hashicorp/random')
                $calls.unrelated = @{ source = 'Azure/unrelated/azurerm'; mptf = @{} }
            }
            $original = @{}
            if ($OriginalVersion) {
                $original[$caller] = @{ modtm = @{ source = 'Azure/modtm'; version = $OriginalVersion } }
            }
            if ($Existing) {
                $required[$caller].modtm = @{ source = 'Azure/modtm' }
            }
            $parameters = @{
                Path = $caller
                ModuleTargets = $script:fixture.Targets
                Options = $script:fixture.Options
                RequiredProviders = $required
                ProviderSources = @{ $caller = @($source) }
                ModuleProviderSources = $modules
                ModuleManifests = @{ $caller = (ConvertTo-Json -InputObject @{ Modules = $records.ToArray() } -Depth 5 -Compress) }
                OriginalRequirements = $original
                Plans = @{}
                PlanningPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
                BindDependencies = $true
            }
            $script:fixture.Options.EnvVars['AVM_TEST_MODTM_CALLS'] = ConvertTo-Json -InputObject $calls -Depth 5 -Compress
            Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                [pscustomobject]@{ ExitCode = 0; StdOut = $EnvVars.AVM_TEST_MODTM_CALLS; StdErr = '' }
            }
            InModuleScope Avm.Authoring -Parameters @{
                Parameters = $parameters; Expected = $Expected; Reject = $Reject; Caller = $caller
            } {
                param($Parameters, $Expected, $Reject, $Caller)
                if ($Reject) {
                    { Get-AvmTerraformUnitTestModtmRequirementPlan @Parameters } |
                        Should -Throw '*version constraint*requires review*'
                    $Parameters.Plans.Count | Should -Be 0
                    $Parameters.RequiredProviders[$Caller].Contains('modtm') | Should -BeFalse
                }
                else {
                    $plan = Get-AvmTerraformUnitTestModtmRequirementPlan @Parameters
                    $plan.Arguments | Should -Contain $Parameters.Options.ProfileDirs['provider-restore']
                    $plan.Arguments | Should -Not -Contain $Parameters.Options.ProfileDirs.module
                    $encoded = @($plan.Arguments | Where-Object { $_ -like 'unit_test_modtm_requirement=*' })[0].
                        Substring('unit_test_modtm_requirement='.Length)
                    $body = ConvertFrom-Json -InputObject $encoded
                    $requirement = $Parameters.RequiredProviders[$Caller].modtm
                    $requirement['version'] | Should -BeExactly $Expected
                    $requirement.source | Should -BeIn @('Azure/modtm', 'registry.terraform.io/azure/modtm')
                    $attributes = "    source = `"$($requirement.source)`"`n"
                    if ($Expected) { $attributes += "    version = `"$Expected`"`n" }
                    if ($Parameters.RequiredProviders[$Caller].modtm.Contains('version')) {
                        $body | Should -BeExactly "required_providers {`n  modtm = {`n$attributes  }`n}`n"
                    }
                    else {
                        $body | Should -BeExactly ''
                    }
                    $body | Should -Not -Match '\\u003[ce]'
                    if ($body) {
                        $plan.Capabilities.Contains("dynamic_block_body == $encoded") | Should -BeTrue
                    }
                }
                Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter { $ArgumentList[0] -ceq 'debug' }
                Should -Invoke Invoke-AvmTerraformInit -Exactly 0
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
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -Exactly 1 -ParameterFilter {
                    $UnitTestPlans.Count -eq 1 -and
                    $UnitTestPlans[0].TargetPaths.Count -eq 2 -and
                    $UnitTestPlans[0].TargetPaths -ccontains $Fixture.Child
                }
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

        It 'accounts for retired identifier assertions and verifies their exact native rule' {
            foreach ($run in $script:fixture.After.test.runs.Values) {
                $run.assert = @(@{ mptf = @{ attributes = @{
                                condition = 'length(modtm_telemetry.telemetry) == 0 && length(random_uuid.telemetry) == 0'
                            } } })
            }
            Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                [pscustomobject]@{ ExitCode = 0; StdOut = 'true'; StdErr = '' }
            } -ParameterFilter { $ArgumentList[0] -eq 'debug' }
            Invoke-UnitMigrationFixture -Fixture $script:fixture
            Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                $UnitTestPlans[0].TelemetryCountMigration.ReferenceCount -eq 2 -and
                $UnitTestPlans[0].RetiredProviderReferences.random -eq 2 -and
                $UnitTestPlans[0].MockMigrationValidated
            }
            Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -eq 'debug' -and
                $ArgumentList -ccontains 'migrate_telemetry_counts=true' -and
                $ArgumentList[-1].Contains('telemetry_counts["counts"].regex') -and
                $ArgumentList[-1].Contains('telemetry_counts["counts"].replacement')
            }
            Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -eq 'transform' -and $ArgumentList -ccontains 'migrate_telemetry_counts=true'
            }
        }

        It 'preserves an unchanged explicit ModTM requirement in a repository test fixture' {
            $fixtureTarget = Join-Path $script:fixture.Root 'tests' 'unit' 'fixtures' 'published'
            $null = New-Item -ItemType Directory -Path $fixtureTarget -Force
            Set-Content -LiteralPath (Join-Path $fixtureTarget 'main.tf') -Encoding utf8NoBOM -Value 'terraform {}'
            foreach ($state in @($script:fixture.Before, $script:fixture.After)) {
                $state.test.run_modules.child = @{ kind = 'local'; dir = $fixtureTarget }
                $state.modules[$fixtureTarget] = @{ variables = @{ location = @{ required = $true } } }
                $state.test.mock_providers.random = @{ mptf = @{ is_empty = $true } }
            }
            $script:fixture.Snapshots[0].Before = $script:fixture.Before
            $script:fixture.Snapshots[0] | Add-Member -NotePropertyName ProviderRequirements -NotePropertyValue @{
                $script:fixture.Root = @{
                    azapi = @{ source = 'Azure/azapi'; version = '~> 2.12' }
                    random = @{ source = 'hashicorp/random'; version = '~> 3.6' }
                }
                $fixtureTarget = @{
                    azapi = @{ source = 'Azure/azapi'; version = '~> 2.12' }
                    modtm = @{ source = 'Azure/modtm'; version = '~> 0.3' }
                    random = @{ source = 'hashicorp/random'; version = '~> 3.6' }
                }
            }
            $script:fixture.Snapshots[0] | Add-Member -NotePropertyName ProviderSources -NotePropertyValue @{
                $script:fixture.Root = @(
                    'registry.terraform.io/azure/azapi', 'registry.terraform.io/hashicorp/random'
                )
                $fixtureTarget = @(
                    'registry.terraform.io/azure/azapi', 'registry.terraform.io/azure/modtm',
                    'registry.terraform.io/hashicorp/random'
                )
            }
            Mock Get-AvmTerraformUnitTestRequiredProvider -ModuleName Avm.Authoring {
                $script:fixture.Snapshots[0].ProviderRequirements[$Path]
            }
            Mock Get-AvmTerraformUnitTestProviderSource -ModuleName Avm.Authoring {
                $script:fixture.Snapshots[0].ProviderSources[$Path]
            }
            Mock Test-AvmTerraformScopedRandomProviderInUse -ModuleName Avm.Authoring { $true }

            Invoke-UnitMigrationFixture -Fixture $script:fixture
            Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -eq 'transform' -and
                @($ArgumentList | Where-Object { $_ -like 'provider_mock_bindings=*' }).Count -eq 0
            }
            Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                $UnitTestPlans[0].ProviderMockBindings.Count -eq 0 -and $UnitTestPlans[0].MockMigrationValidated
            }
        }

        It 'rejects an unsupported count rule before cleanup: <Response>' -TestCases @(
            @{ Response = 'false' }
            @{ Response = '{}' }
            @{ Response = 'invalid JSON' }
        ) {
            param($Response)
            $script:fixture.After.test.runs.root.assert = @(
                @{ mptf = @{ attributes = @{ condition = 'length(random_uuid.telemetry) == 1' } } })
            $script:fixture.Options.EnvVars['AVM_TEST_CAPABILITY_RESPONSE'] = $Response
            Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                [pscustomobject]@{ ExitCode = 0; StdOut = $EnvVars['AVM_TEST_CAPABILITY_RESPONSE']; StdErr = '' }
            } -ParameterFilter { $ArgumentList[0] -eq 'debug' }
            { Invoke-UnitMigrationFixture -Fixture $script:fixture } | Should -Throw '*telemetry count assertions*'
            Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
            Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0 -ParameterFilter {
                $ArgumentList[0] -in @('transform', 'clean-backup')
            }
        }

        It 'rejects unsupported identifier use before retiring any alias or backup' {
            $script:fixture.After.test.mock_providers = @{
                'azapi.unit' = New-CustomTelemetryMock -Alias unit -Defaults @{ subscription_resource_id = '/subscriptions/00000000-0000-0000-0000-000000000000' }
                'modtm.unit' = New-UnitProviderAlias -Provider modtm
                'random.unit' = New-UnitProviderAlias -Provider random
            }
            foreach ($run in $script:fixture.After.test.runs.Values) {
                $run.mptf.attributes.providers = '{ azapi = azapi.unit, modtm = modtm.unit, random = random.unit }'
            }
            $script:fixture.After.test.runs.root.assert = @(@{
                    mptf = @{ attributes = @{ condition = 'length(random_uuid.telemetry[0].result) == 36' } }
                })
            Mock Test-AvmTerraformScopedRandomProviderInUse -ModuleName Avm.Authoring { $false }
            Mock Get-AvmTerraformUnitTestProviderSource -ModuleName Avm.Authoring { @('registry.terraform.io/azure/azapi') }
            Mock Invoke-AvmProcess -ModuleName Avm.Authoring { [pscustomobject]@{ ExitCode = 0; StdOut = 'true'; StdErr = '' } }
            { Invoke-UnitMigrationFixture -Fixture $script:fixture } | Should -Throw '*before any mock retirement*'
            Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0 -ParameterFilter {
                $ArgumentList[0] -in @('transform', 'clean-backup')
            }
            Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
        }

        It 'restores all cleanup test bytes after alias retirement and a late <FailureStep> failure' -TestCases @(
            @{ FailureStep = 'transform' }
            @{ FailureStep = 'clean-backup' }
            @{ FailureStep = 'rollback' }
        ) {
            param($FailureStep)
            $script:fixture.After.test.mock_providers = @{
                'azapi.unit' = New-CustomTelemetryMock -Alias unit -Defaults @{ subscription_id = '00000000-0000-0000-0000-000000000000' }
                'modtm.unit' = New-UnitProviderAlias -Provider modtm
                'random.unit' = New-UnitProviderAlias -Provider random
            }
            foreach ($run in $script:fixture.After.test.runs.Values) {
                $run.mptf.attributes.providers = '{ azapi = azapi.unit, modtm = modtm.unit, random = random.unit }'
            }
            $script:fixture.Options.EnvVars['AVM_TEST_FILE'] = $script:fixture.Scope.File.FullName
            $script:fixture.Options.EnvVars['AVM_TEST_FAILURE_STEP'] = $FailureStep
            $extraPath = Join-Path $script:fixture.Root 'tests' 'integration' 'authored.tftest.hcl'
            $null = New-Item -ItemType Directory -Path (Split-Path -Parent $extraPath) -Force
            $extraContent = "mock_provider `"modtm`" {}`r`n# Keep this unrelated authored test.`r`n"
            [System.IO.File]::WriteAllText($extraPath, $extraContent, [System.Text.UTF8Encoding]::new($false))
            $extraBytes = [System.IO.File]::ReadAllBytes($extraPath)
            $content = "mock_provider `"azapi`" { alias = `"unit`" }`r`n" +
            "mock_provider `"modtm`" { alias = `"unit`" }`r`n" +
            "mock_provider `"random`" { alias = `"unit`" }`r`n" +
            "run `"root`" { providers = { azapi = azapi.unit, modtm = modtm.unit, random = random.unit } }`r`n"
            $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($content)
            Mock Test-AvmTerraformScopedRandomProviderInUse -ModuleName Avm.Authoring { $false }
            Mock Get-AvmTerraformUnitTestProviderSource -ModuleName Avm.Authoring { @('registry.terraform.io/azure/azapi') }
            Mock Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring {
                $path = Join-Path $Root 'tests' 'integration' 'authored.tftest.hcl'
                [System.IO.File]::WriteAllText($path, 'cleanup changed the integration test')
            }
            if ($FailureStep -ceq 'rollback') {
                Mock Restore-AvmFileSnapshot -ModuleName Avm.Authoring
            }
            Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                if ($ArgumentList[0] -eq 'transform') {
                    if ($ArgumentList -contains 'telemetry_subscription_resource_ids={"azapi.unit":"/subscriptions/00000000-0000-0000-0000-000000000000"}') {
                        $EnvVars['AVM_TEST_MIGRATION_UPDATED'] = 'true'
                        if ($EnvVars.AVM_TEST_FAILURE_STEP -cin @('transform', 'rollback')) {
                            throw [System.InvalidOperationException]::new('late native failure')
                        }
                    }
                    [System.IO.File]::WriteAllText($EnvVars.AVM_TEST_FILE, 'aliases retired')
                }
                if ($ArgumentList[0] -eq 'clean-backup' -and
                    $EnvVars.AVM_TEST_FAILURE_STEP -ceq 'clean-backup' -and
                    $EnvVars['AVM_TEST_MIGRATION_UPDATED'] -ceq 'true') {
                    throw [System.InvalidOperationException]::new('late native failure')
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = 'true'; StdErr = '' }
            }
            if ($FailureStep -ceq 'rollback') {
                { Invoke-UnitMigrationFixture -Fixture $script:fixture -TestContent $content } |
                    Should -Throw '*could not restore the original test bytes*'
                Should -Invoke Restore-AvmFileSnapshot -ModuleName Avm.Authoring -Exactly 1
            }
            else {
                { Invoke-UnitMigrationFixture -Fixture $script:fixture -TestContent $content } | Should -Throw '*late native failure*'
                [System.IO.File]::ReadAllBytes($script:fixture.Scope.File.FullName) | Should -Be $bytes
                [System.IO.File]::ReadAllBytes($extraPath) | Should -Be $extraBytes
            }
            Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1
            Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -eq 'transform' -and
                @($ArgumentList | Where-Object { $_ -like 'retired_mock_provider_names=*' }).Count -eq 1 -and
                @($ArgumentList | Where-Object { $_ -like 'telemetry_subscription_resource_ids=*' }).Count -eq 0
            }
        }

        Context 'preserved local provider bindings' {
            BeforeEach {
                $requirements = @{}
                $sources = @{}
                foreach ($target in $script:fixture.Targets) {
                    $script:fixture.Before.modules[$target.Path].variables.location = @{ required = $true }
                    $requirements[$target.Path] = @{
                        alz = @{ source = 'azure/alz'; version = '~> 0.21' }
                        azapi = @{ source = 'Azure/azapi'; version = '~> 2.12' }
                        modtm = @{ source = 'azure/modtm'; version = '~> 0.3' }
                        random = @{ source = 'hashicorp/random'; version = '~> 3.6' }
                        time = @{ source = 'hashicorp/time'; version = '~> 0.9' }
                    }
                    $sources[$target.Path] = @(
                        'registry.terraform.io/azure/alz', 'registry.terraform.io/azure/azapi',
                        'registry.terraform.io/azure/modtm', 'registry.terraform.io/hashicorp/random',
                        'registry.terraform.io/hashicorp/time'
                    )
                }
                foreach ($test in @($script:fixture.Before.test, $script:fixture.After.test)) {
                    $test.providers.alz = @{
                        mptf = @{
                            is_empty = $false
                            attributes = @{ library_references = @(@{ custom_url = './tests/unit/library' }) }
                            block_type = 'provider'
                            block_labels = @('alz')
                            block_address = 'provider.alz'
                        }
                    }
                    $test.mock_providers.modtm = @{ mptf = @{ is_empty = $true } }
                }
                $script:fixture.Snapshots[0] | Add-Member -NotePropertyName ProviderRequirements -NotePropertyValue $requirements
                $script:fixture.Snapshots[0] | Add-Member -NotePropertyName ProviderSources -NotePropertyValue $sources
                $script:fixture.Options.EnvVars['AVM_TEST_LIBRARY_SOURCE'] = 'azure/alz'
                Mock Get-AvmTerraformUnitTestRequiredProvider -ModuleName Avm.Authoring {
                    @{
                        alz = @{ source = $Options.EnvVars['AVM_TEST_LIBRARY_SOURCE']; version = '~> 0.21' }
                        azapi = @{ source = 'Azure/azapi'; version = '~> 2.12' }
                        time = @{ source = 'hashicorp/time'; version = '~> 0.9' }
                    }
                }
                Mock Get-AvmTerraformUnitTestProviderSource -ModuleName Avm.Authoring {
                    @(
                        "registry.terraform.io/$($Options.EnvVars['AVM_TEST_LIBRARY_SOURCE'])", 'registry.terraform.io/azure/azapi',
                        'registry.terraform.io/azure/modtm', 'registry.terraform.io/hashicorp/random',
                        'registry.terraform.io/hashicorp/time'
                    )
                }
                Mock Get-AvmTerraformUnitTestModtmRequirementPlan -ModuleName Avm.Authoring {
                    $RequiredProviders[$Path].modtm = @{ source = 'azure/modtm'; version = '~> 0.3' }
                }
                Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                    [pscustomobject]@{ ExitCode = 0; StdOut = 'true'; StdErr = '' }
                }
            }

            Context 'built-in mock preservation' {
                BeforeEach {
                    foreach ($test in @($script:fixture.Before.test, $script:fixture.After.test)) {
                        $test.mock_providers.terraform = @{ mptf = @{ is_empty = $true } }
                    }
                    Mock Get-AvmTerraformUnitTestProviderSource -ModuleName Avm.Authoring {
                        @(
                            'registry.terraform.io/azure/alz', 'registry.terraform.io/azure/azapi',
                            'registry.terraform.io/azure/modtm', 'registry.terraform.io/hashicorp/random',
                            'registry.terraform.io/hashicorp/time', 'terraform.io/builtin/terraform'
                        )
                    }
                }

                It 'preserves a proven built-in mock in a <Mapping> map' -TestCases @(
                    @{ Mapping = 'implicit default'; Authored = $false }
                    @{ Mapping = 'complete authored'; Authored = $true }
                ) {
                    param($Authored)
                    if ($Authored) {
                        foreach ($test in @($script:fixture.Before.test, $script:fixture.After.test)) {
                            foreach ($run in $test.runs.Values) {
                                $run.mptf.attributes.providers = '{ alz = alz, azapi = azapi, modtm = modtm, terraform = terraform }'
                            }
                        }
                    }
                    Invoke-UnitMigrationFixture -Fixture $script:fixture
                    Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                        $UnitTestPlans[0].ProviderMockBindings.Count -eq 0 -and $UnitTestPlans[0].MockMigrationValidated
                    }
                }

                It 'does not invent a built-in mock for an existing real built-in default' {
                    foreach ($test in @($script:fixture.Before.test, $script:fixture.After.test)) {
                        $test.mock_providers.Remove('terraform')
                    }
                    Invoke-UnitMigrationFixture -Fixture $script:fixture
                    Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                        $UnitTestPlans[0].ProviderMockBindings.Count -eq 0
                    }
                }

                It 'rejects an authored map that omits the built-in mock without repairing its intent' {
                    foreach ($test in @($script:fixture.Before.test, $script:fixture.After.test)) {
                        $test.runs.root.mptf.attributes.providers = '{ alz = alz, azapi = azapi, modtm = modtm }'
                    }
                    { Invoke-UnitMigrationFixture -Fixture $script:fixture } |
                        Should -Throw '*introduced providers need default mocks or complete known alias bindings*'
                    Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
                    Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
                }
            }

            It 'preserves real local bindings after utility ModTM retirement' {
                Mock Get-AvmTerraformUnitTestProviderSource -ModuleName Avm.Authoring {
                    @(
                        'registry.terraform.io/azure/alz', 'registry.terraform.io/azure/azapi',
                        'registry.terraform.io/hashicorp/random', 'registry.terraform.io/hashicorp/time'
                    )
                }
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    -not $UnitTestPlans[0].RetainModtmMock -and $UnitTestPlans[0].MockMigrationValidated
                }
            }

            It 'accepts fully mocked bindings after utility ModTM retirement' {
                foreach ($test in @($script:fixture.Before.test, $script:fixture.After.test)) {
                    $test.providers.Clear()
                    foreach ($name in @('alz', 'random', 'time')) {
                        $test.mock_providers[$name] = @{ mptf = @{ is_empty = $true } }
                    }
                }
                Mock Get-AvmTerraformUnitTestProviderSource -ModuleName Avm.Authoring {
                    @(
                        'registry.terraform.io/azure/alz', 'registry.terraform.io/azure/azapi',
                        'registry.terraform.io/hashicorp/random', 'registry.terraform.io/hashicorp/time'
                    )
                }
                Mock Test-AvmTerraformScopedRandomProviderInUse -ModuleName Avm.Authoring { $true }
                Invoke-UnitMigrationFixture -Fixture $script:fixture
            }

            It 'snapshots configuration sources before adding mappings to implicit mixed-provider runs' {
                InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                    param($Fixture)
                    Mock Get-AvmTerraformTestFileScope { $Fixture.Scope }
                    $snapshots = @(Get-AvmTerraformUnitTestSnapshot -Root $Fixture.Root `
                            -ModuleTargets $Fixture.Targets -Options $Fixture.Options)
                    $snapshots[0].ProviderSources.Keys | Should -HaveCount 2
                    $snapshots[0].ProviderSources[$Fixture.Root] | Should -Contain 'registry.terraform.io/azure/alz'
                    Should -Invoke Get-AvmTerraformUnitTestProviderSource -Exactly 2
                }
            }

            It 'preserves the real library configuration and implicit local defaults without generating mappings' {
                $before = $script:fixture.After.test | ConvertTo-Json -Depth 20 -Compress
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                ($script:fixture.After.test | ConvertTo-Json -Depth 20 -Compress) | Should -BeExactly $before
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    $UnitTestPlans[0].RetainModtmMock -and
                    $UnitTestPlans[0].ProviderMockBindings.Count -eq 0 -and $UnitTestPlans[0].MockMigrationValidated
                }
            }

            It 'preserves implicit dependency defaults without restoring unused root requirements' {
                foreach ($target in $script:fixture.Targets) {
                    $script:fixture.Snapshots[0].ProviderRequirements[$target.Path].Remove('random')
                }
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    $UnitTestPlans[0].ProviderMockBindings.Count -eq 0 -and $UnitTestPlans[0].MockMigrationValidated
                }
            }

            It 'preserves an authored same-provider <Binding> library mapping without rewriting it' -TestCases @(
                @{ Binding = 'default'; Alias = $false }
                @{ Binding = 'literal alias'; Alias = $true }
            ) {
                param($Alias)
                $reference = if ($Alias) { 'alz.library' } else { 'alz' }
                foreach ($test in @($script:fixture.Before.test, $script:fixture.After.test)) {
                    if ($Alias) {
                        $test.providers[$reference] = $test.providers.alz
                        $test.providers.Remove('alz')
                        $test.providers[$reference].mptf.attributes.alias = 'library'
                        $test.providers[$reference].mptf.block_address = 'provider.alz.library'
                    }
                    foreach ($run in $test.runs.Values) {
                        $run.mptf.attributes.providers = "{ alz = $reference /* local fixture */, azapi = azapi, modtm = modtm }"
                    }
                }
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    $UnitTestPlans[0].ProviderMockBindings.Count -eq 0 -and $UnitTestPlans[0].MockMigrationValidated
                }
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
            }

            It 'adds only the introduced AzAPI binding to a proven mixed-provider mapping' {
                foreach ($target in $script:fixture.Targets) {
                    $script:fixture.Snapshots[0].ProviderRequirements[$target.Path].Remove('azapi')
                    $script:fixture.Snapshots[0].ProviderSources[$target.Path] =
                        @($script:fixture.Snapshots[0].ProviderSources[$target.Path] | Where-Object { $_ -notlike '*/azapi' })
                }
                foreach ($test in @($script:fixture.Before.test, $script:fixture.After.test)) {
                    foreach ($run in $test.runs.Values) {
                        $run.mptf.attributes.providers = '{ alz = alz /* local fixture */, modtm = modtm }'
                    }
                }
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    $UnitTestPlans[0].ProviderMockBindings.root -ceq
                    "{ alz = alz /* local fixture */, modtm = modtm `n  azapi = azapi`n}"
                }
            }

            It 'rejects <Unsafe> without changing any test or relaxing Azure mock coverage' -TestCases @(
                @{ Unsafe = 'an unknown library source' }
                @{ Unsafe = 'an unapproved real provider implementation' }
                @{ Unsafe = 'missing original configuration proof' }
                @{ Unsafe = 'source proof belonging only to another run' }
                @{ Unsafe = 'a newly declared real library provider' }
                @{ Unsafe = 'an unknown real alias' }
                @{ Unsafe = 'inconsistent real provider identity' }
                @{ Unsafe = 'incomplete native real provider metadata' }
                @{ Unsafe = 'an aliased provider requirement' }
                @{ Unsafe = 'a remote library reference' }
                @{ Unsafe = 'parent traversal in a library reference' }
                @{ Unsafe = 'a computed library reference' }
                @{ Unsafe = 'a changed library provider version' }
                @{ Unsafe = 'a real Azure provider' }
                @{ Unsafe = 'a real Azure provider under a library name' }
                @{ Unsafe = 'an aliased target key' }
                @{ Unsafe = 'a cross-provider binding' }
                @{ Unsafe = 'an omitted required Azure mock' }
                @{ Unsafe = 'an omitted required dependency mock' }
                @{ Unsafe = 'an originally omitted library binding' }
                @{ Unsafe = 'a mocked provider changed to real' }
                @{ Unsafe = 'a newly introduced unmocked local provider' }
            ) {
                param($Unsafe)
                $snapshot = $script:fixture.Snapshots[0]
                switch ($Unsafe) {
                    'an unknown library source' {
                        $snapshot.ProviderRequirements[$script:fixture.Root].alz.source = 'untrusted/alz'
                    }
                    'an unapproved real provider implementation' {
                        $snapshot.ProviderRequirements[$script:fixture.Root].alz.source = 'untrusted/alz'
                        $snapshot.ProviderSources[$script:fixture.Root] += 'registry.terraform.io/untrusted/alz'
                        $script:fixture.Options.EnvVars['AVM_TEST_LIBRARY_SOURCE'] = 'untrusted/alz'
                    }
                    'missing original configuration proof' { $snapshot.ProviderSources.Clear() }
                    'source proof belonging only to another run' { $snapshot.ProviderSources.Remove($script:fixture.Root) }
                    'a newly declared real library provider' { $script:fixture.Before.test.providers.Clear() }
                    'an unknown real alias' {
                        $script:fixture.After.test.runs.root.mptf.attributes.providers =
                            '{ alz = alz.unknown, azapi = azapi, modtm = modtm }'
                    }
                    'inconsistent real provider identity' {
                        $script:fixture.Before.test.providers.alz.mptf.block_labels = @('azapi')
                    }
                    'incomplete native real provider metadata' {
                        $script:fixture.Before.test.providers.alz.mptf.Remove('is_empty')
                    }
                    'an aliased provider requirement' {
                        $snapshot.ProviderRequirements[$script:fixture.Root].alz.configuration_aliases = @('alz.other')
                    }
                    'a remote library reference' {
                        $script:fixture.Before.test.providers.alz.mptf.attributes.library_references[0].custom_url = 'https://example.test/library'
                    }
                    'parent traversal in a library reference' {
                        $script:fixture.Before.test.providers.alz.mptf.attributes.library_references[0].custom_url = './../library'
                    }
                    'a computed library reference' {
                        $script:fixture.Before.test.providers.alz.mptf.attributes.library_references[0].custom_url = './${var.library}'
                    }
                    'a changed library provider version' {
                        $snapshot.ProviderRequirements[$script:fixture.Root].alz.version = '~> 0.20'
                    }
                    'a real Azure provider' { $script:fixture.After.test.providers.azapi = @{} }
                    'a real Azure provider under a library name' {
                        $snapshot.ProviderRequirements[$script:fixture.Root].alz.source = 'Azure/azapi'
                        $script:fixture.Options.EnvVars['AVM_TEST_LIBRARY_SOURCE'] = 'Azure/azapi'
                    }
                    'an aliased target key' {
                        $script:fixture.After.test.runs.root.mptf.attributes.providers =
                            '{ alz.library = alz, azapi = azapi, modtm = modtm }'
                    }
                    'a cross-provider binding' {
                        $script:fixture.After.test.runs.root.mptf.attributes.providers =
                            '{ alz = azapi, azapi = azapi, modtm = modtm }'
                    }
                    'an omitted required Azure mock' {
                        $script:fixture.After.test.runs.root.mptf.attributes.providers = '{ alz = alz, modtm = modtm }'
                    }
                    'an omitted required dependency mock' {
                        $script:fixture.After.test.runs.root.mptf.attributes.providers = '{ alz = alz, azapi = azapi }'
                    }
                    'an originally omitted library binding' {
                        foreach ($test in @($script:fixture.Before.test, $script:fixture.After.test)) {
                            $test.runs.root.mptf.attributes.providers = '{ azapi = azapi, modtm = modtm }'
                        }
                    }
                    'a mocked provider changed to real' {
                        $script:fixture.Before.test.mock_providers.alz = @{ mptf = @{ is_empty = $true } }
                    }
                    'a newly introduced unmocked local provider' {
                        $snapshot.ProviderSources[$script:fixture.Root] =
                            @($snapshot.ProviderSources[$script:fixture.Root] | Where-Object { $_ -notlike '*/time' })
                    }
                }
                { Invoke-UnitMigrationFixture -Fixture $script:fixture } |
                    Should -Throw '*introduced providers need default mocks or complete known alias bindings*'
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
            }
        }

        Context 'retained random mock bindings' {
            BeforeEach {
                foreach ($target in $script:fixture.Targets) {
                    $script:fixture.Before.modules[$target.Path].variables.location = @{ required = $true }
                }
                $script:fixture.After.test.mock_providers.random = @{
                    mptf = @{ is_empty = $false; attributes = @{} }
                }
                Mock Test-AvmTerraformScopedRandomProviderInUse -ModuleName Avm.Authoring { $true }
                Mock Get-AvmTerraformUnitTestProviderSource -ModuleName Avm.Authoring {
                    @('registry.terraform.io/azure/azapi', 'registry.terraform.io/hashicorp/random')
                }
                Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                    [pscustomobject]@{ ExitCode = 0; StdOut = 'true'; StdErr = '' }
                } -ParameterFilter { $ArgumentList[0] -eq 'debug' }
            }

            It 'binds all retained mocks only in the selected target without its own requirement' {
                $script:fixture.After.test.mock_providers.azurerm = @{ mptf = @{ is_empty = $true } }
                $script:fixture.Options.EnvVars['AVM_TEST_OWNER_PATH'] = $script:fixture.Root
                Mock Get-AvmTerraformUnitTestRequiredProvider -ModuleName Avm.Authoring {
                    if ($Path -ceq $Options.EnvVars['AVM_TEST_OWNER_PATH']) {
                        return @{ azapi = @{ source = 'Azure/azapi' }; random = @{ source = 'hashicorp/random' } }
                    }
                    return @{ azapi = @{ source = 'Azure/azapi' } }
                }
                Mock Get-AvmTerraformUnitTestProviderSource -ModuleName Avm.Authoring {
                    @('registry.terraform.io/azure/azapi', 'registry.terraform.io/hashicorp/random', 'registry.terraform.io/hashicorp/azurerm')
                }
                $before = $script:fixture.After.test | ConvertTo-Json -Depth 20 -Compress
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                ($script:fixture.After.test | ConvertTo-Json -Depth 20 -Compress) | Should -BeExactly $before
                Should -Invoke Get-AvmTerraformUnitTestRequiredProvider -ModuleName Avm.Authoring -Exactly 2
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    $ArgumentList[0] -eq 'transform' -and
                    $ArgumentList -ccontains ('provider_mock_bindings=' +
                        (ConvertTo-Json -InputObject @{ child = "{`n  azapi = azapi`n  azurerm = azurerm`n  random = random`n}" } -Compress))
                }
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    $ArgumentList[0] -eq 'debug' -and
                    $ArgumentList[-1].Contains('provider_mocks["child"].dynamic_block_body')
                }
            }

            It 'includes the replacement AzAPI mock without binding the retired ModTM mock' {
                $script:fixture.After.test.mock_providers.Remove('azapi')
                $script:fixture.After.test.mock_providers.modtm = @{ mptf = @{ is_empty = $true } }
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    $ArgumentList[0] -eq 'transform' -and
                    @($ArgumentList | Where-Object {
                            $_ -like 'provider_mock_bindings=*' -and
                            $_.Contains('azapi = azapi') -and $_.Contains('random = random') -and -not $_.Contains('modtm')
                        }).Count -eq 1
                }
            }

            It 'leaves direct random requirements and their implicit bindings alone' {
                Mock Get-AvmTerraformUnitTestRequiredProvider -ModuleName Avm.Authoring {
                    @{ azapi = @{ source = 'Azure/azapi' }; random = @{ source = 'hashicorp/random' } }
                }
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
            }

            It 'does not retain or bind obsolete empty random mocks' {
                Mock Test-AvmTerraformScopedRandomProviderInUse -ModuleName Avm.Authoring { $false }
                $script:fixture.After.test.mock_providers.random.mptf.is_empty = $true
                Mock Get-AvmTerraformUnitTestProviderSource -ModuleName Avm.Authoring {
                    @('registry.terraform.io/azure/azapi')
                }
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                Should -Invoke Get-AvmTerraformUnitTestRequiredProvider -ModuleName Avm.Authoring -Exactly 2
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
            }

            It 'does not impose mappings on uninstrumented targets' {
                foreach ($target in $script:fixture.Targets) {
                    $target.Profiles = @('module', 'common')
                }
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                Should -Invoke Get-AvmTerraformUnitTestRequiredProvider -ModuleName Avm.Authoring -Exactly 0
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
            }

            It 'preserves complete authored or previously generated mappings' {
                foreach ($run in $script:fixture.After.test.runs.Values) {
                    $run.mptf.attributes.providers = '{ random = random, azapi = azapi }'
                }
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
            }

            It 'does not bind a random mock to a target that only uses AzAPI' {
                Mock Get-AvmTerraformUnitTestProviderSource -ModuleName Avm.Authoring {
                    @('registry.terraform.io/azure/azapi')
                }
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
            }

            It 'excludes a mock used only by another target' {
                $script:fixture.After.test.mock_providers.time = @{ mptf = @{ is_empty = $true } }
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    $ArgumentList[0] -eq 'transform' -and
                    @($ArgumentList | Where-Object { $_ -like 'provider_mock_bindings=*' -and $_.Contains('time') }).Count -eq 0
                }
            }

            It 'rejects unsafe bindings before changing any test file: <Unsafe>' -TestCases @(
                @{ Unsafe = 'random alias' }
                @{ Unsafe = 'unrelated alias' }
                @{ Unsafe = 'real random' }
                @{ Unsafe = 'real unrelated' }
                @{ Unsafe = 'partial mapping' }
                @{ Unsafe = 'remapped mapping' }
                @{ Unsafe = 'missing AzAPI mock' }
            ) {
                param($Unsafe)
                switch ($Unsafe) {
                    'random alias' { $script:fixture.After.test.mock_providers['random.alternate'] = @{ mptf = @{ is_empty = $true } } }
                    'unrelated alias' { $script:fixture.After.test.mock_providers['time.alternate'] = @{ mptf = @{ is_empty = $true } } }
                    'real random' { $script:fixture.After.test.providers.random = @{} }
                    'real unrelated' { $script:fixture.After.test.providers.time = @{} }
                    'partial mapping' { $script:fixture.After.test.runs.root.mptf.attributes.providers = '{ random = random }' }
                    'remapped mapping' { $script:fixture.After.test.runs.root.mptf.attributes.providers = '{ random = random, azapi = azapi.alternate }' }
                    'missing AzAPI mock' { $script:fixture.After.test.mock_providers.Remove('azapi') }
                }
                { Invoke-UnitMigrationFixture -Fixture $script:fixture } | Should -Throw '*Cannot automatically migrate unit test*'
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
            }

            It 'rejects unsupported native mapping capabilities before cleanup' -TestCases @(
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
                { Invoke-UnitMigrationFixture -Fixture $script:fixture } | Should -Throw '*provider bindings*'
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0 -ParameterFilter {
                    $ArgumentList[0] -in @('transform', 'clean-backup')
                }
            }

            It 'does not change provider bindings under WhatIf' {
                Invoke-UnitMigrationFixture -Fixture $script:fixture -WhatIf
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
            }
        }

        Context 'retained ModTM mock bindings' {
            BeforeEach {
                foreach ($target in $script:fixture.Targets) {
                    $script:fixture.Before.modules[$target.Path].variables.location = @{ required = $true }
                }
                $script:fixture.After.test.mock_providers.modtm = @{ mptf = @{ is_empty = $true } }
                Mock Get-AvmTerraformUnitTestRequiredProvider -ModuleName Avm.Authoring {
                    @{ azapi = @{ source = 'Azure/azapi' }; modtm = @{ source = 'Azure/modtm' } }
                }
                Mock Get-AvmTerraformUnitTestProviderSource -ModuleName Avm.Authoring {
                    @('registry.terraform.io/azure/azapi', 'registry.terraform.io/azure/modtm')
                }
                Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                    [pscustomobject]@{ ExitCode = 0; StdOut = 'true'; StdErr = '' }
                }
            }

            It 'retains direct ModTM requirements and complete explicit mock mappings' {
                foreach ($run in $script:fixture.After.test.runs.Values) {
                    $run.mptf.attributes.providers = '{ azapi = azapi, modtm = modtm }'
                }
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    $UnitTestPlans[0].RetainModtmMock -and
                    $UnitTestPlans[0].ProviderMockBindings.Count -eq 0 -and
                    $UnitTestPlans[0].RetainedProviderReferences.modtm -eq 2 -and
                    $UnitTestPlans[0].RetiredProviderReferences.modtm -eq 0
                }
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
            }

            It 'retires only a legacy ModTM source mock that its owning module cannot bind' {
                $script:fixture.After.test.runs.Remove('root')
                $script:fixture.After.test.run_modules.Remove('root')
                $script:fixture.Before.test.runs.Remove('root')
                $script:fixture.Before.test.run_modules.Remove('root')
                $legacyMock = @{
                    mptf      = @{
                        is_empty      = $false
                        attributes    = @{}
                        block_type    = 'mock_provider'
                        block_labels  = @('modtm')
                        block_address = 'mock_provider.modtm'
                    }
                    mock_data = @(@{
                            mptf = @{
                                block_labels = @('modtm_module_source')
                                attributes   = @{ defaults = @{
                                        module_source  = 'registry.terraform.io/Azure/avm-res-example/azurerm'
                                        module_version = '0.1.0'
                                    } }
                            }
                        })
                }
                $script:fixture.After.test.mock_providers.modtm =
                    $legacyMock | ConvertTo-Json -Depth 10 | ConvertFrom-Json -AsHashtable
                $script:fixture.Before.test.mock_providers.modtm =
                    $legacyMock | ConvertTo-Json -Depth 10 | ConvertFrom-Json -AsHashtable
                foreach ($test in @($script:fixture.Before.test, $script:fixture.After.test)) {
                    $test.runs.child.mptf.attributes.providers = '{ azapi = azapi, modtm = modtm }'
                }
                $script:fixture.Options.EnvVars['AVM_TEST_OWNER_PATH'] = $script:fixture.Root
                Mock Get-AvmTerraformUnitTestRequiredProvider -ModuleName Avm.Authoring {
                    if ($Path -ceq $Options.EnvVars['AVM_TEST_OWNER_PATH']) {
                        return @{ azapi = @{ source = 'Azure/azapi' } }
                    }
                    return @{ azapi = @{ source = 'Azure/azapi' }; modtm = @{ source = 'Azure/modtm' } }
                }
                Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                    $output = if ($ArgumentList[-1] -ceq 'data.module.unit_test_modtm_calls.result') { '{}' } else { 'true' }
                    [pscustomobject]@{ ExitCode = 0; StdOut = $output; StdErr = '' }
                }
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    -not $UnitTestPlans[0].RetainModtmMock -and
                    $UnitTestPlans[0].RetiredMockNames -contains 'modtm' -and
                    $UnitTestPlans[0].ProviderMockBindings.child -ceq '{ azapi = azapi,    }' -and
                    $UnitTestPlans[0].RetiredProviderReferences.modtm -eq 1 -and
                    $UnitTestPlans[0].RetainedProviderReferences.modtm -eq 0
                }
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    $ArgumentList[0] -eq 'transform' -and
                    @($ArgumentList | Where-Object { $_ -ceq 'retired_mock_provider_names=["modtm"]' }).Count -eq 1 -and
                    @($ArgumentList | Where-Object { $_ -like 'provider_mock_bindings=*' }).Count -eq 0
                }
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    $ArgumentList[0] -eq 'transform' -and
                    @($ArgumentList | Where-Object { $_ -ceq 'retired_mock_provider_names=["modtm"]' }).Count -eq 1 -and
                    @($ArgumentList | Where-Object {
                            $_ -like 'provider_mock_bindings=*' -and $_.Contains('azapi = azapi') -and -not $_.Contains('modtm')
                        }).Count -eq 1
                }
            }

            It 'requires review instead of deleting authored non-telemetry ModTM mock data' {
                $script:fixture.After.test.mock_providers.modtm = @{
                    mptf          = @{
                        is_empty      = $false
                        attributes    = @{}
                        block_type    = 'mock_provider'
                        block_labels  = @('modtm')
                        block_address = 'mock_provider.modtm'
                    }
                    mock_resource = @(@{
                            mptf = @{
                                block_labels = @('modtm_resource')
                                attributes   = @{ defaults = @{ value = 'authored' } }
                            }
                        })
                }
                $script:fixture.Options.EnvVars['AVM_TEST_OWNER_PATH'] = $script:fixture.Root
                Mock Get-AvmTerraformUnitTestRequiredProvider -ModuleName Avm.Authoring {
                    if ($Path -ceq $Options.EnvVars['AVM_TEST_OWNER_PATH']) {
                        return @{ azapi = @{ source = 'Azure/azapi' } }
                    }
                    return @{ azapi = @{ source = 'Azure/azapi' }; modtm = @{ source = 'Azure/modtm' } }
                }
                { Invoke-UnitMigrationFixture -Fixture $script:fixture } |
                    Should -Throw '*owning module must explicitly declare Azure/modtm*'
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
            }

            It 'ensures introduced AzAPI coverage with a required nonempty ModTM mock and <Binding> bindings' -TestCases @(
                @{ Binding = 'implicit'; Explicit = $false }
                @{ Binding = 'explicit'; Explicit = $true }
            ) {
                param($Explicit)
                $script:fixture.After.test.mock_providers.Remove('azapi')
                $script:fixture.After.test.mock_providers.azurerm = @{ mptf = @{ is_empty = $true } }
                $script:fixture.After.test.mock_providers.modtm = @{
                    mptf = @{ is_empty = $false; attributes = @{} }
                    mock_resource = @(@{ mptf = @{ block_labels = @('modtm_telemetry'); attributes = @{ defaults = @{ tags = @{ fixture = 'mock-only' } } } } })
                }
                $script:fixture.Options.EnvVars['AVM_TEST_OWNER_PATH'] = $script:fixture.Root
                Mock Get-AvmTerraformUnitTestRequiredProvider -ModuleName Avm.Authoring {
                    $requirements = @{ azapi = @{ source = 'Azure/azapi' }; azurerm = @{ source = 'hashicorp/azurerm' } }
                    if ($Path -ceq $Options.EnvVars['AVM_TEST_OWNER_PATH']) {
                        $requirements.modtm = @{ source = 'Azure/modtm' }
                    }
                    $requirements
                }
                Mock Get-AvmTerraformUnitTestProviderSource -ModuleName Avm.Authoring {
                    @('registry.terraform.io/azure/azapi', 'registry.terraform.io/hashicorp/azurerm', 'registry.terraform.io/azure/modtm')
                }
                Mock Get-AvmTerraformUnitTestModtmRequirementPlan -ModuleName Avm.Authoring {
                    $RequiredProviders[$Path].modtm = @{ source = 'Azure/modtm' }
                }
                if ($Explicit) {
                    $script:fixture.Before.test.mock_providers = $script:fixture.After.test.mock_providers
                    $originalRequirements = @{}
                    $originalSources = @{}
                    foreach ($path in @($script:fixture.Root, $script:fixture.Child)) {
                        $originalRequirements[$path] = @{
                            azurerm = @{ source = 'hashicorp/azurerm' }
                            modtm = @{ source = 'Azure/modtm' }
                        }
                        $originalSources[$path] = @('registry.terraform.io/hashicorp/azurerm', 'registry.terraform.io/azure/modtm')
                    }
                    $script:fixture.Snapshots[0] | Add-Member -NotePropertyName ProviderRequirements -NotePropertyValue $originalRequirements
                    $script:fixture.Snapshots[0] | Add-Member -NotePropertyName ProviderSources -NotePropertyValue $originalSources
                    foreach ($run in $script:fixture.After.test.runs.Values) {
                        $run.mptf.attributes.providers = '{ azurerm = azurerm, modtm = modtm }'
                    }
                }
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    $UnitTestPlans[0].AddDefaultAzapiMock -and $UnitTestPlans[0].RetainModtmMock -and
                    $UnitTestPlans[0].MockMigrationValidated
                }
                if ($Explicit) {
                    Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                        $UnitTestPlans[0].ProviderMockBindings.root.Contains('azapi = azapi') -and
                        $UnitTestPlans[0].ProviderMockBindings.root.Contains('modtm = modtm')
                    }
                }
                else {
                    Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                        $UnitTestPlans[0].ProviderMockBindings.Count -eq 0
                    }
                }
            }

            It 'does not borrow a child alias binding to cover the root run' {
                $script:fixture.After.test.mock_providers.Remove('modtm')
                $script:fixture.After.test.mock_providers['modtm.unit'] = New-UnitProviderAlias -Provider modtm
                $script:fixture.After.test.runs.child.mptf.attributes.providers = '{ azapi = azapi, modtm = modtm.unit }'
                Mock Get-AvmTerraformUnitTestRequiredProvider -ModuleName Avm.Authoring {
                    @{ azapi = @{ source = 'Azure/azapi' } }
                }
                Mock Get-AvmTerraformUnitTestModtmRequirementPlan -ModuleName Avm.Authoring {
                    $RequiredProviders[$Path].modtm = @{ source = 'Azure/modtm' }
                }
                { Invoke-UnitMigrationFixture -Fixture $script:fixture } | Should -Throw '*Cannot automatically migrate unit test*'
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0 -ParameterFilter {
                    $ArgumentList[0] -in @('transform', 'clean-backup')
                }
            }

            It 'retires only the unused selected target binding while keeping the required mock' {
                $script:fixture.Options.EnvVars['AVM_TEST_OWNER_PATH'] = $script:fixture.Root
                foreach ($run in $script:fixture.After.test.runs.Values) {
                    $run.mptf.attributes.providers = '{ azapi = azapi, modtm = modtm }'
                }
                Mock Get-AvmTerraformUnitTestProviderSource -ModuleName Avm.Authoring {
                    if ($Path -ceq $Options.EnvVars['AVM_TEST_OWNER_PATH']) {
                        return @('registry.terraform.io/azure/azapi', 'registry.terraform.io/azure/modtm')
                    }
                    return @('registry.terraform.io/azure/azapi')
                }
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    $UnitTestPlans[0].RetainModtmMock -and
                    $UnitTestPlans[0].ProviderMockBindings.Count -eq 1 -and
                    $UnitTestPlans[0].ProviderMockBindings.child -ceq '{ azapi = azapi,    }' -and
                    $UnitTestPlans[0].RetainedProviderReferences.modtm -eq 1 -and
                    $UnitTestPlans[0].RetiredProviderReferences.modtm -eq 1
                }
            }

            It 'requires review for a nonempty retained ModTM binding in an unused child' {
                $script:fixture.After.test.mock_providers.modtm = @{
                    mptf = @{ is_empty = $false; attributes = @{} }
                    mock_resource = @(@{ mptf = @{ block_labels = @('modtm_telemetry'); attributes = @{ defaults = @{ tags = @{ fixture = 'mock-only' } } } } })
                }
                $script:fixture.Options.EnvVars['AVM_TEST_OWNER_PATH'] = $script:fixture.Root
                foreach ($run in $script:fixture.After.test.runs.Values) {
                    $run.mptf.attributes.providers = '{ azapi = azapi, modtm = modtm }'
                }
                Mock Get-AvmTerraformUnitTestProviderSource -ModuleName Avm.Authoring {
                    if ($Path -ceq $Options.EnvVars['AVM_TEST_OWNER_PATH']) {
                        return @('registry.terraform.io/azure/azapi', 'registry.terraform.io/azure/modtm')
                    }
                    return @('registry.terraform.io/azure/azapi')
                }
                { Invoke-UnitMigrationFixture -Fixture $script:fixture } | Should -Throw '*run provider mappings*'
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
            }

            It 'does not let an unselected owner retain a selected child unused mock' {
                $script:fixture.After.test.runs.Remove('root')
                $script:fixture.After.test.run_modules.Remove('root')
                $script:fixture.Before.test.runs.Remove('root')
                $script:fixture.Before.test.run_modules.Remove('root')
                Mock Get-AvmTerraformUnitTestProviderSource -ModuleName Avm.Authoring {
                    @('registry.terraform.io/azure/azapi')
                }
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                    param($Fixture)
                    Should -Invoke Get-AvmTerraformUnitTestProviderSource -Exactly 1 -ParameterFilter { $Path -ceq $Fixture.Child }
                }
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    -not $UnitTestPlans[0].RetainModtmMock
                }
            }

            It 'preserves implicit required mocks when the selected target inherits ModTM without declaring it' {
                Mock Get-AvmTerraformUnitTestRequiredProvider -ModuleName Avm.Authoring {
                    @{ azapi = @{ source = 'Azure/azapi' } }
                }
                Mock Get-AvmTerraformUnitTestModtmRequirementPlan -ModuleName Avm.Authoring {
                    $RequiredProviders[$Path].modtm = @{ source = 'registry.terraform.io/azure/modtm' }
                }
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0 -ParameterFilter {
                    $ArgumentList[0] -eq 'transform'
                }
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    $UnitTestPlans[0].RetainModtmMock -and $UnitTestPlans[0].ProviderMockBindings.Count -eq 0 -and
                    $UnitTestPlans[0].MockMigrationValidated
                }
            }

            It 'rejects an unproven provider source before changing any test' -TestCases @(
                @{ Source = 'registry.terraform.io/hashicorp/modtm' }
                @{ Source = 'example.com/untrusted/modtm' }
            ) {
                param($Source)
                $script:fixture.Options.EnvVars['AVM_TEST_MODTM_SOURCE'] = $Source
                Mock Get-AvmTerraformUnitTestProviderSource -ModuleName Avm.Authoring {
                    @('registry.terraform.io/azure/azapi', $Options.EnvVars['AVM_TEST_MODTM_SOURCE'])
                }
                { Invoke-UnitMigrationFixture -Fixture $script:fixture } | Should -Throw '*unexpected ModTM provider source*'
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
            }

            It 'rejects real or aliased ModTM providers before retaining a mock: <Shape>' -TestCases @(
                @{ Shape = 'real' }
                @{ Shape = 'aliased' }
            ) {
                param($Shape)
                if ($Shape -eq 'real') {
                    $script:fixture.After.test.providers.modtm = @{}
                }
                else {
                    $script:fixture.After.test.mock_providers['modtm.alternate'] = @{ mptf = @{ is_empty = $false } }
                }
                { Invoke-UnitMigrationFixture -Fixture $script:fixture } | Should -Throw '*Cannot automatically migrate unit test*'
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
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
                    Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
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
                    Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
                }

                It 'rejects ambiguous mock bindings even when no location input is needed' -TestCases @(
                    @{ Unsafe = 'source' }
                    @{ Unsafe = 'real' }
                    @{ Unsafe = 'alias' }
                    @{ Unsafe = 'mapping' }
                    @{ Unsafe = 'duplicate' }
                ) {
                    param($Unsafe)
                    switch ($Unsafe) {
                        source { $script:fixture.After.test.mock_providers.azapi.mptf.attributes.source = './mocks' }
                        real { $script:fixture.After.test.providers.azapi = @{} }
                        alias { $script:fixture.After.test.mock_providers['azapi.alternate'] = @{ mptf = @{ is_empty = $true } } }
                        mapping { $script:fixture.After.test.runs.root.mptf.attributes.providers = '{ azapi = azapi.alternate }' }
                        duplicate {
                            $script:fixture.After.test.mock_providers.azapi.mock_data +=
                                $script:fixture.After.test.mock_providers.azapi.mock_data[0]
                        }
                    }
                    { Invoke-UnitMigrationFixture -Fixture $script:fixture } | Should -Throw '*Cannot automatically migrate unit test*'
                    Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
                    Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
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
                    Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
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
                    Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
                    Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0 -ParameterFilter {
                        $ArgumentList[0] -in @('transform', 'clean-backup')
                    }
                }

                It 'does not change customized mocks under WhatIf' {
                    Invoke-UnitMigrationFixture -Fixture $script:fixture -WhatIf
                    Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
                    Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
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

            It 'plans distinct default and aliased client IDs and lossless retired bindings' {
                $script:fixture.After.test.runs.root.mptf.attributes.providers =
                    '{ azapi = azapi.alternate, modtm = modtm, random = random }'
                $before = $script:fixture.After.test | ConvertTo-Json -Depth 20 -Compress
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                ($script:fixture.After.test | ConvertTo-Json -Depth 20 -Compress) | Should -BeExactly $before
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    $UnitTestPlans[0].MockMigrationValidated -and
                    -not $UnitTestPlans[0].AddDefaultAzapiMock -and
                    $UnitTestPlans[0].TelemetrySubscriptionResourceIds.azapi -ceq '/subscriptions/11111111-1111-1111-1111-111111111111' -and
                    $UnitTestPlans[0].TelemetrySubscriptionResourceIds['azapi.alternate'] -ceq '/subscriptions/22222222-2222-2222-2222-222222222222' -and
                    $UnitTestPlans[0].RetiredProviderReferences.modtm -eq 1 -and
                    $UnitTestPlans[0].RetiredProviderReferences.random -eq 1 -and
                    $UnitTestPlans[0].ProviderMockBindings.root -ceq '{ azapi = azapi.alternate,       }'
                }
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    $ArgumentList[0] -eq 'debug' -and
                    $ArgumentList[-1].Contains('telemetry_mock["azapi"].match_nested_block_labels') -and
                    $ArgumentList[-1].Contains('telemetry_mock["azapi.alternate"].merge_object_attributes') -and
                    $ArgumentList[-1].Contains('provider_mocks["root"].dynamic_block_body')
                }
            }

            It 'preserves known aliased target bindings while retiring unused providers' {
                $script:fixture.After.test.runs.root.mptf.attributes.providers =
                    '{ azapi = azapi.alternate, azapi.alternate = azapi.alternate, modtm = modtm, random = random }'
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    $UnitTestPlans[0].MockMigrationValidated -and
                    $UnitTestPlans[0].ProviderMockBindings.root -ceq '{ azapi = azapi.alternate, azapi.alternate = azapi.alternate,       }' -and
                    $UnitTestPlans[0].TelemetrySubscriptionResourceIds['azapi.alternate'] -ceq '/subscriptions/22222222-2222-2222-2222-222222222222'
                }
            }

            It 'retains a rewritten alias binding for run label <Label>' -ForEach @(
                @{ Label = 'keys' }
                @{ Label = 'Values' }
                @{ Label = 'count' }
            ) {
                foreach ($state in @($script:fixture.Before, $script:fixture.After)) {
                    $state.test.runs[$Label] = $state.test.runs['root']
                    $state.test.run_modules[$Label] = $state.test.run_modules['root']
                    $state.test.runs.Remove('root')
                    $state.test.run_modules.Remove('root')
                }
                $script:fixture.After.test.runs[$Label].mptf.attributes.providers =
                    '{ azapi = azapi.alternate, modtm = modtm, random = random }'
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    $UnitTestPlans[0].ProviderMockBindings.get_Count() -eq 1 -and
                    $UnitTestPlans[0].ProviderMockBindings[$Label] -ceq '{ azapi = azapi.alternate,       }'
                }
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    $ArgumentList[0] -eq 'debug' -and
                    $ArgumentList[-1].Contains("provider_mocks[`"$Label`"].dynamic_block_body")
                }
            }

            It 'requests a default replacement without confusing it with the existing alias' {
                $script:fixture.After.test.mock_providers.Remove('azapi')
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    $UnitTestPlans[0].AddDefaultAzapiMock -and
                    $UnitTestPlans[0].TelemetrySubscriptionResourceIds.Count -eq 1 -and
                    $UnitTestPlans[0].TelemetrySubscriptionResourceIds.ContainsKey('azapi.alternate')
                }
            }

            It 'accepts an alias-only mock when every run explicitly binds that known alias' {
                $script:fixture.After.test.mock_providers.Remove('azapi')
                $script:fixture.After.test.mock_providers.Remove('modtm')
                foreach ($run in $script:fixture.After.test.runs.Values) {
                    $run.mptf.attributes.providers = '{ azapi = azapi.alternate }'
                }
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    $UnitTestPlans[0].MockMigrationValidated -and
                    -not $UnitTestPlans[0].AddDefaultAzapiMock -and
                    $UnitTestPlans[0].ProviderMockBindings.Count -eq 0 -and
                    $UnitTestPlans[0].TelemetrySubscriptionResourceIds.Count -eq 1
                }
            }

            It 'does not treat an unbound alias as a default provider' {
                $script:fixture.After.test.mock_providers.Remove('azapi')
                $script:fixture.After.test.mock_providers.Remove('modtm')
                $script:fixture.After.test.runs.root.mptf.attributes.providers = '{ azapi = azapi.alternate }'
                { Invoke-UnitMigrationFixture -Fixture $script:fixture } | Should -Throw '*introduced providers need default mocks*'
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
            }

            It 'preserves already complete alias bindings and client defaults without a native rewrite' {
                foreach ($name in @('azapi', 'azapi.alternate')) {
                    $script:fixture.After.test.mock_providers[$name].mock_data[0].mptf.attributes.defaults.subscription_resource_id =
                        '/subscriptions/33333333-3333-3333-3333-333333333333'
                }
                $script:fixture.After.test.runs.root.mptf.attributes.providers = '{ azapi = azapi.alternate }'
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    $UnitTestPlans[0].ProviderMockBindings.Count -eq 0 -and
                    $UnitTestPlans[0].TelemetrySubscriptionResourceIds.Count -eq 0
                }
            }

            It 'does not generate an aliased target key when binding inherited defaults' {
                Mock Test-AvmTerraformScopedRandomProviderInUse -ModuleName Avm.Authoring { $true }
                Mock Get-AvmTerraformUnitTestProviderSource -ModuleName Avm.Authoring {
                    @('registry.terraform.io/azure/azapi', 'registry.terraform.io/hashicorp/random')
                }
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    $UnitTestPlans[0].ProviderMockBindings.Count -eq 2 -and
                    $UnitTestPlans[0].ProviderMockBindings.root -ceq "{`n  azapi = azapi`n  random = random`n}" -and
                    $UnitTestPlans[0].ProviderMockBindings.child -ceq "{`n  azapi = azapi`n  random = random`n}"
                }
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
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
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
            Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                $UnitTestPlans[0].NewLocationPaths.Count -eq 2
            }
            Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -eq 'transform'
            }
        }

        It 'preserves existing null defaults during repeated telemetry migration: <Default>' -TestCases @(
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
            $script:fixture.After.test.mock_providers.Clear()
            { Invoke-UnitMigrationFixture -Fixture $script:fixture } | Should -Throw '*Cannot automatically migrate unit test*'
            Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
            Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
        }

        It 'preserves empty-file safety with <Declaration>' -TestCases @(
            @{ Declaration = 'no providers'; RealProvider = $false }
            @{ Declaration = 'a real provider'; RealProvider = $true }
        ) {
            param($RealProvider)
            foreach ($test in @($script:fixture.Before.test, $script:fixture.After.test)) {
                $test.runs.Clear()
                $test.run_modules.Clear()
                $test.mock_providers.Clear()
            }
            if ($RealProvider) {
                $script:fixture.After.test.providers.azapi = @{}
                { Invoke-UnitMigrationFixture -Fixture $script:fixture -TestContent 'provider "azapi" {}' } |
                    Should -Throw '*without real providers*'
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
            }
            else {
                Invoke-UnitMigrationFixture -Fixture $script:fixture -TestContent '# Empty authored test file.'
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    $UnitTestPlans[0].ProviderMockBindings.Count -eq 0 -and
                    -not $UnitTestPlans[0].AddDefaultAzapiMock -and
                    $UnitTestPlans[0].TelemetrySubscriptionResourceIds.Count -eq 0
                }
                Should -Invoke Get-AvmTerraformUnitTestRequiredProvider -ModuleName Avm.Authoring -Exactly 0
                [System.IO.File]::ReadAllText($script:fixture.Scope.File.FullName) | Should -BeExactly '# Empty authored test file.'
            }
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
            Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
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
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
            }
            else {
                Invoke-UnitMigrationFixture -Fixture $script:fixture
                Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
                    $UnitTestPlans[0].ProviderMockBindings.child -ceq "{ azurerm = azurerm /* retain */ `n  azapi = azapi`n}" -and
                    $UnitTestPlans[0].MockMigrationValidated
                }
            }
        }

        It 'allows an empty modtm mock to be replaced before adding the input' {
            $script:fixture.After.test.mock_providers.Clear()
            $script:fixture.After.test.mock_providers.modtm = @{ mptf = @{ is_empty = $true } }
            Invoke-UnitMigrationFixture -Fixture $script:fixture
            Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 1
            Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter { $ArgumentList[0] -eq 'transform' }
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

        It 'checks unmocked <UnmockedSource> coverage even when inputs and client defaults need no repair' -TestCases @(
            @{ UnmockedSource = 'registry.terraform.io/hashicorp/azurerm' }
            @{ UnmockedSource = 'registry.terraform.io/azure/modtm' }
        ) {
            param($UnmockedSource)
            foreach ($target in $script:fixture.Targets) {
                $script:fixture.Before.modules[$target.Path].variables.location = @{ required = $true }
            }
            $script:fixture.Options.EnvVars['AVM_TEST_UNMOCKED_SOURCE'] = $UnmockedSource
            Mock Get-AvmTerraformUnitTestProviderSource -ModuleName Avm.Authoring {
                @('registry.terraform.io/azure/azapi', $Options.EnvVars['AVM_TEST_UNMOCKED_SOURCE'])
            }
            { Invoke-UnitMigrationFixture -Fixture $script:fixture } | Should -Throw '*Cannot automatically migrate unit test*'
            Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
            Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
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

        It 'rejects remapped provider bindings even when only mock cleanup is required' {
            foreach ($target in $script:fixture.Targets) {
                $script:fixture.Before.modules[$target.Path].variables.location = @{ required = $true }
            }
            $script:fixture.After.test.mock_providers.azapi = @{ mptf = @{ is_empty = $true } }
            $script:fixture.After.test.runs.child.mptf.attributes.providers = '{ azapi = azapi.alternate }'
            { Invoke-UnitMigrationFixture -Fixture $script:fixture } | Should -Throw '*run provider mappings*'
            Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
        }

        It 'rejects a concurrently changed test file' {
            Mock Get-FileHash -ModuleName Avm.Authoring { [pscustomobject]@{ Hash = 'changed' } }
            { Invoke-UnitMigrationFixture -Fixture $script:fixture } | Should -Throw '*changed while its modules were transformed*'
            Should -Invoke Get-AvmTerraformUnitTestInspection -ModuleName Avm.Authoring -Exactly 0
            Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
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
            Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
            Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
        }

        It 'honours WhatIf without modifying mocks or running a native transform' {
            Invoke-UnitMigrationFixture -Fixture $script:fixture -WhatIf
            Should -Invoke Remove-AvmLegacyTelemetryTestMock -ModuleName Avm.Authoring -Exactly 0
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
