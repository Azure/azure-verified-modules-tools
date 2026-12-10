#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $script:moduleRoot = Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'Avm.Authoring')
    Import-Module (Join-Path $script:moduleRoot 'Avm.Authoring.psd1') -Force
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-AvmPreCommit' {
    BeforeEach {
        InModuleScope 'Avm.Authoring' {
            Mock Resolve-AvmCommandTool { @() }
            Mock Test-AvmMetadataModules { [pscustomobject]@{ Status = 'pass'; Issues = @() } }
            Mock Initialize-AvmTerraformCommand { [pscustomobject]@{ Status = 'pass' } }
        }
    }

    It 'omits legacy managed-file sync for a mapped Terraform monorepo module' {
        $dir = Join-Path $TestDrive ("precommit-tf-monorepo-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ D = $dir } {
            param($D)
            Mock Get-AvmModuleContextInternal {
                [pscustomobject]@{
                    Kind = 'terraform-monorepo-module'; Root = $D; Ecosystem = 'terraform'
                    Scope = 'ptn'; Source = 'metadata'
                }
            }
            Mock Invoke-AvmSync { throw 'Legacy managed-file sync must not run.' }
            Mock Invoke-AvmCheckConvention { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmTransform { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmFormat { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmDocs { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }

            $run = Invoke-AvmPreCommit -Path $D -Ecosystem terraform -SkipModuleVersionCheck
            Should -Invoke Invoke-AvmSync -Exactly 0
            $run
        }

        $result.Status | Should -Be 'pass'
        $result.Steps.Step | Should -Be @(
            'metadata', 'initialize', 'check convention', 'transform', 'format', 'docs'
        )
    }

    It 'ignores a stale context override in a metadata-declared module' {
        $root = Join-Path $TestDrive ("precommit-mapped-override-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        $moduleRoot = Join-Path $root 'tf' 'ptn' 'example-repo'
        New-Item -ItemType Directory -Path (Join-Path $moduleRoot '.avm') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $moduleRoot 'main.tf') -Value 'terraform {}'
        @'
@{
    Ecosystem = 'terraform'
    Kind = 'terraform-module-repo'
    Scope = 'ptn'
}
'@ | Set-Content -LiteralPath (Join-Path $moduleRoot '.avm' 'context.psd1')
@'
{
  "$schema": "https://raw.githubusercontent.com/Azure/azure-verified-modules-tools/main/src/Avm.Authoring/Resources/Schemas/v1/avm-module-metadata.schema.json",
  "moduleDisplayName": "Example repository",
  "moduleDescription": "Example repository.",
  "canonicalType": "example/repository",
  "owners": [],
  "telemetryIdPrefix": "46d3xtrf.ptn.a1b2c3d",
  "moduleId": "avm-ptn-example-repo",
  "repository": "Azure/terraform-azurerm-avm-ptn-example-repo"
}
'@ | Set-Content -LiteralPath (Join-Path $moduleRoot 'metadata.json')

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ D = $moduleRoot } {
            param($D)
            Mock Invoke-AvmSync { throw 'Mapped module sync must not run.' }
            Mock Invoke-AvmCheckConvention { [pscustomobject]@{ Status = 'pass' } }
            Mock Invoke-AvmTransform { [pscustomobject]@{ Status = 'pass' } }
            Mock Invoke-AvmFormat { [pscustomobject]@{ Status = 'pass' } }
            Mock Invoke-AvmDocs { [pscustomobject]@{ Status = 'pass' } }
            $run = Invoke-AvmPreCommit -Path $D -Ecosystem terraform `
                -SkipModuleVersionCheck
            Should -Invoke Invoke-AvmSync -Exactly 0
            $run
        }
        $result.Status | Should -Be 'pass'
    }

    It 'generates stable mapped READMEs twice without creating legacy docs files' {
        $root = Join-Path $TestDrive 'mapped-docs'
        $example = Join-Path $root 'examples' 'with_notes'
        $child = Join-Path $root 'modules' 'child-module'
        $null = New-Item -ItemType Directory -Path $example, $child, (Join-Path $root 'tests' 'unit') -Force
        foreach ($target in @($root, $example, $child)) {
            Set-Content -LiteralPath (Join-Path $target 'terraform.tf') -Value 'terraform {}'
        }
        Set-Content -LiteralPath (Join-Path $root 'tests' 'unit' 'main.tftest.hcl') -Value '# fixture'
        Set-Content -LiteralPath (Join-Path $root 'metadata.json') -Value @'
{"moduleDisplayName":"Mapped module","moduleDescription":"From metadata."}
'@
        [IO.File]::WriteAllText((Join-Path $example 'README.notes.md'), "Example guidance.`n")

        InModuleScope 'Avm.Authoring' -Parameters @{ D = $root; E = $example; C = $child } {
            param($D, $E, $C)
            Mock Get-AvmModuleContextInternal {
                [pscustomobject]@{
                    Kind = 'terraform-monorepo-module'; Root = $D; Ecosystem = 'terraform'
                    Scope = 'ptn'; Source = 'metadata'
                }
            }
            Mock Invoke-AvmTransform { [pscustomobject]@{ Status = 'pass' } }
            Mock Invoke-AvmFormat { [pscustomobject]@{ Status = 'pass' } }
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = 'terraform-docs'; Version = '0.25.1'; Path = 'mock-terraform-docs'; Source = 'cache' }
            } -ParameterFilter { $Name -eq 'terraform-docs' }
            Mock Invoke-AvmProcess {
                $config = Join-Path $WorkingDirectory $ArgumentList[1]
                $staging = Split-Path -Parent $config
                $readme = Join-Path $WorkingDirectory $ArgumentList[-1] 'README.md'
                $header = [IO.File]::ReadAllText((Join-Path $staging 'header.md'))
                $footer = [IO.File]::ReadAllText((Join-Path $staging 'footer.md'))
                [IO.File]::WriteAllText($readme, $header + "`n" + $footer)
                [pscustomobject]@{ ExitCode = 0 }
            } -ParameterFilter { $FilePath -eq 'mock-terraform-docs' }

            $first = Invoke-AvmPreCommit -Path $D -Ecosystem terraform -SkipModuleVersionCheck
            $first.Status | Should -Be 'pass' -Because ($first.Steps | ConvertTo-Json -Compress -Depth 4)
            $readmes = @($D, $E, $C | ForEach-Object { Join-Path $_ 'README.md' })
            Get-Content -LiteralPath $readmes[0] -Raw | Should -Match '^# Mapped module\n\nFrom metadata\.'
            Get-Content -LiteralPath $readmes[1] -Raw | Should -Match '^# Example - With Notes\n\nExample guidance\.'
            Get-Content -LiteralPath $readmes[2] -Raw | Should -Match '^# Child Module\n\n<!--'
            $before = (Get-FileHash -LiteralPath $readmes).Hash

            $second = Invoke-AvmPreCommit -Path $D -Ecosystem terraform -SkipModuleVersionCheck
            $second.Status | Should -Be 'pass'
            (Get-FileHash -LiteralPath $readmes).Hash | Should -Be $before
            (Invoke-AvmCheckConvention -Path $D -Ecosystem terraform -SkipModuleVersionCheck).Status |
                Should -Be 'pass'
            Get-ChildItem -LiteralPath $D -Force -File -Recurse |
                Where-Object Name -In '_header.md', '_footer.md', '.terraform-docs.yml' |
                Should -BeNullOrEmpty
        }
    }

    It 'rejects legacy managed-file options for a mapped Terraform monorepo module' {
        $dir = Join-Path $TestDrive ("precommit-tf-monorepo-options-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null

        InModuleScope 'Avm.Authoring' -Parameters @{ D = $dir } {
            param($D)
            Mock Get-AvmModuleContextInternal {
                [pscustomobject]@{
                    Kind = 'terraform-monorepo-module'; Root = $D; Ecosystem = 'terraform'
                    Scope = 'ptn'; Source = 'metadata'
                }
            }

            { Invoke-AvmPreCommit -Path $D -Ecosystem terraform -Upgrade -SkipModuleVersionCheck } |
                Should -Throw '*do not accept legacy managed-files options*'
        }
    }

    It 'is wired into the verb registry as "avm pre-commit"' {
        $reg = InModuleScope 'Avm.Authoring' { Get-AvmVerbRegistry }
        $entry = $reg | Where-Object { $_.Path.Count -eq 1 -and $_.Path[0] -eq 'pre-commit' }
        $entry          | Should -Not -BeNullOrEmpty
        $entry.Cmdlet   | Should -Be 'Invoke-AvmPreCommit'
    }

    It 'suppresses nested routine narration by default and restores it in verbose mode' {
        $dir = Join-Path $TestDrive ("precommit-output-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null

        $observed = InModuleScope 'Avm.Authoring' -Parameters @{ D = $dir } {
            param($D)
            $saved = @{
                Actions = $env:GITHUB_ACTIONS
                Runner  = $env:RUNNER_DEBUG
                Verbose = $env:AVM_VERBOSE
            }
            $env:GITHUB_ACTIONS = ''
            $env:RUNNER_DEBUG = ''
            $env:AVM_VERBOSE = ''
            try {
                Mock Get-AvmModuleContextInternal {
                    [pscustomobject]@{
                        Kind = 'bicep-module'; Root = $D; Ecosystem = 'bicep'; Source = 'path-heuristic'
                    }
                }
                Mock Invoke-AvmFormat { [pscustomobject]@{ Engine = 'bicep'; Status = 'pass' } }
                Mock Invoke-AvmTransform {
                    Write-AvmLog 'nested pre-commit info' -Level Info
                    Write-AvmLog 'nested pre-commit pass' -Level Pass
                    [pscustomobject]@{ Engine = 'bicep'; Status = 'pass' }
                }
                Mock Invoke-AvmDocs { [pscustomobject]@{ Engine = 'bicep'; Status = 'pass' } }

                $defaultOutput = @(Invoke-AvmPreCommit -Path $D 6>&1)

                $verboseOutput = @(Invoke-AvmPreCommit -Path $D -Verbose 4>$null 6>&1)

                [pscustomobject]@{
                    DefaultInfo = @(
                        $defaultOutput |
                            Where-Object { $_ -is [System.Management.Automation.InformationRecord] } |
                            ForEach-Object { [string]$_.MessageData }
                    )
                    VerboseInfo = @(
                        $verboseOutput |
                            Where-Object { $_ -is [System.Management.Automation.InformationRecord] } |
                            ForEach-Object { [string]$_.MessageData }
                    )
                }
            }
            finally {
                $env:GITHUB_ACTIONS = $saved.Actions
                $env:RUNNER_DEBUG = $saved.Runner
                $env:AVM_VERBOSE = $saved.Verbose
            }
        }

        ($observed.DefaultInfo -join "`n") | Should -Match 'step 3/4: transform'
        @($observed.DefaultInfo) | Should -Not -Contain 'nested pre-commit info'
        @($observed.DefaultInfo) | Should -Not -Contain 'nested pre-commit pass'
        @($observed.VerboseInfo) | Should -Contain 'nested pre-commit info'
        @($observed.VerboseInfo) | Should -Contain 'nested pre-commit pass'
    }

    It 'reports actionable diagnostics once and keeps details available in verbose output and results' {
        $dir = Join-Path $TestDrive ('precommit-diagnostics-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $dir
        $observed = InModuleScope 'Avm.Authoring' -Parameters @{ D = $dir } {
            param($D)
            $savedActions = [System.Environment]::GetEnvironmentVariable('GITHUB_ACTIONS')
            $savedWorkspace = [System.Environment]::GetEnvironmentVariable('GITHUB_WORKSPACE')
            try {
                $env:GITHUB_ACTIONS = 'true'
                $env:GITHUB_WORKSPACE = $D
                Mock Get-AvmModuleContextInternal {
                    [pscustomobject]@{ Kind = 'bicep-module'; Root = $D; Ecosystem = 'bicep' }
                }
                Mock Invoke-AvmFormat {
                    [pscustomobject]@{ Status = 'fail'; RunsTotal = 2; RunsPassed = 1; RunsFailed = 1; Issues = @(
                            [pscustomobject]@{ Severity = 'error'; File = (Join-Path $D 'main.bicep'); Line = 4; Column = 5; Code = 'format-error'; Message = 'Format error.' }
                            [pscustomobject]@{ Severity = 'error'; File = (Join-Path $D 'main.bicep'); Line = 4; Column = 5; Code = 'format-error'; Message = 'Format error.' }
                            [pscustomobject]@{ Severity = 'notice'; Message = 'Additional detail.' }
                        )
                    }
                }
                Mock Invoke-AvmTransform { [pscustomobject]@{ Status = 'pass' } }
                Mock Invoke-AvmDocs { [pscustomobject]@{ Status = 'pass' } }
                $output = @(Invoke-AvmPreCommit -Path $D 6>&1)
                $result = $output | Where-Object { $null -ne $_.PSObject.Properties['Steps'] } | Select-Object -Last 1
                $verboseOutput = @(Invoke-AvmPreCommit -Path $D -Verbose 4>&1 6>&1)
                [pscustomobject]@{
                    Result   = $result
                    Messages = @($output | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } |
                            ForEach-Object { [string]$_.MessageData })
                    Verbose  = @($verboseOutput | Where-Object { $_ -is [System.Management.Automation.VerboseRecord] } |
                            ForEach-Object { [string]$_ })
                    Summary  = @(ConvertTo-AvmResultLine -Result $result -Verb 'pre-commit' -ExcludePresentedIssues)
                    Full     = @(ConvertTo-AvmResultLine -Result $result -Verb 'pre-commit')
                }
            }
            finally {
                [System.Environment]::SetEnvironmentVariable('GITHUB_ACTIONS', $(if ($null -eq $savedActions) { [NullString]::Value } else { $savedActions }))
                [System.Environment]::SetEnvironmentVariable('GITHUB_WORKSPACE', $(if ($null -eq $savedWorkspace) { [NullString]::Value } else { $savedWorkspace }))
            }
        }
        $observed.Result.Status | Should -Be 'fail'
        @($observed.Messages | Where-Object { $_ -eq '::error file=main.bicep,line=4,col=5::[format-error] Format error. (main.bicep, line 4, column 5)' }).Count | Should -Be 1
        ($observed.Messages -join "`n") | Should -Not -Match 'Additional detail|2 runs'
        ($observed.Summary -join "`n") | Should -Not -Match 'format-error|Additional detail|2 runs'
        ($observed.Full -join "`n") | Should -Match 'format-error|Additional detail|2 runs'
        ($observed.Verbose -join "`n") | Should -Match 'Additional detail'
        ($observed.Verbose -join "`n") | Should -Match '2 runs, 1 passed, 1 failed'
        ($observed.Result.Steps | Where-Object Step -EQ 'format').Result.Issues | Should -HaveCount 3
    }

    It 'accepts every managed-files sync option the engine exposes' {
        # Derived from the engine rather than hardcoded, so a new engine option
        # cannot be added without also surfacing it on the CLI.
        $engineOptions = InModuleScope 'Avm.Authoring' {
            (Get-Command Sync-AvmManagedFile).Parameters.Values |
                Where-Object { $_.ParameterType -eq [string] } |
                Select-Object -ExpandProperty Name
        }

        $engineOptions | Should -Not -BeNullOrEmpty

        $command = Get-Command Invoke-AvmPreCommit -Module Avm.Authoring
        foreach ($parameterName in $engineOptions) {
            $command.Parameters.ContainsKey($parameterName) | Should -BeTrue -Because "Invoke-AvmPreCommit should forward -$parameterName"
            $command.Parameters[$parameterName].ParameterType | Should -Be ([string])
        }
    }

    It 'passes a source-preview version opt-out through context resolution and all Terraform steps' {
        $dir = Join-Path $TestDrive ('precommit-version-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $dir
        [System.IO.File]::WriteAllText((Join-Path $dir 'main.tf'), "terraform {}`n")

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ D = $dir } {
            param($D)
            Mock Test-AvmModuleVersion {
                if (-not $SkipModuleVersionCheck) {
                    throw [System.InvalidOperationException]::new('A nested Gallery version check was not skipped.')
                }
            }
            Mock Invoke-AvmSync { [pscustomobject]@{ Status = 'pass' } }
            Mock Invoke-AvmCheckConvention { [pscustomobject]@{ Status = 'pass' } }
            Mock Invoke-AvmTransform { [pscustomobject]@{ Status = 'pass' } }
            Mock Invoke-AvmFormat { [pscustomobject]@{ Status = 'pass' } }
            Mock Invoke-AvmDocs { [pscustomobject]@{ Status = 'pass' } }

            $run = Invoke-AvmPreCommit -Path $D -Ecosystem terraform -SkipModuleVersionCheck
            Should -Invoke Test-AvmModuleVersion -Exactly 1 -ParameterFilter { $SkipModuleVersionCheck }
            foreach ($command in @('Invoke-AvmSync', 'Invoke-AvmCheckConvention', 'Invoke-AvmTransform',
                    'Invoke-AvmFormat', 'Invoke-AvmDocs')) {
                Should -Invoke $command -Exactly 1 -ParameterFilter { $SkipModuleVersionCheck }
            }
            $run
        }

        $result.Status | Should -Be 'pass'
    }

    It 'resolves <Ecosystem> tools before metadata and stops on metadata failure' -TestCases @(
        @{ Ecosystem = 'bicep'; Kind = 'bicep-module' }
        @{ Ecosystem = 'terraform'; Kind = 'terraform-module-repo' }
    ) {
        param($Ecosystem, $Kind)
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $probe = InModuleScope 'Avm.Authoring' -Parameters @{ D = $dir; E = $Ecosystem; K = $Kind } {
            param($D, $E, $K)
            $script:resolutionOrder = [System.Collections.Generic.List[string]]::new()
            Mock Get-AvmModuleContextInternal {
                [pscustomobject]@{ Kind = $K; Root = $D; Ecosystem = $E; Source = 'path-heuristic' }
            }
            Mock Resolve-AvmCommandTool { $script:resolutionOrder.Add('tools'); @() }
            Mock Test-AvmMetadataModules {
                $script:resolutionOrder.Add('metadata')
                [pscustomobject]@{ Status = 'fail'; Issues = @() }
            }
            Mock Invoke-AvmSync { throw [System.InvalidOperationException]::new('Sync must not run.') }
            Mock Invoke-AvmFormat { throw [System.InvalidOperationException]::new('Format must not run.') }

            $result = Invoke-AvmPreCommit -Path $D -AllowPathFallback -SkipModuleVersionCheck
            Should -Invoke Resolve-AvmCommandTool -Exactly 1 -ParameterFilter {
                $Command -eq 'pre-commit' -and $Ecosystem -eq $E -and $AllowPathFallback
            }
            [pscustomobject]@{ Order = $script:resolutionOrder.ToArray(); Result = $result }
        }

        $probe.Order | Should -Be @('tools', 'metadata')
        $probe.Result.Status | Should -Be 'fail'
        $probe.Result.Steps.Step | Should -Be @('metadata')
    }

    It 'compiles Bicep artifacts without running PR-check-only lint or validation' {
        $dir = Join-Path $TestDrive ("precommit-bicep-pass-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ D = $dir } {
            param($D)
            Mock Get-AvmModuleContextInternal {
                [pscustomobject]@{
                    Kind = 'bicep-module'; Root = $D; Ecosystem = 'bicep'; Source = 'path-heuristic'
                }
            }
            Mock Invoke-AvmFormat { [pscustomobject]@{ Engine = 'bicep'; Status = 'pass' } }
            Mock Invoke-AvmLint { [pscustomobject]@{ Engine = 'bicep'; Status = 'pass' } }
            Mock Invoke-AvmTest { [pscustomobject]@{ Engine = 'bicep'; Status = 'pass' } }
            Mock Invoke-AvmTransform { [pscustomobject]@{ Engine = 'bicep'; Status = 'pass' } }
            Mock Invoke-AvmDocs { [pscustomobject]@{ Engine = 'bicep'; Status = 'pass' } }
            $r = Invoke-AvmPreCommit -Path $D
            Should -Invoke Invoke-AvmTransform -Exactly 1 -ParameterFilter {
                $Ecosystem -eq 'bicep' -and -not $CheckDrift
            }
            $r
        }

        $result.Status                    | Should -Be 'pass'
        $result.Ecosystem                 | Should -Be 'bicep'
        $result.Steps.Count               | Should -Be 4
        $result.Steps.Step | Should -Be @('metadata', 'format', 'transform', 'docs')
        ($result.Steps | ForEach-Object Status | Select-Object -Unique) | Should -Be 'pass'
        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmLint -Exactly 0
            Should -Invoke Invoke-AvmTest -Exactly 0
            Should -Invoke Resolve-AvmCommandTool -Exactly 1 -ParameterFilter {
                $Command -eq 'pre-commit' -and $Ecosystem -eq 'bicep'
            }
            Should -Invoke Test-AvmMetadataModules -Exactly 1 -ParameterFilter {
                $Context.Ecosystem -eq 'bicep'
            }
        }
    }

    It 'stamps StartTime, EndTime and DurationMs on the envelope and every step' {
        $dir = Join-Path $TestDrive ("precommit-timing-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ D = $dir } {
            param($D)
            Mock Get-AvmModuleContextInternal {
                [pscustomobject]@{
                    Kind = 'bicep-module'; Root = $D; Ecosystem = 'bicep'; Source = 'path-heuristic'
                }
            }
            Mock Invoke-AvmFormat { [pscustomobject]@{ Engine = 'bicep'; Status = 'pass' } }
            Mock Invoke-AvmLint { [pscustomobject]@{ Engine = 'bicep'; Status = 'pass' } }
            Mock Invoke-AvmTest { [pscustomobject]@{ Engine = 'bicep'; Status = 'pass' } }
            Mock Invoke-AvmTransform { [pscustomobject]@{ Engine = 'bicep'; Status = 'pass' } }
            Mock Invoke-AvmDocs { [pscustomobject]@{ Engine = 'bicep'; Status = 'pass' } }
            Invoke-AvmPreCommit -Path $D
        }

        $result.StartTime  | Should -BeOfType ([datetime])
        $result.EndTime    | Should -BeOfType ([datetime])
        $result.EndTime    | Should -BeGreaterOrEqual $result.StartTime
        $result.DurationMs | Should -BeGreaterOrEqual 0

        foreach ($step in $result.Steps) {
            $step.StartTime  | Should -BeOfType ([datetime])
            $step.EndTime    | Should -BeOfType ([datetime])
            $step.EndTime    | Should -BeGreaterOrEqual $step.StartTime
            $step.DurationMs | Should -BeGreaterOrEqual 0
        }
    }

    It 'composes all seven steps in the expected order on a passing chain (terraform) and forwards the ecosystem to every step' {
        $dir = Join-Path $TestDrive ("precommit-tf-pass-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ D = $dir } {
            param($D)
            Mock Get-AvmModuleContextInternal {
                [pscustomobject]@{
                    Kind = 'terraform-module'; Root = $D; Ecosystem = 'terraform'; Source = 'path-heuristic'
                }
            }
            Mock Invoke-AvmSync { [pscustomobject]@{ Engine = 'terraform'; Tool = 'managed-files'; Status = 'pass' } }
            Mock Invoke-AvmCheckConvention { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmTransform { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmFormat { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmDocs { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            # lint + test are pr-check-only on the terraform chain; pre-commit
            # must never call them. Mock them so the -Times 0 guard is meaningful.
            Mock Invoke-AvmLint { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmTest { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            $r = Invoke-AvmPreCommit -Path $D -ThrottleLimit 5

            Should -Invoke Invoke-AvmSync            -Exactly 1 -ParameterFilter { $Ecosystem -eq 'terraform' }
            Should -Invoke Initialize-AvmTerraformCommand -Exactly 1 -ParameterFilter {
                $Context.Root -eq $D -and $Command -eq 'pre-commit'
            }
            Should -Invoke Invoke-AvmCheckConvention -Exactly 1 -ParameterFilter {
                $Ecosystem -eq 'terraform' -and $Fix -eq $true -and $FixableOnly -eq $true
            }
            Should -Invoke Invoke-AvmTransform       -Exactly 1 -ParameterFilter {
                $Ecosystem -eq 'terraform' -and $ThrottleLimit -eq 5
            }
            Should -Invoke Invoke-AvmFormat          -Exactly 1 -ParameterFilter { $Ecosystem -eq 'terraform' }
            Should -Invoke Invoke-AvmDocs            -Exactly 1 -ParameterFilter { $Ecosystem -eq 'terraform' }
            Should -Invoke Test-AvmMetadataModules -Exactly 1 -ParameterFilter {
                $Context.Root -eq $D -and $Context.Ecosystem -eq 'terraform'
            }

            # pre-commit is the auto-fix surface: format and docs must rewrite
            # the working tree, never gate on drift the way pr-check does.
            Should -Invoke Invoke-AvmFormat -Times 0 -Exactly -ParameterFilter { $CheckDrift -eq $true }
            Should -Invoke Invoke-AvmDocs   -Times 0 -Exactly -ParameterFilter { $CheckDrift -eq $true }

            # lint + test are pr-check-only on the terraform chain; pre-commit must not call them.
            Should -Invoke Invoke-AvmLint -Times 0 -Exactly
            Should -Invoke Invoke-AvmTest -Times 0 -Exactly

            $r
        }

        $result.Status                    | Should -Be 'pass'
        $result.Ecosystem                 | Should -Be 'terraform'
        $result.Steps.Count               | Should -Be 7
        $result.Steps.Step | Should -Be @('metadata', 'initialize', 'sync', 'check convention', 'transform', 'format', 'docs')
        ($result.Steps | ForEach-Object Status | Select-Object -Unique) | Should -Be 'pass'
    }

    It 'forwards explicitly supplied managed-files options only to the terraform sync step' {
        $dir = Join-Path $TestDrive ("precommit-tf-sync-options-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ D = $dir } {
            param($D)
            Mock Get-AvmModuleContextInternal {
                [pscustomobject]@{
                    Kind = 'terraform-module'; Root = $D; Ecosystem = 'terraform'; Source = 'path-heuristic'
                }
            }
            Mock Invoke-AvmSync { [pscustomobject]@{ Engine = 'terraform'; Tool = 'managed-files'; Status = 'pass' } }
            Mock Invoke-AvmCheckConvention { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmTransform { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmFormat { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmDocs { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }

            $r = Invoke-AvmPreCommit `
                -Path $D `
                -Ecosystem terraform `
                -ManagedFilesRepo 'Contoso/managed-files' `
                -ManagedFilesRef 'refs/tags/v1.2.3' `
                -ManagedFilesPath 'distribution/managed-files' `
                -ManagedFilesLocalPath 'D:\managed-files' `
                -ConfigRepo 'Contoso/config' `
                -ConfigRef 'refs/tags/v4.5.6' `
                -ConfigPath 'config/repository' `
                -ConfigLocalPath 'D:\repository-config' `
                -RepoId 'avm-res-foo'

            Should -Invoke Invoke-AvmSync -Exactly 1 -ParameterFilter {
                $ManagedFilesRepo -eq 'Contoso/managed-files' -and
                $ManagedFilesRef -eq 'refs/tags/v1.2.3' -and
                $ManagedFilesPath -eq 'distribution/managed-files' -and
                $ManagedFilesLocalPath -eq 'D:\managed-files' -and
                $ConfigRepo -eq 'Contoso/config' -and
                $ConfigRef -eq 'refs/tags/v4.5.6' -and
                $ConfigPath -eq 'config/repository' -and
                $ConfigLocalPath -eq 'D:\repository-config' -and
                $RepoId -eq 'avm-res-foo'
            }
            Should -Invoke Invoke-AvmCheckConvention -Exactly 1
            Should -Invoke Invoke-AvmTransform -Exactly 1
            Should -Invoke Invoke-AvmFormat -Exactly 1
            Should -Invoke Invoke-AvmDocs -Exactly 1

            $r
        }

        $result.Status | Should -Be 'pass'
        $result.Steps.Step | Should -Be @('metadata', 'initialize', 'sync', 'check convention', 'transform', 'format', 'docs')
    }

    It 'exposes the managed-files version switches the engine understands' {
        $command = Get-Command Invoke-AvmPreCommit -Module Avm.Authoring
        foreach ($parameterName in @('Upgrade', 'SkipManagedFilesVersionCheck')) {
            $command.Parameters.ContainsKey($parameterName) | Should -BeTrue -Because "Invoke-AvmPreCommit should forward -$parameterName"
            $command.Parameters[$parameterName].ParameterType | Should -Be ([System.Management.Automation.SwitchParameter])
        }
    }

    It 'forwards the managed-files version switches to the terraform sync step' {
        $dir = Join-Path $TestDrive ("precommit-tf-version-switches-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ D = $dir } {
            param($D)
            Mock Get-AvmModuleContextInternal {
                [pscustomobject]@{
                    Kind = 'terraform-module'; Root = $D; Ecosystem = 'terraform'; Source = 'path-heuristic'
                }
            }
            Mock Invoke-AvmSync { [pscustomobject]@{ Engine = 'terraform'; Tool = 'managed-files'; Status = 'pass' } }
            Mock Invoke-AvmCheckConvention { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmTransform { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmFormat { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmDocs { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }

            $r = Invoke-AvmPreCommit -Path $D -Ecosystem terraform -Upgrade -SkipManagedFilesVersionCheck

            Should -Invoke Invoke-AvmSync -Exactly 1 -ParameterFilter {
                $Upgrade -eq $true -and $SkipManagedFilesVersionCheck -eq $true
            }
            # The switches are managed-files concerns; no other step may see them.
            Should -Invoke Invoke-AvmFormat -Times 0 -Exactly -ParameterFilter { $Upgrade -eq $true }
            Should -Invoke Invoke-AvmDocs   -Times 0 -Exactly -ParameterFilter { $Upgrade -eq $true }

            $r
        }

        $result.Status | Should -Be 'pass'
    }

    It 'omits the managed-files version switches when they were not supplied' {
        $dir = Join-Path $TestDrive ("precommit-tf-version-default-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null

        InModuleScope 'Avm.Authoring' -Parameters @{ D = $dir } {
            param($D)
            Mock Get-AvmModuleContextInternal {
                [pscustomobject]@{
                    Kind = 'terraform-module'; Root = $D; Ecosystem = 'terraform'; Source = 'path-heuristic'
                }
            }
            Mock Invoke-AvmSync { [pscustomobject]@{ Engine = 'terraform'; Tool = 'managed-files'; Status = 'pass' } }
            Mock Invoke-AvmCheckConvention { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmTransform { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmFormat { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmDocs { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }

            $null = Invoke-AvmPreCommit -Path $D -Ecosystem terraform

            Should -Invoke Invoke-AvmSync -Times 0 -Exactly -ParameterFilter {
                $PSBoundParameters.ContainsKey('Upgrade') -or
                $PSBoundParameters.ContainsKey('SkipManagedFilesVersionCheck')
            }
        }
    }

    It 'reports a superseded managed-files major as a failed step, not an error, and continues the chain' {
        $dir = Join-Path $TestDrive ("precommit-tf-major-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ D = $dir } {
            param($D)
            Mock Get-AvmModuleContextInternal {
                [pscustomobject]@{
                    Kind = 'terraform-module'; Root = $D; Ecosystem = 'terraform'; Source = 'path-heuristic'
                }
            }
            Mock Invoke-AvmSync {
                throw [AvmManagedFilesVersionException]::new(
                    '1.4.2', '2.0.0',
                    "managed files are pinned to 1.4.2 but major release 2.0.0 is available; re-run with -Upgrade to adopt it")
            }
            Mock Invoke-AvmCheckConvention { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmTransform { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmFormat { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmDocs { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Invoke-AvmPreCommit -Path $D -Ecosystem terraform
        }

        $result.Status            | Should -Be 'fail'
        $result.Steps.Count       | Should -Be 7
        $result.Steps[2].Step     | Should -Be 'sync'
        $result.Steps[2].Status   | Should -Be 'fail'
        $result.Steps[2].Error    | Should -Match 'major release 2\.0\.0'
        $result.Steps[2].Error    | Should -Match '-Upgrade'
        # An adoption gap must not abort the chain the way 'error' does.
        ($result.Steps | Where-Object Step -NE 'sync' | ForEach-Object Status | Select-Object -Unique) | Should -Be 'pass'
    }

    It 'uses a retry failure error detail for the sync step' {
        $dir = Join-Path $TestDrive ("precommit-tf-retry-detail-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ D = $dir } {
            param($D)
            Mock Get-AvmModuleContextInternal {
                [pscustomobject]@{
                    Kind = 'terraform-module'; Root = $D; Ecosystem = 'terraform'; Source = 'path-heuristic'
                }
            }
            Mock Invoke-AvmSync {
                $record = [System.Management.Automation.ErrorRecord]::new(
                    [AvmProcessException]::new('raw git failure'),
                    'AVM1020',
                    [System.Management.Automation.ErrorCategory]::ConnectionError,
                    $null)
                $record.ErrorDetails = [System.Management.Automation.ErrorDetails]::new(
                    'Managed files could not be fetched. Run the command with -Verbose for technical details.')
                throw $record
            }

            Invoke-AvmPreCommit -Path $D -Ecosystem terraform
        }

        $result.Status | Should -Be 'error'
        $result.Steps[2].Step | Should -Be 'sync'
        $result.Steps[2].Error | Should -Be 'Managed files could not be fetched. Run the command with -Verbose for technical details.'
    }

    It 'reports a stubbed engine (AvmNotSupportedException) as skipped and continues the chain (terraform)' {
        $dir = Join-Path $TestDrive ("precommit-tf-skip-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ D = $dir } {
            param($D)
            Mock Get-AvmModuleContextInternal {
                [pscustomobject]@{
                    Kind = 'terraform-module'; Root = $D; Ecosystem = 'terraform'; Source = 'path-heuristic'
                }
            }
            Mock Invoke-AvmSync { [pscustomobject]@{ Engine = 'terraform'; Tool = 'managed-files'; Status = 'pass' } }
            Mock Invoke-AvmCheckConvention { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmTransform { throw [AvmNotSupportedException]::new('transform engine not wired yet') }
            Mock Invoke-AvmFormat { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmDocs { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Invoke-AvmPreCommit -Path $D
        }

        $result.Status                                                 | Should -Be 'pass'
        $result.Steps.Count                                            | Should -Be 7
        ($result.Steps | Where-Object Status -EQ 'skipped').Count      | Should -Be 1
        ($result.Steps | Where-Object Step -EQ 'transform').Status     | Should -Be 'skipped'
        ($result.Steps | Where-Object Step -EQ 'transform').Error      | Should -Match 'not wired'
    }

    # F39b: a plain AvmConfigurationException means the repo is misconfigured, not
    # that the verb is unsupported. Skipping it renders as a benign gauntlet pass -
    # exactly how a step that never actually ran gets to look green.
    It 'F39: fails the gauntlet on a configuration error but skips an unsupported verb' {
        $dir = Join-Path $TestDrive ("precommit-f39-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ D = $dir } {
            param($D)
            Mock Get-AvmModuleContextInternal {
                [pscustomobject]@{
                    Kind = 'terraform-module'; Root = $D; Ecosystem = 'terraform'; Source = 'path-heuristic'
                }
            }
            Mock Invoke-AvmSync { throw [AvmConfigurationException]::new('managed-files repo id could not be resolved') }
            Mock Invoke-AvmCheckConvention { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmTransform { throw [AvmNotSupportedException]::new('transform engine not wired yet') }
            Mock Invoke-AvmFormat { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmDocs { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Invoke-AvmPreCommit -Path $D
        }

        ($result.Steps | Where-Object Step -EQ 'sync').Status      | Should -Be 'fail'
        ($result.Steps | Where-Object Step -EQ 'transform').Status | Should -Be 'skipped'
        $result.Status                                            | Should -Be 'fail'

        # 'fail' must not abort the chain the way 'error' does - the remaining
        # steps still run so one bad config does not mask the next.
        $result.Steps.Step | Should -Contain 'docs'
    }

    It 'flips overall to fail when any step returns Status=fail but continues by default' {
        $dir = Join-Path $TestDrive ("precommit-fail-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ D = $dir } {
            param($D)
            Mock Get-AvmModuleContextInternal {
                [pscustomobject]@{
                    Kind = 'terraform-module'; Root = $D; Ecosystem = 'terraform'; Source = 'path-heuristic'
                }
            }
            Mock Invoke-AvmSync { [pscustomobject]@{ Engine = 'terraform'; Tool = 'managed-files'; Status = 'pass' } }
            Mock Invoke-AvmCheckConvention { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmTransform { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmFormat { [pscustomobject]@{ Engine = 'terraform'; Status = 'fail' } }
            Mock Invoke-AvmDocs { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Invoke-AvmPreCommit -Path $D
        }

        $result.Status                                          | Should -Be 'fail'
        $result.Steps.Count                                     | Should -Be 7
        ($result.Steps | Where-Object Step -EQ 'format').Status | Should -Be 'fail'
        ($result.Steps | Where-Object Step -EQ 'docs').Status   | Should -Be 'pass'
    }

    It '-StopOnFail aborts the chain after the first Status=fail' {
        $dir = Join-Path $TestDrive ("precommit-stop-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ D = $dir } {
            param($D)
            Mock Get-AvmModuleContextInternal {
                [pscustomobject]@{
                    Kind = 'terraform-module'; Root = $D; Ecosystem = 'terraform'; Source = 'path-heuristic'
                }
            }
            Mock Invoke-AvmSync { [pscustomobject]@{ Engine = 'terraform'; Tool = 'managed-files'; Status = 'pass' } }
            Mock Invoke-AvmCheckConvention { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmTransform { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmFormat { [pscustomobject]@{ Engine = 'terraform'; Status = 'fail' } }
            Mock Invoke-AvmDocs { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Invoke-AvmPreCommit -Path $D -StopOnFail
        }

        $result.Status                       | Should -Be 'fail'
        $result.Steps.Count                  | Should -Be 6
        $result.Steps[-1].Step               | Should -Be 'format'
        $result.Steps[-1].Status             | Should -Be 'fail'

        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmDocs -Times 0 -Exactly
        }
    }

    It 'aborts the chain and flips overall to error on a thrown non-Avm exception' {
        $dir = Join-Path $TestDrive ("precommit-err-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ D = $dir } {
            param($D)
            Mock Get-AvmModuleContextInternal {
                [pscustomobject]@{
                    Kind = 'terraform-module'; Root = $D; Ecosystem = 'terraform'; Source = 'path-heuristic'
                }
            }
            Mock Invoke-AvmSync { [pscustomobject]@{ Engine = 'terraform'; Tool = 'managed-files'; Status = 'pass' } }
            Mock Invoke-AvmCheckConvention { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmTransform { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Mock Invoke-AvmFormat { throw [System.InvalidOperationException]::new('engine blew up') }
            Mock Invoke-AvmDocs { [pscustomobject]@{ Engine = 'terraform'; Status = 'pass' } }
            Invoke-AvmPreCommit -Path $D
        }

        $result.Status                       | Should -Be 'error'
        $result.Steps.Count                  | Should -Be 6
        $result.Steps[-1].Step               | Should -Be 'format'
        $result.Steps[-1].Status             | Should -Be 'error'
        $result.Steps[-1].Error              | Should -Match 'engine blew up'

        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmDocs -Times 0 -Exactly
        }
    }
}
