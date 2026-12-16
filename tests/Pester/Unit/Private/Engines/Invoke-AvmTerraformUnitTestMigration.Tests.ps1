#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $moduleRoot = Join-Path $PSScriptRoot '..' '..' '..' '..' '..' 'src' 'Avm.Authoring'
    Import-Module (Join-Path $moduleRoot 'Avm.Authoring.psd1') -Force
    . (Join-Path $PSScriptRoot '..' '..' '..' 'Helpers' 'TerraformUnitMigration.ps1')
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Terraform remote-state heredoc inspection' {
    It 'accepts an indented closing marker for <Shape> and still detects following backends' -ForEach @(
        @{ Shape = 'ordinary LF heredoc'; Operator = '<<'; Newline = "`n" }
        @{ Shape = 'ordinary CRLF heredoc'; Operator = '<<'; Newline = "`r`n" }
        @{ Shape = 'indented LF heredoc'; Operator = '<<-'; Newline = "`n" }
        @{ Shape = 'indented CRLF heredoc'; Operator = '<<-'; Newline = "`r`n" }
    ) {
        $text = @(
            'variable "lock" {'
            "  description = ${Operator}DESCRIPTION"
            '  Example only: terraform { backend "azurerm" {} }'
            '  DESCRIPTION'
            '}'
            ''
        ) -join $Newline
        InModuleScope Avm.Authoring -Parameters @{ Text = $text; Newline = $Newline } {
            param($Text, $Newline)
            Test-AvmTerraformRemoteStateDeclaration -Text $Text -Path 'fixture' | Should -BeFalse
            Test-AvmTerraformRemoteStateDeclaration `
                -Text ($Text + 'terraform { backend "azurerm" {} }' + $Newline) -Path 'fixture' |
                Should -BeTrue
        }
    }

    It 'rejects an unterminated heredoc with a marker embedded in content' {
        InModuleScope Avm.Authoring {
            $text = "locals { value = <<DESCRIPTION`n  DESCRIPTION_suffix`n}`n"
            { Test-AvmTerraformRemoteStateDeclaration -Text $text -Path 'fixture' } |
                Should -Throw '*unterminated HCL heredoc*'
        }
    }
}

Describe 'Terraform unit-test migration' {
    BeforeEach {
        $script:fixture = New-UnitMigrationFixture
        Mock Get-FileHash -ModuleName Avm.Authoring { [pscustomobject]@{ Hash = 'before' } }
        Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
            [pscustomobject]@{ ExitCode = 0; StdOut = $EnvVars['AVM_TEST_INSPECTION_JSON']; StdErr = '' }
        }
    }

    Context 'native inspection' {
        It 'passes one exact test file and an escaped local allowlist as separate arguments' {
            $result = Read-UnitMigrationInspection -Fixture $script:fixture
            $result.test.run_modules.child.dir | Should -BeExactly $script:fixture.Child
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                param($Fixture)
                Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                    $ArgumentList[0] -eq 'debug' -and
                    $ArgumentList[2] -ceq $Fixture.Root -and
                    $ArgumentList[4] -ceq 'tests/unit/scopes.tftest.hcl' -and
                    $ArgumentList[6] -ceq $Fixture.Options.ProfileDirs['unit-test-inspect'] -and
                    $ArgumentList[8] -ceq ('allowed_module_directories=' +
                        (ConvertTo-Json -InputObject @($Fixture.Root, $Fixture.Child) -Compress)) -and
                    $WorkingDirectory -ceq $Fixture.Root
                }
            }
        }

        It 'inspects both run targets with label <Label>' -ForEach @(
            @{ Label = 'Keys' }
            @{ Label = 'Values' }
            @{ Label = 'Count' }
        ) {
            foreach ($state in @($script:fixture.Before, $script:fixture.After)) {
                $state.test.runs[$Label] = $state.test.runs['root']
                $state.test.run_modules[$Label] = $state.test.run_modules['root']
                $state.test.runs.Remove('root')
                $state.test.run_modules.Remove('root')
            }
            $inspection = Read-UnitMigrationInspection -Fixture $script:fixture
            @($inspection.test.runs.get_Keys()) | Should -HaveCount 2
            $inspection.test.run_modules[$Label].dir | Should -BeExactly $script:fixture.Root
            $inspection.test.run_modules['child'].dir | Should -BeExactly $script:fixture.Child
        }

        It 'reports malformed JSON rather than treating it as an empty test' {
            { Read-UnitMigrationInspection -Fixture $script:fixture -Json 'not json' } |
                Should -Throw '*invalid MaPoTF JSON*'
        }

        It 'rejects incomplete native inspection data' -TestCases @(
            @{ Field = 'test' }
            @{ Field = 'modules' }
            @{ Field = 'runs' }
            @{ Field = 'run_modules' }
            @{ Field = 'mock_providers' }
            @{ Field = 'providers' }
            @{ Field = 'variables' }
        ) {
            param($Field)
            if ($Field -in @('test', 'modules')) {
                $script:fixture.After.Remove($Field)
            }
            else {
                $script:fixture.After.test.Remove($Field)
            }
            { Read-UnitMigrationInspection -Fixture $script:fixture } |
                Should -Throw '*Cannot inspect Terraform unit test*'
        }

        It 'does not treat <Malformed> run metadata as an explicitly empty collection' -TestCases @(
            @{ Malformed = 'missing runs'; Field = 'runs'; Shape = 'missing' }
            @{ Malformed = 'null runs'; Field = 'runs'; Shape = 'null' }
            @{ Malformed = 'array runs'; Field = 'runs'; Shape = 'array' }
            @{ Malformed = 'missing run targets'; Field = 'run_modules'; Shape = 'missing' }
            @{ Malformed = 'array run targets'; Field = 'run_modules'; Shape = 'array' }
            @{ Malformed = 'unmatched run targets'; Field = 'run_modules'; Shape = 'unmatched' }
        ) {
            param($Field, $Shape)
            $script:fixture.After.test.runs.Clear()
            $script:fixture.After.test.run_modules.Clear()
            switch ($Shape) {
                missing { $script:fixture.After.test.Remove($Field) }
                null { $script:fixture.After.test[$Field] = $null }
                array { $script:fixture.After.test[$Field] = @() }
                unmatched { $script:fixture.After.test.run_modules = $script:fixture.Before.test.run_modules }
            }
            { Read-UnitMigrationInspection -Fixture $script:fixture } |
                Should -Throw '*Cannot*unit test*'
        }

        It 'rejects remote or unknown local targets instead of assuming the owner' -TestCases @(
            @{ Kind = 'remote'; Path = $null }
            @{ Kind = 'local'; Path = 'unknown' }
        ) {
            param($Kind, $Path)
            $script:fixture.After.test.run_modules.child = @{ kind = $Kind; dir = $Path }
            { Read-UnitMigrationInspection -Fixture $script:fixture } |
                Should -Throw '*target must be a known local module*'
        }

        It 'accepts a local fixture-backed run target under the owning module root' {
            $fixtureTarget = Join-Path $script:fixture.Root 'tests' 'unit' 'fixtures' 'firewall-root'
            $null = New-Item -ItemType Directory -Path $fixtureTarget -Force
            Set-Content -LiteralPath (Join-Path $fixtureTarget 'main.tf') -Encoding utf8NoBOM -Value 'terraform {}'
            $script:fixture.After.test.run_modules.child = @{ kind = 'local'; dir = $fixtureTarget }
            $script:fixture.After.modules[$fixtureTarget] = @{ variables = @{} }

            $inspection = Read-UnitMigrationInspection -Fixture $script:fixture
            $inspection.test.run_modules.child.dir | Should -BeExactly $fixtureTarget
        }

        It 'accepts a fixture-backed run target resolved from a test-relative path' {
            $fixtureTarget = Join-Path $script:fixture.Root 'tests' 'unit' 'fixtures' 'firewall-root'
            $null = New-Item -ItemType Directory -Path $fixtureTarget -Force
            Set-Content -LiteralPath (Join-Path $fixtureTarget 'main.tf') -Encoding utf8NoBOM -Value 'terraform {}'
            $script:fixture.After.test.run_modules.child = @{
                kind = 'local'
                dir = './fixtures/firewall-root'
                source = './fixtures/firewall-root'
            }
            $null = $script:fixture.After.modules.Remove($script:fixture.Child)

            $inspection = Read-UnitMigrationInspection -Fixture $script:fixture
            $inspection.test.run_modules.child.dir | Should -BeExactly $fixtureTarget
            $inspection.modules[$fixtureTarget].variables | Should -BeOfType ([System.Collections.IDictionary])
        }

        It 'accepts a fixture-backed run target resolved from a parent-relative tests fixture path' {
            $fixtureTarget = Join-Path $script:fixture.Root 'tests' 'fixtures' 'unknown-project-identities'
            $null = New-Item -ItemType Directory -Path $fixtureTarget -Force
            Set-Content -LiteralPath (Join-Path $fixtureTarget 'main.tf') -Encoding utf8NoBOM -Value 'terraform {}'
            $script:fixture.Scope.File.FullName = Join-Path $script:fixture.Child 'tests' 'unit' 'identity_aliases.tftest.hcl'
            $script:fixture.Scope.Owner = $script:fixture.Targets[1]
            $script:fixture.Scope.RelativePath = 'tests/unit/identity_aliases.tftest.hcl'
            $script:fixture.After.test.run_modules.child = @{
                kind = 'local'
                dir = '../../tests/fixtures/unknown-project-identities'
                source = '../../tests/fixtures/unknown-project-identities'
            }
            $null = $script:fixture.After.modules.Remove($script:fixture.Child)
            $script:fixture.After.modules[$fixtureTarget] = @{ variables = @{} }

            $inspection = Read-UnitMigrationInspection -Fixture $script:fixture
            $inspection.test.run_modules.child.dir | Should -BeExactly $fixtureTarget
            $inspection.modules[$fixtureTarget].variables | Should -BeOfType ([System.Collections.IDictionary])
            InModuleScope Avm.Authoring -Parameters @{ FixtureTarget = $fixtureTarget } {
                param($FixtureTarget)
                Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                    $allowed = ConvertFrom-Json (($ArgumentList[8] -replace '^allowed_module_directories=', ''))
                    $ArgumentList[8] -like 'allowed_module_directories=*' -and $allowed -ccontains $FixtureTarget
                }
            }
        }

        It 'discovers fixtures with the legacy root target shape' {
            $fixtureTarget = Join-Path $script:fixture.Root 'tests' 'fixtures' 'legacy'
            $null = New-Item -ItemType Directory -Path $fixtureTarget -Force
            Set-Content -LiteralPath (Join-Path $fixtureTarget 'main.tf') -Encoding utf8NoBOM -Value 'terraform {}'
            $script:fixture.Targets = @(
                [pscustomobject]@{ Path = $script:fixture.Root; Scope = 'root' }
                [pscustomobject]@{ Path = $script:fixture.Child; Scope = 'module' }
            )
            $script:fixture.Scope.Owner = $script:fixture.Targets[0]
            $script:fixture.After.test.run_modules.child = @{ kind = 'local'; dir = $fixtureTarget }
            $script:fixture.After.modules[$fixtureTarget] = @{ variables = @{} }

            Read-UnitMigrationInspection -Fixture $script:fixture
            InModuleScope Avm.Authoring -Parameters @{ FixtureTarget = $fixtureTarget } {
                param($FixtureTarget)
                Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                    $allowed = ConvertFrom-Json (($ArgumentList[8] -replace '^allowed_module_directories=', ''))
                    $allowed -ccontains $FixtureTarget
                }
            }
        }

        It 'rejects a repository-local target outside tests fixtures' {
            $target = Join-Path $script:fixture.Root 'support' 'unknown'
            $null = New-Item -ItemType Directory -Path $target -Force
            Set-Content -LiteralPath (Join-Path $target 'main.tf') -Encoding utf8NoBOM -Value 'terraform {}'
            $script:fixture.Scope.File.FullName = Join-Path $script:fixture.Child 'tests' 'unit' 'outside_fixture.tftest.hcl'
            $script:fixture.Scope.Owner = $script:fixture.Targets[1]
            $script:fixture.Scope.RelativePath = 'tests/unit/outside_fixture.tftest.hcl'
            $script:fixture.After.test.run_modules.child = @{ kind = 'local'; dir = $target }
            $null = $script:fixture.After.modules.Remove($script:fixture.Child)

            { Read-UnitMigrationInspection -Fixture $script:fixture } |
                Should -Throw '*target must be a known local module*'
        }

        It 'rejects an uninspected run' {
            $script:fixture.After.test.run_modules.Remove('child')
            { Read-UnitMigrationInspection -Fixture $script:fixture } |
                Should -Throw '*run targets are incomplete*'
        }

        It 'rejects malformed run variables or location declarations' -TestCases @(
            @{ Malformed = 'run' }
            @{ Malformed = 'variables' }
            @{ Malformed = 'location' }
        ) {
            param($Malformed)
            switch ($Malformed) {
                run { $script:fixture.After.test.runs.root = @{} }
                variables { $script:fixture.After.test.runs.root.variables = @() }
                location { $script:fixture.After.modules[$script:fixture.Root].variables.location.required = 'true' }
            }
            { Read-UnitMigrationInspection -Fixture $script:fixture } |
                Should -Throw '*invalid * inspection*'
        }

        It 'propagates a failed native inspection without attempting migration' {
            Mock Invoke-AvmProcess -ModuleName Avm.Authoring { throw [System.InvalidOperationException]::new('native inspection failed') }
            { Read-UnitMigrationInspection -Fixture $script:fixture } | Should -Throw '*native inspection failed*'
        }
    }





    Context 'baseline provider-tree selection' {
        BeforeEach {
            Mock Get-AvmTerraformUnitTestInspection -ModuleName Avm.Authoring { $Scope.Inspection }
            Mock Get-AvmTerraformUnitTestRequiredProvider -ModuleName Avm.Authoring {
                @{ azapi = @{ source = 'Azure/azapi' } }
            }
            Mock Test-AvmTerraformScopedProviderInUse -ModuleName Avm.Authoring { $false }
            Mock Get-AvmTerraformUnitTestProviderSource -ModuleName Avm.Authoring {
                @('registry.terraform.io/azure/azapi')
            }
        }

        It 'does not load Terraform dependencies before fully mocked templates gain their inputs' {
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                param($Fixture)
                Mock Get-AvmTerraformTestFileScope { $Fixture.Scope }
                $snapshots = @(Get-AvmTerraformUnitTestSnapshot -Root $Fixture.Root `
                        -ModuleTargets $Fixture.Targets -Options $Fixture.Options)
                $snapshots[0].ProviderSources.Count | Should -Be 0
                Should -Invoke Get-AvmTerraformUnitTestProviderSource -Exactly 0
                Should -Invoke Test-AvmTerraformScopedProviderInUse -Exactly 2 -ParameterFilter {
                    $IncludeSelectedExamples -and $TargetPaths.Count -eq 2
                }
            }
        }

        It 'retains native baseline proof for a possible unmocked <LocalProvider> dependency' -TestCases @(
            @{ LocalProvider = 'random' }
            @{ LocalProvider = 'time' }
        ) {
            param($LocalProvider)
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture; LocalProvider = $LocalProvider } {
                param($Fixture, $LocalProvider)
                Mock Get-AvmTerraformTestFileScope { $Fixture.Scope }
                Mock Test-AvmTerraformScopedProviderInUse { $Provider -ceq $LocalProvider }
                $snapshots = @(Get-AvmTerraformUnitTestSnapshot -Root $Fixture.Root `
                        -ModuleTargets $Fixture.Targets -Options $Fixture.Options)
                $snapshots[0].ProviderSources.Count | Should -Be 2
                Should -Invoke Get-AvmTerraformUnitTestProviderSource -Exactly 2
            }
        }

        It 'creates a snapshot for a run target outside ModuleTargets' {
            $fixtureTarget = Join-Path $script:fixture.Root 'tests' 'unit' 'fixtures' 'firewall-root'
            $null = New-Item -ItemType Directory -Path $fixtureTarget -Force
            Set-Content -LiteralPath (Join-Path $fixtureTarget 'main.tf') -Encoding utf8NoBOM -Value 'terraform {}'
            $script:fixture.After.test.run_modules.child = @{ kind = 'local'; dir = $fixtureTarget }
            $script:fixture.After.modules[$fixtureTarget] = @{ variables = @{} }
            $script:fixture.Scope.Inspection = $script:fixture.After

            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture; FixtureTarget = $fixtureTarget } {
                param($Fixture, $FixtureTarget)
                Mock Get-AvmTerraformTestFileScope { $Fixture.Scope }
                $snapshots = @(Get-AvmTerraformUnitTestSnapshot -Root $Fixture.Root `
                        -ModuleTargets $Fixture.Targets -Options $Fixture.Options)
                $snapshots.Count | Should -Be 1
                $snapshots[0].Scope.File.Name | Should -BeExactly 'scopes.tftest.hcl'
            }
        }

        It 'does not request preservation proof for mocked <LocalProvider> requirements' -TestCases @(
            @{ LocalProvider = 'random' }
            @{ LocalProvider = 'time' }
        ) {
            param($LocalProvider)
            $script:fixture.After.test.mock_providers[$LocalProvider] = @{ mptf = @{ is_empty = $true } }
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture; LocalProvider = $LocalProvider } {
                param($Fixture, $LocalProvider)
                Mock Get-AvmTerraformTestFileScope { $Fixture.Scope }
                Mock Get-AvmTerraformUnitTestRequiredProvider {
                    @{ azapi = @{ source = 'Azure/azapi' }; $LocalProvider = @{ source = "hashicorp/$LocalProvider" } }
                }
                $snapshots = @(Get-AvmTerraformUnitTestSnapshot -Root $Fixture.Root `
                        -ModuleTargets $Fixture.Targets -Options $Fixture.Options)
                $snapshots[0].ProviderSources.Count | Should -Be 0
                Should -Invoke Get-AvmTerraformUnitTestProviderSource -Exactly 0
                Should -Invoke Test-AvmTerraformScopedProviderInUse -Exactly 0 -ParameterFilter {
                    $Provider -ceq $LocalProvider
                }
            }
        }

        It 'keeps native baseline proof when an authored mapping needs new AzAPI coverage for root telemetry' {
            $script:fixture.After.test.mock_providers.modtm = @{ mptf = @{ is_empty = $true } }
            $script:fixture.After.test.runs.root.mptf.attributes.providers = '{ modtm = modtm }'
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                param($Fixture)
                Mock Get-AvmTerraformTestFileScope { $Fixture.Scope }
                Mock Get-AvmTerraformUnitTestRequiredProvider { @{ modtm = @{ source = 'Azure/modtm' } } }
                $snapshots = @(Get-AvmTerraformUnitTestSnapshot -Root $Fixture.Root `
                        -ModuleTargets $Fixture.Targets -Options $Fixture.Options)
                $snapshots[0].ProviderSources.Keys | Should -HaveCount 1
                $snapshots[0].ProviderSources.ContainsKey($Fixture.Root) | Should -BeTrue
                Should -Invoke Get-AvmTerraformUnitTestProviderSource -Exactly 1 -ParameterFilter { $Path -ceq $Fixture.Root }
            }
        }

        It 'preserves proof for an unmocked local provider declared under another name' {
            $script:fixture.After.test.mock_providers.time = @{ mptf = @{ is_empty = $true } }
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                param($Fixture)
                Mock Get-AvmTerraformTestFileScope { $Fixture.Scope }
                Mock Get-AvmTerraformUnitTestRequiredProvider {
                    @{ azapi = @{ source = 'Azure/azapi' }; clock = @{ source = 'hashicorp/time' } }
                }
                $snapshots = @(Get-AvmTerraformUnitTestSnapshot -Root $Fixture.Root `
                        -ModuleTargets $Fixture.Targets -Options $Fixture.Options)
                $snapshots[0].ProviderSources.Count | Should -Be 2
                Should -Invoke Get-AvmTerraformUnitTestProviderSource -Exactly 2
            }
        }
    }

    Context 'built-in mock source proof' {
        It 'resolves only the proven mock identity: <Case>' -TestCases @(
            @{ Case = 'implicit built-in default'; Name = 'terraform'; Required = @{}; Sources = @('terraform.io/builtin/terraform'); Expected = @('terraform') }
            @{ Case = 'implicit built-in alias'; Name = 'terraform.unit'; Required = @{}; Sources = @('terraform.io/builtin/terraform'); Expected = @('terraform.unit') }
            @{ Case = 'explicit local name'; Name = 'native.unit'; Required = @{ native = @{ source = 'terraform.io/builtin/terraform' } }; Sources = @('terraform.io/builtin/terraform'); Expected = @('native.unit') }
            @{ Case = 'unproven built-in source'; Name = 'terraform'; Required = @{}; Sources = @('registry.terraform.io/hashicorp/random'); Expected = @() }
            @{ Case = 'existing registry inference'; Name = 'terraform'; Required = @{}; Sources = @('registry.terraform.io/hashicorp/terraform'); Expected = @('terraform') }
            @{ Case = 'different declared implementation'; Name = 'terraform'; Required = @{ terraform = @{ source = 'hashicorp/terraform' } }; Sources = @('terraform.io/builtin/terraform'); Expected = @() }
            @{ Case = 'explicit source disambiguation'; Name = 'terraform'; Required = @{ terraform = @{ source = 'terraform.io/builtin/terraform' } }; Sources = @('terraform.io/builtin/terraform', 'registry.terraform.io/hashicorp/terraform'); Expected = @('terraform') }
            @{ Case = 'no invented built-in mock'; Name = 'azapi'; Required = @{}; Sources = @('terraform.io/builtin/terraform'); Expected = @() }
        ) {
            param($Name, $Required, $Sources, $Expected)
            InModuleScope Avm.Authoring -Parameters @{ Name = $Name; Required = $Required; Sources = $Sources; Expected = $Expected } {
                param($Name, $Required, $Sources, $Expected)
                $actual = @(Get-AvmTerraformUnitTestMockProviderName -ProviderNames @($Name) `
                        -RequiredProviders $Required -ProviderSources $Sources)
                $actual.Count | Should -Be $Expected.Count
                if ($Expected.Count -gt 0) { $actual | Should -Be $Expected }
            }
        }

        It 'rejects ambiguous inferred built-in and <OtherSource> identities' -TestCases @(
            @{ OtherSource = 'registry.terraform.io/hashicorp/terraform' }
            @{ OtherSource = 'example.com/owner/terraform' }
        ) {
            param($OtherSource)
            InModuleScope Avm.Authoring -Parameters @{ OtherSource = $OtherSource } {
                param($OtherSource)
                { Get-AvmTerraformUnitTestMockProviderName -ProviderNames @('terraform') `
                        -RequiredProviders @{} -ProviderSources @('terraform.io/builtin/terraform', $OtherSource) } |
                    Should -Throw '*ambiguous built-in and registry provider evidence*'
            }
        }
    }

    Context 'complete mock mappings' {
        It 'validates the complete native HCL mapping: <Shape>' -TestCases @(
            @{ Shape = 'same-name bindings'; Expression = '{ azapi = azapi, random = random }'; Valid = $true }
            @{ Shape = 'quoted keys and comments'; Expression = "{`n# keep`n`"random`" = random, /* keep */ azapi = azapi`n}"; Valid = $true }
            @{ Shape = 'partial bindings'; Expression = '{ azapi = azapi }'; Valid = $false }
            @{ Shape = 'remapped binding'; Expression = '{ azapi = azapi.alternate, random = random }'; Valid = $false }
            @{ Shape = 'different provider'; Expression = '{ azapi = random, random = random }'; Valid = $false }
            @{ Shape = 'aliased key mapped to default'; Expression = '{ azapi.alternate = azapi, random = random }'; Valid = $false }
            @{ Shape = 'additional binding'; Expression = '{ azapi = azapi, random = random, time = time }'; Valid = $false }
            @{ Shape = 'duplicate binding'; Expression = '{ azapi = azapi, random = random, random = random }'; Valid = $false }
            @{ Shape = 'literal rather than reference'; Expression = '{ azapi = "azapi", random = random }'; Valid = $false }
            @{ Shape = 'trailing expression'; Expression = '{ azapi = azapi, random = random } + {}'; Valid = $false }
            @{ Shape = 'computed object'; Expression = 'merge(var.providers, { random = random })'; Valid = $false }
            @{ Shape = 'empty object'; Expression = '{}'; Valid = $false }
            @{ Shape = 'incorrect native representation'; Expression = @{ azapi = 'azapi'; random = 'random' }; Valid = $false }
        ) {
            param($Expression, $Valid)
            InModuleScope Avm.Authoring -Parameters @{ Expression = $Expression; Valid = $Valid } {
                param($Expression, $Valid)
                $mapping = ConvertFrom-AvmTerraformUnitTestProviderMapping -Expression $Expression -ProviderNames @('azapi', 'random')
                ($null -ne $mapping) | Should -Be $Valid
                if ($Valid) {
                    $mapping.Expression | Should -BeExactly $Expression
                    $mapping.Changed | Should -BeFalse
                }
            }
        }

        It 'preserves complete bindings to a known same-provider alias' {
            InModuleScope Avm.Authoring {
                $expression = '{ azapi = azapi.alternate, random = random }'
                $mapping = ConvertFrom-AvmTerraformUnitTestProviderMapping -Expression $expression `
                    -ProviderNames @('azapi', 'random') -MockProviderNames @('azapi', 'azapi.alternate', 'random')
                $mapping.Expression | Should -BeExactly $expression
                $mapping.Changed | Should -BeFalse
            }
        }

        It 'preserves complete bindings with known aliased target keys' {
            InModuleScope Avm.Authoring {
                $expression = '{ azapi = azapi, azapi.alternate = azapi.alternate, random = random }'
                $mapping = ConvertFrom-AvmTerraformUnitTestProviderMapping -Expression $expression `
                    -ProviderNames @('azapi', 'random') -MockProviderNames @('azapi', 'azapi.alternate', 'random')
                $mapping.Expression | Should -BeExactly $expression
                $mapping.Changed | Should -BeFalse
                $mapping.Bindings['azapi.alternate'] | Should -BeExactly 'azapi.alternate'
            }
        }

    }

    Context 'scope discovery' {
        BeforeEach {
            Mock Get-AvmTerraformFile -ModuleName Avm.Authoring {
                foreach ($relative in @(
                        @('tests', 'unit', 'root.tftest.hcl'),
                        @('modules', 'child', 'tests', 'unit', 'child.tftest.hcl'),
                        @('tests', 'integration', 'integration.tftest.hcl'),
                        @('tests', 'unit', 'nested', 'nested.tftest.hcl'))) {
                    [pscustomobject]@{
                        Name     = $relative[-1]
                        FullName = [System.IO.Path]::Combine([string[]](@($Root) + $relative))
                    }
                }
            }
            Mock Get-AvmTerraformUnitTestInspection -ModuleName Avm.Authoring {
                @{ inspected = $Scope.RelativePath; test = @{ mock_providers = @{} } }
            }
        }

        It 'uses the nearest module owner and only snapshots direct unit test files' {
            $result = InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                param($Fixture)
                @(Get-AvmTerraformUnitTestSnapshot -Root $Fixture.Root -ModuleTargets $Fixture.Targets -Options $Fixture.Options)
            }
            $result | Should -HaveCount 2
            $result[0].Scope.Owner.Path | Should -BeExactly $script:fixture.Root
            $result[1].Scope.Owner.Path | Should -BeExactly $script:fixture.Child
            $result[1].Scope.RelativePath | Should -BeExactly 'tests/unit/child.tftest.hcl'
            $result[1].Hash | Should -BeExactly 'before'
            $result[1].Before.inspected | Should -BeExactly 'tests/unit/child.tftest.hcl'
            Should -Invoke Get-AvmTerraformUnitTestInspection -ModuleName Avm.Authoring -Exactly 2
        }

        It 'inspects standalone test targets without treating them as file owners' {
            $testTarget = [pscustomobject]@{
                Path     = Join-Path $script:fixture.Root 'tests' 'unit'
                Scope    = 'test'
                Profiles = @('module-call', 'variable-order', 'test')
            }
            $script:fixture.Targets += $testTarget
            $result = InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                param($Fixture)
                @(Get-AvmTerraformUnitTestSnapshot -Root $Fixture.Root -ModuleTargets $Fixture.Targets -Options $Fixture.Options)
            }
            $result | Should -HaveCount 2
            $result[0].Scope.Owner.Path | Should -BeExactly $script:fixture.Root
            $result[0].Scope.IsUnitTest | Should -BeTrue
            Should -Invoke Get-AvmTerraformUnitTestInspection -ModuleName Avm.Authoring -Exactly 2 -ParameterFilter {
                @($ModuleTargets | Where-Object Scope -EQ 'test').Count -eq 1
            }
        }

        It 'does not promote an example to a unit-test file owner' {
            $script:fixture.Targets += [pscustomobject]@{
                Path     = Join-Path $script:fixture.Root 'examples' 'default'
                Scope    = 'example'
                Profiles = @('example', 'common')
            }
            Mock Get-AvmTerraformFile -ModuleName Avm.Authoring {
                [pscustomobject]@{
                    Name     = 'example.tftest.hcl'
                    FullName = [System.IO.Path]::Combine($Root, 'examples', 'default', 'tests', 'unit', 'example.tftest.hcl')
                }
            }
            InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                param($Fixture)
                $scope = @(Get-AvmTerraformTestFileScope -Root $Fixture.Root -ModuleTargets $Fixture.Targets)
                $scope | Should -HaveCount 1
                $scope[0].Owner.Path | Should -BeExactly $Fixture.Root
                $scope[0].IsUnitTest | Should -BeFalse
                @(Get-AvmTerraformUnitTestSnapshot -Root $Fixture.Root `
                        -ModuleTargets $Fixture.Targets -Options $Fixture.Options) | Should -HaveCount 0
            }
            Should -Invoke Get-AvmTerraformUnitTestInspection -ModuleName Avm.Authoring -Exactly 0
        }

        It 'rejects a path outside every known owner' {
            Mock Get-AvmTerraformFile -ModuleName Avm.Authoring {
                [pscustomobject]@{ Name = 'outside.tftest.hcl'; FullName = $Root + '-outside.tftest.hcl' }
            }
            {
                InModuleScope Avm.Authoring -Parameters @{ Fixture = $script:fixture } {
                    param($Fixture)
                    Get-AvmTerraformTestFileScope -Root $Fixture.Root -ModuleTargets $Fixture.Targets
                }
            } | Should -Throw '*Cannot determine the Terraform module*'
        }
    }

}
