#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $script:moduleRoot = Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' 'src' 'Avm.Authoring')
    Import-Module (Join-Path $script:moduleRoot 'Avm.Authoring.psd1') -Force
    $script:terraformMetadata = '{"canonicalType":"Microsoft.Resources/resourceGroups","telemetryIdPrefix":"46d3xtrf.res.a1b2c3d"}'
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-AvmTerraformTransform' -Tag Component {
    BeforeEach {
        $script:moduleDir = Join-Path $TestDrive ("tf-mod-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:moduleDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'main.tf') -Value 'resource "null_resource" "x" {}' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'variables.tf') -Value 'variable "y" {}' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'README.md') -Value '# readme' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'metadata.json') -Value $script:terraformMetadata -Encoding utf8NoBOM

        $script:context = [pscustomobject][ordered]@{
            Kind      = 'terraform-module-repo'
            Root      = $script:moduleDir
            Ecosystem = 'terraform'
            Source    = 'path-heuristic'
        }
        Mock Remove-AvmTelemetryTagLintDirective -ModuleName 'Avm.Authoring'
        Mock Get-AvmTerraformLocationInspection -ModuleName 'Avm.Authoring' { $null }
        Mock Get-AvmTerraformUnitTestSnapshot -ModuleName 'Avm.Authoring' { @() }
        Mock Get-AvmTerraformUtilityMigrationPlan -ModuleName 'Avm.Authoring' { @() }
        Mock Get-AvmTerraformProviderContractBinding -ModuleName 'Avm.Authoring' { @{} }
    }

    It 'rejects a non-terraform context' {
        $bicepCtx = [pscustomobject][ordered]@{
            Kind      = 'bicep-module'
            Root      = $TestDrive
            Ecosystem = 'bicep'
            Source    = 'path-heuristic'
        }
        {
            InModuleScope 'Avm.Authoring' -Parameters @{ C = $bicepCtx } {
                param($C)
                Invoke-AvmTerraformTransform -Context $C
            }
        } | Should -Throw -ExceptionType ([System.ArgumentException])
    }

    It 'rejects unsupported MaPoTF versions before running the bundled module-call profile: <Version>' -ForEach @(
        @{ Version = '0.5.0' }
        @{ Version = '1.0.0-rc.1' }
        @{ Version = 'invalid' }
    ) {
        $before = @(Get-ChildItem -LiteralPath $script:moduleDir -File | Sort-Object Name |
            ForEach-Object { '{0}:{1}' -f $_.Name, (Get-FileHash -LiteralPath $_.FullName).Hash })
        $bundledProfile = Join-Path $script:moduleRoot 'Resources' 'mapotf' 'module-call'
        InModuleScope Avm.Authoring -Parameters @{ C = $script:context; V = $Version; Bundled = $bundledProfile } {
            param($C, $V, $Bundled)
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = 'mapotf'; Version = $V; Source = 'cache'; Path = '/fake/mapotf' }
            }
            Mock Resolve-AvmMapotfConfigDir {
                if ($ProfileName -eq 'module-call') { $Bundled } else { "/fake/$ProfileName" }
            }
            Mock Invoke-AvmProcess { throw 'Native processes must not run.' }
            { Invoke-AvmTerraformTransform -Context $C } |
                Should -Throw -ExceptionType ([AvmToolException]) -ExpectedMessage '*MaPoTF * or later*'
            Should -Invoke Resolve-AvmTool -Exactly 1 -ParameterFilter { $Name -eq 'mapotf' }
            Should -Invoke Resolve-AvmTool -Exactly 0 -ParameterFilter { $Name -eq 'terraform' }
            Should -Invoke Get-AvmTerraformUtilityMigrationPlan -Exactly 0
            Should -Invoke Invoke-AvmProcess -Exactly 0
        }
        $after = @(Get-ChildItem -LiteralPath $script:moduleDir -File | Sort-Object Name |
            ForEach-Object { '{0}:{1}' -f $_.Name, (Get-FileHash -LiteralPath $_.FullName).Hash })
        $after | Should -Be $before
    }

    It 'allows an older MaPoTF with an overridden module-call profile' {
        InModuleScope Avm.Authoring -Parameters @{ C = $script:context } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = $Name; Version = '0.5.0'; Source = 'cache'; Path = "/fake/$Name" }
            }
            Mock Resolve-AvmMapotfConfigDir { "/fake/$ProfileName" }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            (Invoke-AvmTerraformTransform -Context $C).Status | Should -Be 'pass'
            Should -Invoke Invoke-AvmProcess -ParameterFilter { $ArgumentList[0] -eq 'transform' }
        }
    }

    It 'allows the bundled profile with the required MaPoTF version' {
        $bundledProfile = Join-Path $script:moduleRoot 'Resources' 'mapotf' 'module-call'
        InModuleScope Avm.Authoring -Parameters @{ C = $script:context; Bundled = $bundledProfile } {
            param($C, $Bundled)
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = $Name; Version = '1.0.0'; Source = 'cache'; Path = "/fake/$Name" }
            }
            Mock Resolve-AvmMapotfConfigDir {
                if ($ProfileName -eq 'module-call') { $Bundled } else { "/fake/$ProfileName" }
            }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            (Invoke-AvmTerraformTransform -Context $C).Status | Should -Be 'pass'
            Should -Invoke Invoke-AvmProcess -ParameterFilter { $ArgumentList[0] -eq 'transform' }
        }
    }

    It 'allows an older MaPoTF when no module-call profile is scheduled' {
        $bundledProfile = Join-Path $script:moduleRoot 'Resources' 'mapotf' 'module-call'
        InModuleScope Avm.Authoring -Parameters @{ C = $script:context; Bundled = $bundledProfile } {
            param($C, $Bundled)
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = $Name; Version = '0.5.0'; Source = 'cache'; Path = "/fake/$Name" }
            }
            Mock Resolve-AvmMapotfConfigDir {
                if ($ProfileName -eq 'module-call') { $Bundled } else { "/fake/$ProfileName" }
            }
            Mock Get-AvmTerraformTransformTarget {
                [pscustomobject]@{ Path = $C.Root; Scope = 'example'; Profiles = @('example', 'common') }
            }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Mock Invoke-AvmParallel { throw 'Example profile reached.' }
            { Invoke-AvmTerraformTransform -Context $C } | Should -Throw '*Example profile reached.*'
            Should -Invoke Invoke-AvmParallel -Exactly 1
        }
    }

    It 'routes utility migration mode without skipping other transforms: <Mode>' -ForEach @(
        @{ Mode = $null; Preserve = $false }
        @{ Mode = ''; Preserve = $false }
        @{ Mode = 'migrate'; Preserve = $false }
        @{ Mode = 'preserve'; Preserve = $true }
    ) {
        $previous = [Environment]::GetEnvironmentVariable('AVM_TF_UTILITY_MIGRATION')
        try {
            $value = if ($null -eq $Mode) { [NullString]::Value } else { $Mode }
            [Environment]::SetEnvironmentVariable('AVM_TF_UTILITY_MIGRATION', $value, 'Process')
            InModuleScope Avm.Authoring -Parameters @{ C = $script:context; Preserve = $Preserve } {
                param($C, $Preserve)
                Mock Resolve-AvmTool { [pscustomobject]@{ Name = $Name; Version = 'test'; Source = 'cache'; Path = "/fake/$Name" } }
                Mock Resolve-AvmMapotfConfigDir { "/fake/$ProfileName" }
                Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
                (Invoke-AvmTerraformTransform -Context $C).Status | Should -Be 'pass'
                Should -Invoke Get-AvmTerraformUtilityMigrationPlan -Exactly 1 -ParameterFilter {
                    [bool]$PreserveSelections -eq $Preserve
                }
                Should -Invoke Invoke-AvmProcess -Exactly 4 -ParameterFilter { $ArgumentList[0] -eq 'transform' }
            }
        }
        finally {
            $value = if ($null -eq $previous) { [NullString]::Value } else { $previous }
            [Environment]::SetEnvironmentVariable('AVM_TF_UTILITY_MIGRATION', $value, 'Process')
        }
    }

    It 'rejects an invalid utility migration mode before tool resolution or source changes: <Mode>' -ForEach @(
        @{ Mode = 'presrve' }
        @{ Mode = 'PRESERVE' }
        @{ Mode = ' migrate ' }
        @{ Mode = 'false' }
    ) {
        $previous = [Environment]::GetEnvironmentVariable('AVM_TF_UTILITY_MIGRATION')
        $before = [IO.File]::ReadAllBytes((Join-Path $script:moduleDir 'main.tf'))
        try {
            [Environment]::SetEnvironmentVariable('AVM_TF_UTILITY_MIGRATION', $Mode, 'Process')
            InModuleScope Avm.Authoring -Parameters @{ C = $script:context } {
                param($C)
                Mock Resolve-AvmTool { throw 'Tool resolution must not run.' }
                { Invoke-AvmTerraformTransform -Context $C } |
                    Should -Throw -ExceptionType ([AvmConfigurationException]) -ExpectedMessage '*AVM_TF_UTILITY_MIGRATION*'
                Should -Invoke Resolve-AvmTool -Exactly 0
            }
            [IO.File]::ReadAllBytes((Join-Path $script:moduleDir 'main.tf')) | Should -Be $before
        }
        finally {
            $value = if ($null -eq $previous) { [NullString]::Value } else { $previous }
            [Environment]::SetEnvironmentVariable('AVM_TF_UTILITY_MIGRATION', $value, 'Process')
        }
    }

    It 'captures pre-upgrade evidence before utility edits and reconciles providers before mocks' {
        InModuleScope Avm.Authoring -Parameters @{ C = $script:context } {
            param($C)
            $script:utilityPhases = [System.Collections.Generic.List[string]]::new()
            Mock Resolve-AvmTool { [pscustomobject]@{ Name = $Name; Version = 'test'; Source = 'cache'; Path = "/fake/$Name" } }
            Mock Resolve-AvmMapotfConfigDir { "/fake/$ProfileName" }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Mock Get-AvmTerraformUtilityMigrationPlan {
                $script:utilityPhases.Add('inspect')
                @([pscustomobject]@{ Target = [pscustomobject]@{ Path = $C.Root }; Telemetry = $true; Before = @{ requirements = @{} } })
            }
            Mock Get-AvmTerraformUnitTestSnapshot { $script:utilityPhases.Add('snapshot'); @() }
            Mock Invoke-AvmTerraformUtilityMigration { $script:utilityPhases.Add('upgrade') }
            Mock Invoke-AvmParallel {
                if ($InputObject[0].Profiles -contains 'provider-inheritance') {
                    $script:utilityPhases.Add('inheritance')
                }
                elseif ($InputObject[0].Profiles -contains 'provider-contract') {
                    $script:utilityPhases.Add('contracts')
                }
                else {
                    $script:utilityPhases.Add('source')
                }
            }
            Mock Invoke-AvmTerraformUtilityProviderCleanup { $script:utilityPhases.Add('providers') }
            Mock Invoke-AvmTerraformUnitTestMigration {
                $script:utilityPhases.Add('mocks')
                $Options.UtilityTelemetryPaths | Should -Be @($C.Root)
            }
            $null = Invoke-AvmTerraformTransform -Context $C
            $script:utilityPhases.ToArray() | Should -Be @(
                'inspect', 'snapshot', 'upgrade', 'source', 'source', 'providers', 'mocks', 'inheritance', 'contracts')
        }
    }

    It 'restores utility edits and backup bytes after a failed drift check' {
        $main = Join-Path $script:moduleDir 'main.tf'
        $backup = Join-Path $script:moduleDir 'main.tf.mptfbackup'
        $addedBackup = Join-Path $script:moduleDir 'variables.tf.mptfbackup'
        [byte[]]$backupBytes = @(0, 13, 10, 255)
        [System.IO.File]::WriteAllBytes($backup, $backupBytes)
        $before = [System.IO.File]::ReadAllBytes($main)
        InModuleScope Avm.Authoring -Parameters @{
            C = $script:context; Main = $main; Backup = $backup; AddedBackup = $addedBackup
        } {
            param($C, $Main, $Backup, $AddedBackup)
            Mock Resolve-AvmTool { [pscustomobject]@{ Name = $Name; Version = 'test'; Source = 'cache'; Path = "/fake/$Name" } }
            Mock Resolve-AvmMapotfConfigDir { "/fake/$ProfileName" }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Mock Invoke-AvmTerraformUtilityMigration {
                [System.IO.File]::WriteAllText($Main, 'module "changed" {}')
                [System.IO.File]::WriteAllText($Backup, 'rewritten backup')
                [System.IO.File]::WriteAllText($AddedBackup, 'new backup')
            }
            Mock Invoke-AvmTerraformUtilityProviderCleanup {
                throw [AvmConfigurationException]::new('unproven utility provider dependency')
            }
            { Invoke-AvmTerraformTransform -Context $C -CheckDrift } | Should -Throw '*unproven utility provider dependency*'
        }
        [System.IO.File]::ReadAllBytes($main) | Should -Be $before
        [System.IO.File]::ReadAllBytes($backup) | Should -Be $backupBytes
        Test-Path -LiteralPath $addedBackup | Should -BeFalse
    }

    It 'runs root, module, and common profiles for the root then cleans backups' {
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'mapotf'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/mapotf'
                }
            }
            Mock Resolve-AvmMapotfConfigDir { "/fake/$ProfileName" }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Invoke-AvmTerraformTransform -Context $C
        }
        $result.Engine         | Should -Be 'terraform'
        $result.Tool           | Should -Be 'mapotf/test'
        $result.ToolPath       | Should -Be '/fake/mapotf'
        $result.ToolSource     | Should -Be 'cache'
        $result.Status         | Should -Be 'pass'
        $result.FilesProcessed | Should -Be 2
        @($result.Changed).Count | Should -Be 0
        @($result.Issues).Count  | Should -Be 0

        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -eq 'transform' -and
                $ArgumentList -contains '/fake/provider-inheritance' -and
                $ArgumentList -notcontains '/fake/common' -and
                $ArgumentList -notcontains '/fake/provider-restore'
            }
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $FilePath -eq '/fake/mapotf' -and
                $ArgumentList[0] -eq 'transform' -and
                ([array]::IndexOf($ArgumentList, '/fake/root')) -lt ([array]::IndexOf($ArgumentList, '/fake/module')) -and
                ([array]::IndexOf($ArgumentList, '/fake/module')) -lt ([array]::IndexOf($ArgumentList, '/fake/common')) -and
                $ArgumentList -contains '--tf-dir' -and
                [string]::IsNullOrWhiteSpace([string]$EnvVars['TF_PLUGIN_CACHE_DIR']) -and
                -not [string]::IsNullOrWhiteSpace([string]$EnvVars['MAPOTF_PROVIDER_SCHEMA_CACHE_DIR']) -and
                -not [string]::IsNullOrWhiteSpace([string]$EnvVars['MAPOTF_MODULE_SOURCE_CACHE_DIR'])
            }
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -eq 'transform' -and
                $ArgumentList -contains '/fake/module-call' -and
                $ArgumentList -contains '/fake/variable-order' -and
                $ArgumentList -contains '/fake/common' -and
                ([array]::IndexOf($ArgumentList, '/fake/module-call')) -lt ([array]::IndexOf($ArgumentList, '/fake/variable-order')) -and
                ([array]::IndexOf($ArgumentList, '/fake/variable-order')) -lt ([array]::IndexOf($ArgumentList, '/fake/common'))
            }
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $FilePath -eq '/fake/mapotf' -and
                $ArgumentList[0] -eq 'clean-backup' -and
                $ArgumentList -contains '--tf-dir'
            }
            Should -Invoke Remove-AvmTelemetryTagLintDirective -Exactly 1
        }
    }

    It 'keeps inspection dependencies through migration and cleans them after <Failure>, drift=<CheckDrift>' -TestCases @(
        foreach ($checkDrift in @($false, $true)) {
            foreach ($failure in @('none', 'snapshot', 'migration')) {
                @{ Failure = $failure; CheckDrift = $checkDrift }
            }
        }
    ) {
        param($Failure, $CheckDrift)
        $providers = Join-Path -Path $script:moduleDir -ChildPath '.terraform' -AdditionalChildPath 'providers'
        $null = New-Item -ItemType Directory -Path $providers -Force
        $providerFile = Join-Path $providers 'original.bin'
        [byte[]]$providerBytes = @(0, 13, 10, 255)
        [System.IO.File]::WriteAllBytes($providerFile, $providerBytes)
        InModuleScope Avm.Authoring -Parameters @{
            C = $script:context; Failure = $Failure; CheckDrift = $CheckDrift
            Providers = $providers; ProviderFile = $providerFile; ProviderBytes = $providerBytes
        } {
            param($C, $Failure, $CheckDrift, $Providers, $ProviderFile, $ProviderBytes)
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = $Name; Version = 'test'; Source = 'cache'; Path = "/fake/$Name" }
            }
            Mock Resolve-AvmMapotfConfigDir { "/fake/$ProfileName" }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Mock Get-AvmTerraformUnitTestSnapshot {
                $script:AvmTestInspectionRoot = $Options.InspectionRoot
                $null = New-Item -ItemType Directory -Path $Options.InspectionRoot
                Set-Content -LiteralPath (Join-Path $Options.InspectionRoot 'dependency.tf') -Value 'terraform {}'
                $linkType = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
                $null = New-Item -ItemType $linkType -Path (Join-Path $Options.InspectionRoot 'providers') `
                    -Target $Providers
                if ($Failure -ceq 'snapshot') {
                    throw [System.InvalidOperationException]::new('snapshot failed')
                }
                @()
            }
            Mock Invoke-AvmTerraformUnitTestMigration {
                Test-Path -LiteralPath (Join-Path $Options.InspectionRoot 'dependency.tf') | Should -BeTrue
                [System.IO.File]::ReadAllBytes(
                    (Join-Path -Path $Options.InspectionRoot -ChildPath 'providers' -AdditionalChildPath 'original.bin')) |
                    Should -Be $ProviderBytes
                if ($Failure -ceq 'migration') {
                    throw [System.InvalidOperationException]::new('migration failed')
                }
            }
            if ($Failure -ceq 'none') {
                (Invoke-AvmTerraformTransform -Context $C -CheckDrift:$CheckDrift).Status | Should -Be 'pass'
            }
            else {
                { Invoke-AvmTerraformTransform -Context $C -CheckDrift:$CheckDrift } | Should -Throw "*$Failure failed*"
            }
            Test-Path -LiteralPath $script:AvmTestInspectionRoot | Should -BeFalse
            Test-Path -LiteralPath $ProviderFile | Should -BeTrue
            [System.IO.File]::ReadAllBytes($ProviderFile) | Should -Be $ProviderBytes
            Remove-Variable AvmTestInspectionRoot -Scope Script
        }
    }

    It 'does not annotate a location that already exists in a prefix-free module' {
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'metadata.json') `
            -Value '{"canonicalType":"helper"}' -Encoding utf8NoBOM
        $variables = Join-Path $script:moduleDir 'variables.tf'
        Set-Content -LiteralPath $variables -Encoding utf8NoBOM -Value @'
variable "location" {
  type        = string
  description = "The Azure region for this module's resources or telemetry deployment."
  nullable    = false
}
'@
        $before = Get-Content -LiteralPath $variables -Raw
        InModuleScope 'Avm.Authoring' -Parameters @{ C = $script:context } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = $Name; Version = 'test'; Source = 'cache'; Path = "/fake/$Name" }
            }
            Mock Resolve-AvmMapotfConfigDir { "/fake/$ProfileName" }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Mock Get-AvmTerraformLocationInspection {
                @{ type = 'string'; nullable = $false; mptf = @{ block_address = 'variable.location' } }
            }
            Mock Set-AvmRequiredLocationLintDirective

            $null = Invoke-AvmTerraformTransform -Context $C

            Should -Invoke Get-AvmTerraformLocationInspection -Exactly 1
            Should -Invoke Set-AvmRequiredLocationLintDirective -Exactly 0
        }
        Get-Content -LiteralPath $variables -Raw | Should -BeExactly $before
    }

    It 'runs example rules before common rules without applying them to modules' {
        $ctx = $script:context
        $example = Join-Path $ctx.Root 'examples' 'default'
        $child = Join-Path $ctx.Root 'modules' 'child'
        New-Item -ItemType Directory -Path $example, $child -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $example 'main.tf') -Value 'locals {}' -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $child 'terraform.tf') -Value 'terraform {}' -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $child 'metadata.json') -Value $script:terraformMetadata -Encoding utf8NoBOM

        InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx; Example = $example } {
            param($C, $Example)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = $Name; Version = 'test'; Source = 'cache'; Path = "/fake/$Name"
                }
            }
            Mock Resolve-AvmMapotfConfigDir { "/fake/$ProfileName" }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }

            Invoke-AvmTerraformTransform -Context $C | Out-Null

            Should -Invoke Get-AvmTerraformUnitTestSnapshot -Exactly 1 -ParameterFilter {
                $ModuleTargets.Count -eq 3 -and
                @($ModuleTargets | Where-Object { $_.Path -ceq $Example -and $_.Profiles -contains 'example' }).Count -eq 1
            }
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -eq 'transform' -and
                $WorkingDirectory -eq $Example -and
                $ArgumentList -contains '/fake/example' -and
                $ArgumentList -contains '/fake/common' -and
                ([array]::IndexOf($ArgumentList, '/fake/example')) -lt ([array]::IndexOf($ArgumentList, '/fake/common')) -and
                $ArgumentList -notcontains '/fake/root' -and
                $ArgumentList -notcontains '/fake/module'
            }
            Should -Invoke Invoke-AvmProcess -Exactly 8 -ParameterFilter {
                $ArgumentList[0] -eq 'transform' -and
                $WorkingDirectory -ne $Example -and
                $ArgumentList -notcontains '/fake/example'
            }
        }
    }

    It 'finishes module targets and forwards child inputs before parent and example scopes' {
        $ctx = $script:context
        InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = $Name; Version = 'test'; Platform = 'test'
                    Source = 'cache'; Path = "/fake/$Name"
                }
            }
            Mock Resolve-AvmMapotfConfigDir { "/fake/$ProfileName" }
            Mock Get-AvmTerraformTransformTarget {
                @(
                    [pscustomobject]@{ Path = $C.Root; Scope = 'root'; Profiles = @('root', 'module', 'common') }
                    [pscustomobject]@{ Path = '/fake/module'; Scope = 'module'; Profiles = @('module', 'common') }
                    [pscustomobject]@{ Path = '/fake/example'; Scope = 'example'; Profiles = @('example', 'provider-cleanup', 'common') }
                    [pscustomobject]@{ Path = '/fake/second-example'; Scope = 'example'; Profiles = @('example', 'provider-cleanup', 'common') }
                )
            }
            $script:transformBatches = [System.Collections.Generic.List[string]]::new()
            Mock Invoke-AvmParallel { $script:transformBatches.Add(($InputObject.Scope -join ',')) }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Mock Get-AvmRemainingModtmIssue { @() }

            Invoke-AvmTerraformTransform -Context $C -ThrottleLimit 4 | Out-Null

            Should -Invoke Invoke-AvmParallel -Exactly 2 -ParameterFilter {
                $FunctionName -eq 'Invoke-AvmMapotfTransformTarget' -and
                $InputObject.Count -eq 2 -and
                $ThrottleLimit -eq 4
            }
            $script:transformBatches.ToArray() |
                Should -Be @('root,module', 'module', 'root', 'example,example', 'root,module,example,example', 'root,module,example,example')
        }
    }

    It 'unsets an ambient shared plugin cache for every transform phase' {
        $ctx = $script:context
        InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            $savedPluginCache = $env:TF_PLUGIN_CACHE_DIR
            $savedDataDirectory = [Environment]::GetEnvironmentVariable('TF_DATA_DIR', 'Process')
            try {
                $env:TF_PLUGIN_CACHE_DIR = '/fake/plugin-cache'
                $env:TF_DATA_DIR = '/fake/source-data'
                Mock Resolve-AvmTool {
                    [pscustomobject]@{
                        Name = $Name; Version = 'test'; Platform = 'test'
                        Source = 'cache'; Path = "/fake/$Name"
                    }
                }
                Mock Resolve-AvmMapotfConfigDir { "/fake/$ProfileName" }
                Mock Get-AvmTerraformTransformTarget {
                    @(
                        [pscustomobject]@{ Path = $C.Root; Scope = 'root'; Profiles = @('root', 'module', 'common') }
                        [pscustomobject]@{ Path = '/fake/example'; Scope = 'example'; Profiles = @('example', 'provider-cleanup', 'common') }
                        [pscustomobject]@{ Path = '/fake/test'; Scope = 'test'; Profiles = @('module-call', 'variable-order', 'provider-cleanup', 'test') }
                    )
                }
                Mock Invoke-AvmParallel
                Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
                Mock Get-AvmRemainingModtmIssue { @() }

                Invoke-AvmTerraformTransform -Context $C -ThrottleLimit 4 | Out-Null

                Should -Invoke Invoke-AvmParallel -Exactly 6 -ParameterFilter {
                    $ThrottleLimit -eq 4 -and
                    [string]::IsNullOrWhiteSpace([string]$Argument.EnvVars.TF_PLUGIN_CACHE_DIR) -and
                    $Argument.EnvVars.ContainsKey('TF_DATA_DIR') -and
                    [string]::IsNullOrWhiteSpace([string]$Argument.EnvVars.TF_DATA_DIR) -and
                    $Argument.EnvVars.ContainsKey('TF_CLI_ARGS')
                }
                $env:TF_PLUGIN_CACHE_DIR | Should -Be '/fake/plugin-cache'
                $env:TF_DATA_DIR | Should -Be '/fake/source-data'
            }
            finally {
                $env:TF_PLUGIN_CACHE_DIR = $savedPluginCache
                [Environment]::SetEnvironmentVariable('TF_DATA_DIR',
                    $(if ($null -eq $savedDataDirectory) { [NullString]::Value } else { $savedDataDirectory }), 'Process')
            }
        }
    }

    It 'routes MaPoTF caches through AVM_HOME for every phase, drift=<CheckDrift>' -TestCases @(
        @{ CheckDrift = $false }
        @{ CheckDrift = $true }
    ) {
        param($CheckDrift)

        InModuleScope Avm.Authoring -Parameters @{ C = $script:context; CheckDrift = $CheckDrift } {
            param($C, $CheckDrift)
            $savedHome = $env:AVM_HOME
            $savedModuleCache = $env:MAPOTF_MODULE_SOURCE_CACHE_DIR
            try {
                $env:AVM_HOME = Join-Path $C.Root 'avm-home'
                $env:MAPOTF_MODULE_SOURCE_CACHE_DIR = '/ambient/module-cache'
                $expectedCache = Join-Path $env:AVM_HOME 'cache'
                Mock Resolve-AvmTool {
                    [pscustomobject]@{ Name = $Name; Version = 'test'; Source = 'cache'; Path = "/fake/$Name" }
                }
                Mock Resolve-AvmMapotfConfigDir { "/fake/$ProfileName" }
                Mock Get-AvmTerraformTransformTarget {
                    @(
                        [pscustomobject]@{ Path = $C.Root; Scope = 'root'; Profiles = @('root', 'module', 'common') }
                        [pscustomobject]@{ Path = '/fake/example'; Scope = 'example'; Profiles = @('example', 'provider-cleanup', 'common') }
                        [pscustomobject]@{ Path = '/fake/test'; Scope = 'test'; Profiles = @('module-call', 'variable-order', 'provider-cleanup', 'test') }
                    )
                }
                Mock Invoke-AvmParallel
                Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
                Mock Get-AvmRemainingModtmIssue { @() }

                Invoke-AvmTerraformTransform -Context $C -ThrottleLimit 4 -CheckDrift:$CheckDrift | Out-Null

                Should -Invoke Invoke-AvmParallel -Exactly 6 -ParameterFilter {
                    $Argument.EnvVars.MAPOTF_PROVIDER_SCHEMA_CACHE_DIR -ceq (Join-Path $expectedCache 'mapotf-provider-schema') -and
                    $Argument.EnvVars.MAPOTF_MODULE_SOURCE_CACHE_DIR -ceq (Join-Path $expectedCache 'mapotf-module-source') -and
                    -not $Argument.EnvVars.ContainsKey('MAPOTF_MODULE_SOURCE_CACHE') -and
                    -not $Argument.EnvVars.ContainsKey('MAPOTF_MODULE_SOURCE_CACHE_TTL')
                }
                Should -Invoke Invoke-AvmProcess -Exactly 3 -ParameterFilter {
                    $ArgumentList[0] -eq 'clean-backup' -and
                    $EnvVars.MAPOTF_MODULE_SOURCE_CACHE_DIR -ceq (Join-Path $expectedCache 'mapotf-module-source')
                }
                $env:MAPOTF_MODULE_SOURCE_CACHE_DIR | Should -BeExactly '/ambient/module-cache'
            }
            finally {
                [Environment]::SetEnvironmentVariable('AVM_HOME',
                    $(if ($null -eq $savedHome) { [NullString]::Value } else { $savedHome }), 'Process')
                [Environment]::SetEnvironmentVariable('MAPOTF_MODULE_SOURCE_CACHE_DIR',
                    $(if ($null -eq $savedModuleCache) { [NullString]::Value } else { $savedModuleCache }), 'Process')
            }
        }
    }

    It 'finishes modules and examples before forwarding nested test wrapper inputs' {
        InModuleScope 'Avm.Authoring' -Parameters @{ C = $script:context } {
            param($C)
            $child = Join-Path $C.Root 'modules' 'child'
            $example = Join-Path $C.Root 'examples' 'default'
            $wrapper = Join-Path $C.Root 'tests' 'wrapper'
            $inner = Join-Path $wrapper 'inner'
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = $Name; Version = 'test'; Source = 'cache'; Path = "/fake/$Name" }
            }
            Mock Resolve-AvmMapotfConfigDir { "/fake/$ProfileName" }
            Mock Get-AvmTerraformTransformTarget {
                @(
                    [pscustomobject]@{ Path = $C.Root; Scope = 'root'; Profiles = @('root', 'module', 'common') }
                    [pscustomobject]@{ Path = $child; Scope = 'module'; Profiles = @('module', 'common') }
                    [pscustomobject]@{ Path = $example; Scope = 'example'; Profiles = @('example', 'provider-cleanup', 'common') }
                    [pscustomobject]@{ Path = $wrapper; Scope = 'test'; Profiles = @('module-call', 'variable-order', 'provider-cleanup', 'test') }
                    [pscustomobject]@{ Path = $inner; Scope = 'test'; Profiles = @('module-call', 'variable-order', 'provider-cleanup', 'test') }
                )
            }
            $script:wrapperTransformBatches = [System.Collections.Generic.List[string]]::new()
            Mock Invoke-AvmParallel { $script:wrapperTransformBatches.Add(($InputObject.Path -join '|')) }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Mock Get-AvmRemainingModtmIssue { @() }

            Invoke-AvmTerraformTransform -Context $C -ThrottleLimit 4 | Out-Null

            $script:wrapperTransformBatches.ToArray() |
                Should -Be @(("$($C.Root)|$child"), $child, $C.Root, $example, $inner, $wrapper,
                    ("$($C.Root)|$child|$example|$wrapper|$inner"),
                    ("$($C.Root)|$child|$example|$wrapper|$inner"))
            Should -Invoke Invoke-AvmParallel -Exactly 8 -ParameterFilter { $ThrottleLimit -eq 4 }
        }
    }

    It 'restricts module-call propagation to required locations only for test wrappers' {
        InModuleScope 'Avm.Authoring' {
            $options = [pscustomobject]@{
                ToolPath = '/fake/mapotf'
                ProfileDirs = @{
                    'module-call' = '/fake/module-call'
                    'variable-order' = '/fake/variable-order'
                    'provider-cleanup' = '/fake/provider-cleanup'
                }
                EnvVars = @{}
            }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            foreach ($scope in @('root', 'test')) {
                Invoke-AvmMapotfTransformTarget -Target ([pscustomobject]@{
                        Path = $TestDrive
                        Scope = $scope
                        Profiles = @('module-call', 'variable-order', 'provider-cleanup')
                    }) -Options $options
            }

            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $ArgumentList -contains '--mptf-var' -and $ArgumentList -contains 'test_wrapper=true' -and
                ([array]::IndexOf($ArgumentList, '/fake/module-call')) -lt ([array]::IndexOf($ArgumentList, '/fake/variable-order')) -and
                ([array]::IndexOf($ArgumentList, '/fake/variable-order')) -lt ([array]::IndexOf($ArgumentList, '/fake/provider-cleanup'))
            }
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $ArgumentList -notcontains 'test_wrapper=true'
            }
        }
    }

    It 'throws AvmConfigurationException when a scoped transform target times out' {
        InModuleScope 'Avm.Authoring' {
            $options = [pscustomobject]@{
                ToolPath = '/fake/mapotf'
                ProfileDirs = @{
                    'module' = '/fake/module'
                }
                EnvVars = @{}
                TransformTimeoutSec = 600
            }
            $target = [pscustomobject]@{
                Path = $TestDrive
                Scope = 'module'
                Profiles = @('module')
            }
            Mock Invoke-AvmProcess { throw [System.TimeoutException]::new('timeout') }

            { Invoke-AvmMapotfTransformTarget -Target $target -Options $options } |
                Should -Throw '*timed out after 600 seconds*'

            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -eq 'transform' -and $TimeoutSec -eq 600
            }
        }
    }

    It 'removes competing terraform binaries from the child PATH without mutating the caller PATH' {
        $ctx = $script:context
        $entrypoint = if ([OperatingSystem]::IsWindows()) { 'terraform.exe' } else { 'terraform' }
        $pinnedDir = Join-Path $TestDrive 'pinned-terraform'
        $strayDir = Join-Path $TestDrive 'stray-terraform'
        $safeDir = Join-Path $TestDrive 'safe-bin'
        New-Item -ItemType Directory -Path $pinnedDir, $strayDir, $safeDir -Force | Out-Null
        New-Item -ItemType File -Path (Join-Path $pinnedDir $entrypoint), (Join-Path $strayDir $entrypoint) -Force | Out-Null
        $injectedPath = @($strayDir, $safeDir, $pinnedDir) -join [System.IO.Path]::PathSeparator

        $originalPath = $env:PATH
        try {
            $env:PATH = $injectedPath
            $observedPath = InModuleScope 'Avm.Authoring' -Parameters @{
                C = $ctx
                P = (Join-Path $pinnedDir $entrypoint)
            } {
                param($C, $P)
                Mock Resolve-AvmTool {
                    if ($Name -eq 'terraform') {
                        [pscustomobject]@{
                            Name = 'terraform'; Version = 'test'; Platform = 'test'
                            Source = 'cache'; Path = $P
                        }
                    }
                    else {
                        [pscustomobject]@{
                            Name = 'mapotf'; Version = 'test'; Platform = 'test'
                            Source = 'cache'; Path = (Join-Path $TestDrive 'mapotf')
                        }
                    }
                }
                Mock Resolve-AvmMapotfConfigDir { $TestDrive }
                Mock Invoke-AvmProcess {
                    $script:childPath = $EnvVars['PATH']
                    [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
                }
                Invoke-AvmTerraformTransform -Context $C | Out-Null
                return $script:childPath
            }

            $entries = @($observedPath -split [regex]::Escape([string][System.IO.Path]::PathSeparator))
            $entries[0] | Should -Be $pinnedDir
            $entries | Should -Contain $safeDir
            $entries | Should -Not -Contain $strayDir
            @($entries | Where-Object {
                    Test-Path -LiteralPath (Join-Path $_ $entrypoint) -PathType Leaf
                }).Count | Should -Be 1
            $env:PATH | Should -Be $injectedPath
        }
        finally {
            $env:PATH = $originalPath
        }
    }

    It 'reports the files mapotf changed in the Changed array' {
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'mapotf'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/mapotf'
                }
            }
            Mock Resolve-AvmMapotfConfigDir { '/fake/configs' }
            Mock Invoke-AvmProcess {
                if ($ArgumentList[0] -eq 'transform') {
                    $i = [array]::IndexOf([object[]]$ArgumentList, '--tf-dir')
                    $tfDir = $ArgumentList[$i + 1]
                    Add-Content -LiteralPath (Join-Path $tfDir 'main.tf') -Value '# rewritten by mapotf'
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformTransform -Context $C
        }
        $result.Status           | Should -Be 'pass'
        @($result.Changed).Count | Should -Be 1
        $result.Changed[0]       | Should -Be 'main.tf'
        @($result.Issues).Count  | Should -Be 0
    }

    It 'fails when an author-owned modtm resource remains after migration' {
        $script:context | Should -Not -BeNullOrEmpty
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'main.tf') -Encoding utf8NoBOM -Value @'
resource "modtm_custom" "authored" {}
'@
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $script:context } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = $Name; Version = 'test'; Source = 'cache'; Path = "/fake/$Name" }
            }
            Mock Resolve-AvmMapotfConfigDir { "/fake/$ProfileName" }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Invoke-AvmTerraformTransform -Context $C
        }

        $result.Status | Should -Be 'fail'
        $result.Issues | Should -HaveCount 1
        $result.Issues[0].File | Should -BeExactly 'main.tf'
        $result.Issues[0].Line | Should -Be 1
        $result.Issues[0].Code | Should -BeExactly 'avm.tf.modtm-remains'
    }

    It 'reports author-owned modtm data in an example instead of removing its provider' {
        $example = Join-Path $script:moduleDir 'examples' 'default'
        $null = New-Item -ItemType Directory -Path $example -Force
        Set-Content -LiteralPath (Join-Path $example 'main.tf') -Encoding utf8NoBOM -Value @'
data "modtm_module_source" "custom" {
  module_path = path.module
}
'@

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $script:context } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = $Name; Version = 'test'; Source = 'cache'; Path = "/fake/$Name" }
            }
            Mock Resolve-AvmMapotfConfigDir { "/fake/$ProfileName" }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Invoke-AvmTerraformTransform -Context $C
        }

        $result.Status | Should -Be 'fail'
        $result.Issues | Should -HaveCount 1
        $result.Issues[0].File.Replace('\', '/') | Should -BeExactly 'examples/default/main.tf'
        $result.Issues[0].Code | Should -BeExactly 'avm.tf.modtm-remains'
    }

    It 'rewrites standard modtm mocks and references in Terraform test files' {
        $testDir = Join-Path $script:moduleDir 'tests' 'unit'
        $null = New-Item -ItemType Directory -Path $testDir -Force
        $testFile = Join-Path $testDir 'telemetry.tftest.hcl'
        Set-Content -LiteralPath $testFile -Encoding utf8NoBOM -Value @'
mock_provider "modtm" {}
mock_provider "random" {}
mock_provider "azapi" {}

run "telemetry" {
  assert {
    condition     = can(modtm_telemetry.telemetry[0])
    error_message = "Telemetry must be created."
  }
}
'@

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $script:context } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = $Name; Version = 'test'; Source = 'cache'; Path = "/fake/$Name" }
            }
            Mock Resolve-AvmMapotfConfigDir { "/fake/$ProfileName" }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Invoke-AvmTerraformTransform -Context $C
        }

        $result.Status | Should -Be 'pass'
        $result.Changed | Should -Contain ([System.IO.Path]::Combine('tests', 'unit', 'telemetry.tftest.hcl'))
        $updated = Get-Content -LiteralPath $testFile -Raw
        $updated | Should -Not -Match 'mock_provider "modtm"'
        $updated | Should -Not -Match 'mock_provider "random"'
        [regex]::Matches($updated, 'mock_provider "azapi"').Count | Should -Be 1
        $updated | Should -Match 'can\(azapi_resource\.telemetry\[0\]\)'
        $result.FilesProcessed | Should -Be 3
    }

    It 'preserves random mocks when a real random resource or requirement remains' -TestCases @(
        @{ Source = 'resource "random_string" "suffix" { length = 4 }'; SourceFile = 'main.tf' }
        @{ Source = 'terraform { required_providers { random = { source = "hashicorp/random" } } }'; SourceFile = 'main.tf' }
        @{ Source = '{"resource":{"random_string":{"suffix":{"length":4}}}}'; SourceFile = 'generated.tf.json' }
        @{ Source = '{"locals":'; SourceFile = 'generated.tf.json' }
        @{ Source = '{"locals":{},"terraform":{"backend":{}}}'; SourceFile = 'generated.tf.json' }
    ) {
        param($Source, $SourceFile)
        Add-Content -LiteralPath (Join-Path $script:moduleDir $SourceFile) -Value $Source
        $testDir = Join-Path $script:moduleDir 'tests' 'unit'
        $null = New-Item -ItemType Directory -Path $testDir -Force
        $testFile = Join-Path $testDir 'random.tftest.hcl'
        Set-Content -LiteralPath $testFile -Value 'mock_provider "random" {}' -Encoding utf8NoBOM
        $before = [System.IO.File]::ReadAllBytes($testFile)

        InModuleScope Avm.Authoring -Parameters @{ Root = $script:moduleDir } {
            param($Root)
            Remove-AvmLegacyTelemetryTestMock -Root $Root -ModuleTargets @(
                [pscustomobject]@{ Path = $Root; Profiles = @('root') })
        }

        [System.IO.File]::ReadAllBytes($testFile) | Should -Be $before
    }

    It 'provides valid AzAPI unit data for a standard telemetry mock exactly once' -TestCases @(
        @{ Provider = 'modtm' }
        @{ Provider = 'azapi' }
    ) {
        param($Provider)
        $testDir = Join-Path $script:moduleDir 'tests' 'unit'
        $null = New-Item -ItemType Directory -Path $testDir -Force
        $testFile = Join-Path $testDir 'telemetry.tftest.hcl'
        Set-Content -LiteralPath $testFile -Value "mock_provider `"$Provider`" {}" -Encoding utf8NoBOM

        $firstPass = InModuleScope Avm.Authoring -Parameters @{ Root = $script:moduleDir; TestPath = $testFile } {
            param($Root, $TestPath)
            $targets = @([pscustomobject]@{ Path = $Root; Profiles = @('root') })
            Remove-AvmLegacyTelemetryTestMock -Root $Root -ModuleTargets $targets
            $firstPass = [System.IO.File]::ReadAllText($TestPath)
            Remove-AvmLegacyTelemetryTestMock -Root $Root -ModuleTargets $targets
            return $firstPass
        }

        $updated = [System.IO.File]::ReadAllText($testFile)
        $updated | Should -BeExactly $firstPass
        $updated | Should -Not -Match 'mock_provider "modtm"'
        [regex]::Matches($updated, 'mock_provider "azapi"').Count | Should -Be 1
        $updated | Should -Match 'subscription_resource_id\s*=\s*"/subscriptions/00000000-0000-0000-0000-000000000000"'
    }

    It 'preserves an authored AzAPI mock while retiring modtm' {
        $testDir = Join-Path $script:moduleDir 'tests' 'unit'
        $null = New-Item -ItemType Directory -Path $testDir -Force
        $testFile = Join-Path $testDir 'telemetry.tftest.hcl'
        $mock = @'
mock_provider "azapi" {
  mock_data "azapi_client_config" {
    defaults = { subscription_id = "11111111-1111-1111-1111-111111111111" }
  }
}
'@
        Set-Content -LiteralPath $testFile -Value ($mock + "`nmock_provider `"modtm`" {}`n") -Encoding utf8NoBOM
        InModuleScope Avm.Authoring -Parameters @{ Root = $script:moduleDir } {
            param($Root)
            Remove-AvmLegacyTelemetryTestMock -Root $Root -ModuleTargets @(
                [pscustomobject]@{ Path = $Root; Profiles = @('root') })
        }
        ([System.IO.File]::ReadAllText($testFile)).TrimEnd() | Should -BeExactly $mock.TrimEnd()
    }

    It 'rejects ambiguous replacement-provider mocks without rewriting the file' -TestCases @(
        @{ Extra = 'provider "azapi" {}' }
        @{ Extra = "run `"setup`" {`n  module { source = `"./setup`" }`n}`n" }
        @{ Extra = "run `"mapped`" {`n  providers = { modtm = modtm }`n}`n" }
        @{ Extra = 'mock_provider "azapi" { alias = "alternate" }' }
        @{ Extra = "mock_provider `"azapi`" { source = `"./mocks`" }`nrun `"mapped`" {`n  providers = { modtm = modtm }`n}`n" }
        @{ Extra = "mock_provider `"azapi`" { source = `"./mocks`" }`nrun `"setup`" {`n  module { source = `"./setup`" }`n}`n" }
    ) {
        param($Extra)
        $testDir = Join-Path $script:moduleDir 'tests' 'unit'
        $null = New-Item -ItemType Directory -Path $testDir -Force
        $testFile = Join-Path $testDir 'telemetry.tftest.hcl'
        Set-Content -LiteralPath $testFile -Value ("mock_provider `"modtm`" {}`n" + $Extra) -Encoding utf8NoBOM
        $before = [System.IO.File]::ReadAllBytes($testFile)
        {
            InModuleScope Avm.Authoring -Parameters @{ Root = $script:moduleDir } {
                param($Root)
                Remove-AvmLegacyTelemetryTestMock -Root $Root -ModuleTargets @(
                    [pscustomobject]@{ Path = $Root; Profiles = @('root') })
            }
        } | Should -Throw '*Cannot automatically migrate telemetry mocks*'
        [System.IO.File]::ReadAllBytes($testFile) | Should -Be $before
    }

    It 'does not introduce a mocked provider into an integration test' {
        $testDir = Join-Path $script:moduleDir 'tests' 'integration'
        $null = New-Item -ItemType Directory -Path $testDir -Force
        $testFile = Join-Path $testDir 'telemetry.tftest.hcl'
        Set-Content -LiteralPath $testFile -Value 'mock_provider "modtm" {}' -Encoding utf8NoBOM
        InModuleScope Avm.Authoring -Parameters @{ Root = $script:moduleDir } {
            param($Root)
            Remove-AvmLegacyTelemetryTestMock -Root $Root -ModuleTargets @(
                [pscustomobject]@{ Path = $Root; Profiles = @('root') })
        }
        [System.IO.File]::ReadAllText($testFile) | Should -Not -Match 'mock_provider'
    }

    It 'requires complete native accounting before retiring aliased test mocks: <ExtraProvider>' -TestCases @(
        @{ ExtraProvider = '' }
        @{ ExtraProvider = 'modtm' }
        @{ ExtraProvider = 'random' }
    ) {
        param($ExtraProvider)
        $unit = Join-Path $script:moduleDir 'tests' 'unit'
        $null = New-Item -ItemType Directory -Path $unit -Force
        $testFile = Join-Path $unit 'aliases.tftest.hcl'
        $alias = @'
mock_provider "azapi" {
  alias = "alternate"
  mock_data "azapi_resource_list" {
    defaults = { output = { value = ["authored"] } }
  }
}
'@
        $source = $alias + @'

mock_provider "modtm" {}
mock_provider "random" {}
run "aliased" {
  providers = { azapi = azapi.alternate, modtm = modtm, random = random }
}
'@
        if ($ExtraProvider) {
            $source += "`nvariables { unexpected = /* outside the validated map */ $ExtraProvider }`n"
        }
        [System.IO.File]::WriteAllText($testFile, $source, [System.Text.UTF8Encoding]::new($false))
        $invoke = {
            InModuleScope Avm.Authoring -Parameters @{ Root = $script:moduleDir; TestFile = $testFile } {
                param($Root, $TestFile)
                Remove-AvmLegacyTelemetryTestMock -Root $Root -ModuleTargets @(
                    [pscustomobject]@{ Path = $Root; Profiles = @('root') }
                ) -UnitTestPlans @(
                    [pscustomobject]@{
                        Path = $TestFile
                        TargetPaths = @($Root)
                        MockMigrationValidated = $true
                        AddDefaultAzapiMock = $true
                        RetiredProviderReferences = @{ modtm = 1; random = 1 }
                    }
                )
            }
        }
        if ($ExtraProvider) {
            $invoke | Should -Throw '*review*'
            [System.IO.File]::ReadAllText($testFile) | Should -BeExactly $source
        }
        else {
            & $invoke
            $updated = [System.IO.File]::ReadAllText($testFile)
            $updated.Contains($alias) | Should -BeTrue
            [regex]::Matches($updated, 'mock_provider "azapi"').Count | Should -Be 2
            $updated | Should -Not -Match 'mock_provider "(modtm|random)"'
            $updated | Should -Match 'subscription_resource_id = "/subscriptions/00000000-0000-0000-0000-000000000000"'
            $updated | Should -Match 'providers = \{ azapi = azapi.alternate, modtm = modtm, random = random \}'
        }
    }

    It 'preserves random mocks when a module dependency is not scanned' -TestCases @(
        @{ Source = 'Azure/naming/azurerm' }
        @{ Source = './unscanned-child' }
        @{ Source = '../shared' }
        @{ Source = './unscanned-child'; Header = 'module /* child */ "dependency"' }
        @{ Source = './unscanned-child'; Header = "module`n`"dependency`"" }
    ) {
        param($Source, $Header = 'module "dependency"')
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'main.tf') -Encoding utf8NoBOM `
            -Value "$Header {`n  source = `"$Source`"`n}`n"
        $testDir = Join-Path $script:moduleDir 'tests' 'unit'
        $null = New-Item -ItemType Directory -Path $testDir -Force
        $testFile = Join-Path $testDir 'random.tftest.hcl'
        Set-Content -LiteralPath $testFile -Value 'mock_provider "random" {}' -Encoding utf8NoBOM
        $before = [System.IO.File]::ReadAllBytes($testFile)

        InModuleScope Avm.Authoring -Parameters @{ Root = $script:moduleDir } {
            param($Root)
            Remove-AvmLegacyTelemetryTestMock -Root $Root -ModuleTargets @(
                [pscustomobject]@{ Path = $Root; Profiles = @('root') })
        }

        [System.IO.File]::ReadAllBytes($testFile) | Should -Be $before
    }

    It 'removes an obsolete mock when known local dependencies use only <SourceKind>' -TestCases @(
        @{ SourceKind = 'HCL locals'; SourceFile = 'main.tf'; Source = 'locals {}' }
        @{ SourceKind = 'JSON locals'; SourceFile = 'locals.tf.json'; Source = '{"locals":{"region":"eastus"}}' }
        @{ SourceKind = 'JSON locals arrays'; SourceFile = 'locals.tf.json'; Source = '{"locals":[{"region":"eastus"}]}' }
    ) {
        param($SourceFile, $Source)
        $child = Join-Path $script:moduleDir 'modules' 'child'
        $null = New-Item -ItemType Directory -Path $child -Force
        $sourcePath = Join-Path $child $SourceFile
        Set-Content -LiteralPath $sourcePath -Encoding utf8NoBOM -Value $Source
        $sourceBytes = [System.IO.File]::ReadAllBytes($sourcePath)
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'main.tf') -Encoding utf8NoBOM `
            -Value "module `"child`" {`n  source = `"./modules/child`"`n}`n"
        $testDir = Join-Path $script:moduleDir 'tests' 'unit'
        $null = New-Item -ItemType Directory -Path $testDir -Force
        $testFile = Join-Path $testDir 'random.tftest.hcl'
        Set-Content -LiteralPath $testFile -Value 'mock_provider "random" {}' -Encoding utf8NoBOM

        InModuleScope Avm.Authoring -Parameters @{ Root = $script:moduleDir; Child = $child } {
            param($Root, $Child)
            Remove-AvmLegacyTelemetryTestMock -Root $Root -ModuleTargets @(
                [pscustomobject]@{ Path = $Root; Profiles = @('root') }
                [pscustomobject]@{ Path = $Child; Profiles = @('module') })
        }

        Get-Content -LiteralPath $testFile -Raw | Should -Not -Match 'mock_provider "random"'
        [System.IO.File]::ReadAllBytes($sourcePath) | Should -Be $sourceBytes
    }

    It 'preserves random mocks when a local child still uses the provider' {
        $child = Join-Path $script:moduleDir 'modules' 'child'
        $null = New-Item -ItemType Directory -Path $child -Force
        Set-Content -LiteralPath (Join-Path $child 'main.tf') -Encoding utf8NoBOM `
            -Value 'resource "random_string" "suffix" { length = 4 }'
        $testDir = Join-Path $script:moduleDir 'tests' 'unit'
        $null = New-Item -ItemType Directory -Path $testDir -Force
        $testFile = Join-Path $testDir 'random.tftest.hcl'
        Set-Content -LiteralPath $testFile -Value 'mock_provider "random" {}' -Encoding utf8NoBOM

        InModuleScope Avm.Authoring -Parameters @{ Root = $script:moduleDir; Child = $child } {
            param($Root, $Child)
            Remove-AvmLegacyTelemetryTestMock -Root $Root -ModuleTargets @(
                [pscustomobject]@{ Path = $Root; Profiles = @('root') }
                [pscustomobject]@{ Path = $Child; Profiles = @('module') })
        }

        Get-Content -LiteralPath $testFile -Raw | Should -Match 'mock_provider "random"'
    }

    It 'preserves random mocks when a unit test setup still uses the provider' -TestCases @(
        @{ SourceFile = 'main.tf'; Source = 'resource "random_string" "suffix" { length = 4 }' }
        @{ SourceFile = 'main.tf.json'; Source = '{"resource":{"random_string":{"suffix":{"length":4}}}}' }
    ) {
        param($SourceFile, $Source)
        $testDir = Join-Path $script:moduleDir 'tests' 'unit'
        $setup = Join-Path $testDir 'setup'
        $null = New-Item -ItemType Directory -Path $setup -Force
        Set-Content -LiteralPath (Join-Path $setup $SourceFile) -Encoding utf8NoBOM -Value $Source
        $testFile = Join-Path $testDir 'random.tftest.hcl'
        Set-Content -LiteralPath $testFile -Value 'mock_provider "random" {}' -Encoding utf8NoBOM

        InModuleScope Avm.Authoring -Parameters @{ Root = $script:moduleDir } {
            param($Root)
            Remove-AvmLegacyTelemetryTestMock -Root $Root -ModuleTargets @(
                [pscustomobject]@{ Path = $Root; Profiles = @('root') })
        }

        Get-Content -LiteralPath $testFile -Raw | Should -Match 'mock_provider "random"'
    }

    It 'removes an obsolete unit mock without touching example-owned random resources' {
        $example = Join-Path $script:moduleDir 'examples' 'default'
        $null = New-Item -ItemType Directory -Path $example -Force
        Set-Content -LiteralPath (Join-Path $example 'main.tf') -Encoding utf8NoBOM `
            -Value 'resource "random_integer" "region" { min = 1; max = 3 }'
        $testDir = Join-Path $script:moduleDir 'tests' 'unit'
        $null = New-Item -ItemType Directory -Path $testDir -Force
        $testFile = Join-Path $testDir 'random.tftest.hcl'
        Set-Content -LiteralPath $testFile -Value 'mock_provider "random" {}' -Encoding utf8NoBOM

        InModuleScope Avm.Authoring -Parameters @{ Root = $script:moduleDir; Example = $example } {
            param($Root, $Example)
            Remove-AvmLegacyTelemetryTestMock -Root $Root -ModuleTargets @(
                [pscustomobject]@{ Path = $Root; Profiles = @('root') }
                [pscustomobject]@{ Path = $Example; Profiles = @('example', 'provider-cleanup', 'common') })
        }

        Get-Content -LiteralPath $testFile -Raw | Should -Not -Match 'mock_provider "random"'
        Get-Content -LiteralPath (Join-Path $example 'main.tf') -Raw |
            Should -Match 'resource "random_integer"'
    }

    It 'checks random use in the selected example without including other examples' -TestCases @(
        @{ UsesRandom = $true }
        @{ UsesRandom = $false }
    ) {
        param($UsesRandom)
        $example = Join-Path $script:moduleDir 'examples' 'selected'
        $unselected = Join-Path $script:moduleDir 'examples' 'unselected'
        $unit = Join-Path $script:moduleDir 'tests' 'unit'
        $null = New-Item -ItemType Directory -Path $example, $unselected, $unit -Force
        $source = if ($UsesRandom) { 'resource "random_string" "suffix" { length = 4 }' } else { 'locals {}' }
        Set-Content -LiteralPath (Join-Path $example 'main.tf') -Encoding utf8NoBOM -Value $source
        Set-Content -LiteralPath (Join-Path $unselected 'main.tf') -Encoding utf8NoBOM `
            -Value 'resource "random_string" "suffix" { length = 4 }'
        $testFile = Join-Path $unit 'selected.tftest.hcl'
        Set-Content -LiteralPath $testFile -Encoding utf8NoBOM -Value @'
mock_provider "modtm" {}
mock_provider "random" {}
run "selected" {
  module {
    source = "./examples/selected"
  }
}
'@
        InModuleScope Avm.Authoring -Parameters @{
            Root = $script:moduleDir
            Example = $example
            Unselected = $unselected
            TestFile = $testFile
        } {
            param($Root, $Example, $Unselected, $TestFile)
            Remove-AvmLegacyTelemetryTestMock -Root $Root -ModuleTargets @(
                [pscustomobject]@{ Path = $Root; Profiles = @('root') }
                [pscustomobject]@{ Path = $Example; Profiles = @('example', 'provider-cleanup', 'common') }
                [pscustomobject]@{ Path = $Unselected; Profiles = @('example', 'provider-cleanup', 'common') }
            ) -UnitTestPlans @(
                [pscustomobject]@{ Path = $TestFile; TargetPaths = @($Example) }
            )
        }
        $updated = [System.IO.File]::ReadAllText($testFile)
        $updated | Should -Not -Match 'mock_provider "modtm"'
        $updated | Should -Match 'mock_provider "azapi"'
        $updated | Should -Match 'source = "\./examples/selected"'
        [regex]::IsMatch($updated, 'mock_provider "random"') | Should -Be $UsesRandom
    }

    It 'uses owner-wide random inspection for a selected wrapper calling its ancestor' -TestCases @(
        @{ UsesRandom = $true }
        @{ UsesRandom = $false }
    ) {
        param($UsesRandom)
        $wrapper = Join-Path $script:moduleDir 'tests' 'wrapper'
        $unit = Join-Path $script:moduleDir 'tests' 'unit'
        $null = New-Item -ItemType Directory -Path $wrapper, $unit -Force
        $source = if ($UsesRandom) { 'resource "random_string" "suffix" { length = 4 }' } else { 'locals {}' }
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'main.tf') -Encoding utf8NoBOM -Value $source
        Set-Content -LiteralPath (Join-Path $wrapper 'main.tf') -Encoding utf8NoBOM -Value @'
module "test" {
  source = "../../"
}
'@
        $testFile = Join-Path $unit 'wrapper.tftest.hcl'
        Set-Content -LiteralPath $testFile -Encoding utf8NoBOM -Value @'
mock_provider "modtm" {}
mock_provider "random" {}
run "wrapper" {
  module {
    source = "./tests/wrapper"
  }
}
'@
        InModuleScope Avm.Authoring -Parameters @{
            Root = $script:moduleDir
            Wrapper = $wrapper
            TestFile = $testFile
        } {
            param($Root, $Wrapper, $TestFile)
            Remove-AvmLegacyTelemetryTestMock -Root $Root -ModuleTargets @(
                [pscustomobject]@{ Path = $Root; Profiles = @('root') }
                [pscustomobject]@{ Path = $Wrapper; Profiles = @('module-call', 'variable-order', 'provider-cleanup', 'test') }
            ) -UnitTestPlans @(
                [pscustomobject]@{ Path = $TestFile; TargetPaths = @($Wrapper) }
            )
        }
        $updated = [System.IO.File]::ReadAllText($testFile)
        $updated | Should -Not -Match 'mock_provider "modtm"'
        [regex]::IsMatch($updated, 'mock_provider "random"') | Should -Be $UsesRandom
    }

    It 'includes only selected examples in <Provider> preflight without losing their owner dependencies' -TestCases @(
        @{ Provider = 'random'; ResourceType = 'random_string' }
        @{ Provider = 'time'; ResourceType = 'time_static' }
    ) {
        param($Provider, $ResourceType)
        $empty = Join-Path $script:moduleDir 'examples' 'empty'
        $used = Join-Path $script:moduleDir 'examples' 'used'
        $unit = Join-Path $script:moduleDir 'tests' 'unit'
        $null = New-Item -ItemType Directory -Path $empty, $used, $unit -Force
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'main.tf') -Value 'locals {}' -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $empty 'main.tf') -Encoding utf8NoBOM -Value @'
module "test" {
  source = "../.."
}
'@
        Set-Content -LiteralPath (Join-Path $used 'main.tf') -Encoding utf8NoBOM `
            -Value "resource `"$ResourceType`" `"proof`" {}"
        InModuleScope Avm.Authoring -Parameters @{
            Root = $script:moduleDir; Empty = $empty; Used = $used; Unit = $unit; Provider = $Provider
        } {
            param($Root, $Empty, $Used, $Unit, $Provider)
            $targets = @(
                [pscustomobject]@{ Path = $Root; Profiles = @('root', 'module') }
                [pscustomobject]@{ Path = $Empty; Profiles = @('example') }
                [pscustomobject]@{ Path = $Used; Profiles = @('example') }
            )
            $scope = [pscustomobject]@{
                Owner = $targets[0]
                File = [pscustomobject]@{ FullName = Join-Path $Unit 'preflight.tftest.hcl' }
            }
            $cache = @{}
            $parameters = @{
                Scope = $scope
                ModuleTargets = $targets
                Cache = $cache
                Provider = $Provider
                IncludeSelectedExamples = $true
            }
            Test-AvmTerraformScopedProviderInUse @parameters -TargetPaths @($Empty) | Should -BeFalse
            Test-AvmTerraformScopedProviderInUse @parameters -TargetPaths @($Used) | Should -BeTrue
            Test-AvmTerraformScopedProviderInUse @parameters -TargetPaths @($Empty) | Should -BeFalse
        }
    }

    It 'migrates a native-validated sibling target and checks its actual random use' -TestCases @(
        @{ UsesRandom = $true }
        @{ UsesRandom = $false }
    ) {
        param($UsesRandom)
        $owner = Join-Path $script:moduleDir 'modules' 'owner'
        $sibling = Join-Path $script:moduleDir 'modules' 'sibling'
        $unit = Join-Path $owner 'tests' 'unit'
        $null = New-Item -ItemType Directory -Path $unit, $sibling -Force
        Set-Content -LiteralPath (Join-Path $owner 'main.tf') -Encoding utf8NoBOM -Value 'locals {}'
        $source = if ($UsesRandom) { 'resource "random_string" "suffix" { length = 4 }' } else { 'locals {}' }
        Set-Content -LiteralPath (Join-Path $sibling 'main.tf') -Encoding utf8NoBOM -Value $source
        $testFile = Join-Path $unit 'sibling.tftest.hcl'
        Set-Content -LiteralPath $testFile -Encoding utf8NoBOM -Value @'
mock_provider "modtm" {}
mock_provider "random" {}
run "sibling" {
  module {
    source = "../sibling"
  }
}
'@
        InModuleScope Avm.Authoring -Parameters @{
            Root = $script:moduleDir
            Owner = $owner
            Sibling = $sibling
            TestFile = $testFile
        } {
            param($Root, $Owner, $Sibling, $TestFile)
            Remove-AvmLegacyTelemetryTestMock -Root $Root -ModuleTargets @(
                [pscustomobject]@{ Path = $Root; Profiles = @('root') }
                [pscustomobject]@{ Path = $Owner; Profiles = @('module') }
                [pscustomobject]@{ Path = $Sibling; Profiles = @('root', 'module') }
            ) -UnitTestPlans @(
                [pscustomobject]@{ Path = $TestFile; TargetPaths = @($Sibling) }
            )
        }
        $updated = [System.IO.File]::ReadAllText($testFile)
        $updated | Should -Not -Match 'mock_provider "modtm"'
        $updated | Should -Match 'mock_provider "azapi"'
        $updated | Should -Match 'source = "\.\./sibling"'
        [regex]::IsMatch($updated, 'mock_provider "random"') | Should -Be $UsesRandom
    }

    It 'requires manual review when an empty mock is attached to a test module' {
        $testDir = Join-Path $script:moduleDir 'tests' 'unit'
        $null = New-Item -ItemType Directory -Path $testDir -Force
        $testFile = Join-Path $testDir 'delegated.tftest.hcl'
        Set-Content -LiteralPath $testFile -Encoding utf8NoBOM -Value @'
mock_provider "random" {}
run "delegated" {
  module {
    source = "./setup"
  }
}
'@
        $before = [System.IO.File]::ReadAllBytes($testFile)

        {
            InModuleScope Avm.Authoring -Parameters @{ Root = $script:moduleDir } {
                param($Root)
                Remove-AvmLegacyTelemetryTestMock -Root $Root -ModuleTargets @(
                    [pscustomobject]@{ Path = $Root; Profiles = @('root') })
            }
        } | Should -Throw '*still uses a random mock or resource*'
        [System.IO.File]::ReadAllBytes($testFile) | Should -Be $before
    }

    It 'rejects a random provider mapping before removing its mock' {
        $testDir = Join-Path $script:moduleDir 'tests' 'unit'
        $null = New-Item -ItemType Directory -Path $testDir -Force
        $testFile = Join-Path $testDir 'mapped.tftest.hcl'
        Set-Content -LiteralPath $testFile -Encoding utf8NoBOM -Value @'
mock_provider "random" {}
run "mapped" {
  providers = {
    random = random
  }
}
'@
        $before = [System.IO.File]::ReadAllBytes($testFile)

        {
            InModuleScope Avm.Authoring -Parameters @{ Root = $script:moduleDir } {
                param($Root)
                Remove-AvmLegacyTelemetryTestMock -Root $Root -ModuleTargets @(
                    [pscustomobject]@{ Path = $Root; Profiles = @('root') })
            }
        } | Should -Throw '*still uses a random mock or resource*'
        [System.IO.File]::ReadAllBytes($testFile) | Should -Be $before
    }

    It 'rejects a custom random mock before rewriting another unit test' {
        $testDir = Join-Path $script:moduleDir 'tests' 'unit'
        $null = New-Item -ItemType Directory -Path $testDir -Force
        $standard = Join-Path $testDir 'standard.tftest.hcl'
        $custom = Join-Path $testDir 'custom.tftest.hcl'
        Set-Content -LiteralPath $standard -Encoding utf8NoBOM -Value 'mock_provider "random" {}'
        Set-Content -LiteralPath $custom -Encoding utf8NoBOM -Value @'
mock_provider "random" {
  override_resource {
    target = random_string.suffix
  }
}
'@
        $before = [System.IO.File]::ReadAllBytes($standard)

        {
            InModuleScope Avm.Authoring -Parameters @{ Root = $script:moduleDir } {
                param($Root)
                Remove-AvmLegacyTelemetryTestMock -Root $Root -ModuleTargets @(
                    [pscustomobject]@{ Path = $Root; Profiles = @('root') })
            }
        } | Should -Throw '*still uses a random mock or resource*'
        [System.IO.File]::ReadAllBytes($standard) | Should -Be $before
        Get-Content -LiteralPath $custom -Raw | Should -Match 'random_string\.suffix'
    }

    It 'rejects unaccounted retired identifier references even when random remains: <Reference>' -TestCases @(
        @{ Reference = 'random_uuid.telemetry[0].result' }
        @{ Reference = 'one(random_uuid.telemetry).result' }
        @{ Reference = 'random_uuid /* keep */ . /* keep */ telemetry[0].result' }
        @{ Reference = 'length(random_uuid.telemetry) == 0' }
        @{ Reference = '"random_uuid.telemetry"' }
    ) {
        param($Reference)
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'main.tf') -Encoding utf8NoBOM `
            -Value 'resource "random_string" "authored" { length = 4 }'
        $testDir = Join-Path $script:moduleDir 'tests' 'unit'
        $null = New-Item -ItemType Directory -Path $testDir -Force
        $standard = Join-Path $testDir 'a-standard.tftest.hcl'
        $custom = Join-Path $testDir 'z-custom.tftest.hcl'
        Set-Content -LiteralPath $standard -Encoding utf8NoBOM -Value 'mock_provider "modtm" {}'
        $source = "mock_provider `"random`" {}`nrun `"authored`" {`n  assert {`n    condition = $Reference`n  }`n}`n"
        [System.IO.File]::WriteAllText($custom, $source, [System.Text.UTF8Encoding]::new($false))
        $before = [System.IO.File]::ReadAllBytes($standard)
        {
            InModuleScope Avm.Authoring -Parameters @{ Root = $script:moduleDir } {
                param($Root)
                Remove-AvmLegacyTelemetryTestMock -Root $Root -ModuleTargets @(
                    [pscustomobject]@{ Path = $Root; Profiles = @('root') })
            }
        } | Should -Throw '*still references retired random_uuid.telemetry*'
        [System.IO.File]::ReadAllBytes($standard) | Should -Be $before
        [System.IO.File]::ReadAllText($custom) | Should -BeExactly $source
    }

    It 'retains validated count assertions for the native rewrite while removing the unused random mock' {
        $unit = Join-Path $script:moduleDir 'tests' 'unit'
        $null = New-Item -ItemType Directory -Path $unit -Force
        $testFile = Join-Path $unit 'counts.tftest.hcl'
        Set-Content -LiteralPath $testFile -Encoding utf8NoBOM -Value @'
mock_provider "random" {}
run "disabled" {
  assert {
    condition     = length(random_uuid.telemetry) == 0
    error_message = "Preserve this assertion."
  }
}
'@
        InModuleScope Avm.Authoring -Parameters @{ Root = $script:moduleDir; TestFile = $testFile } {
            param($Root, $TestFile)
            Remove-AvmLegacyTelemetryTestMock -Root $Root -ModuleTargets @(
                [pscustomobject]@{ Path = $Root; Profiles = @('root') }
            ) -UnitTestPlans @(
                [pscustomobject]@{
                    Path = $TestFile
                    TargetPaths = @($Root)
                    MockMigrationValidated = $true
                    AddDefaultAzapiMock = $false
                    TelemetryCountMigration = [pscustomobject]@{ ReferenceCount = 1 }
                    RetiredProviderReferences = @{ modtm = 0; random = 1 }
                }
            )
        }
        $content = [System.IO.File]::ReadAllText($testFile)
        $content | Should -Not -Match 'mock_provider "random"'
        $content | Should -Match 'length\(random_uuid\.telemetry\) == 0'
        $content | Should -Match 'Preserve this assertion\.'
    }

    It 'rejects custom modtm mocks before changing another test file' {
        $testDir = Join-Path $script:moduleDir 'tests' 'unit'
        $null = New-Item -ItemType Directory -Path $testDir -Force
        $standard = Join-Path $testDir 'standard.tftest.hcl'
        $custom = Join-Path $testDir 'custom.tftest.hcl'
        Set-Content -LiteralPath $standard -Encoding utf8NoBOM -Value 'mock_provider "modtm" {}'
        Set-Content -LiteralPath $custom -Encoding utf8NoBOM -Value @'
mock_provider "modtm" {
  override_resource {
    target = modtm_telemetry.telemetry
  }
}
'@
        $before = Get-Content -LiteralPath $standard -Raw

        {
            InModuleScope 'Avm.Authoring' -Parameters @{ Root = $script:moduleDir } {
                param($Root)
                Remove-AvmLegacyTelemetryTestMock -Root $Root -ModuleTargets @(
                    [pscustomobject]@{
                        Path = $Root
                        Profiles = @('root', 'module', 'common')
                    })
            }
        } | Should -Throw '*non-empty modtm mock*'
        Get-Content -LiteralPath $standard -Raw | Should -BeExactly $before
        Get-Content -LiteralPath $custom -Raw | Should -Match 'modtm_telemetry\.telemetry'
    }

    It 'restores rewritten test files after a drift check' {
        $testDir = Join-Path $script:moduleDir 'tests' 'unit'
        $null = New-Item -ItemType Directory -Path $testDir -Force
        $testFile = Join-Path $testDir 'telemetry.tftest.hcl'
        Set-Content -LiteralPath $testFile -Encoding utf8NoBOM -Value @'
mock_provider "modtm" {
}
mock_provider "random" {}
run "telemetry" {
  assert {
    condition     = can(modtm_telemetry.telemetry)
    error_message = "Telemetry must be created."
  }
}
'@
        $before = [System.IO.File]::ReadAllBytes($testFile)

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $script:context } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{ Name = $Name; Version = 'test'; Source = 'cache'; Path = "/fake/$Name" }
            }
            Mock Resolve-AvmMapotfConfigDir { "/fake/$ProfileName" }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Invoke-AvmTerraformTransform -Context $C -CheckDrift
        }

        $result.Status | Should -Be 'fail'
        $result.Changed | Should -Contain ([System.IO.Path]::Combine('tests', 'unit', 'telemetry.tftest.hcl'))
        [System.IO.File]::ReadAllBytes($testFile) | Should -Be $before
    }

    It 'flags every changed file as a drift Issue under -CheckDrift' {
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'mapotf'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/mapotf'
                }
            }
            Mock Resolve-AvmMapotfConfigDir { '/fake/configs' }
            Mock Invoke-AvmProcess {
                if ($ArgumentList[0] -eq 'transform') {
                    $i = [array]::IndexOf([object[]]$ArgumentList, '--tf-dir')
                    $tfDir = $ArgumentList[$i + 1]
                    Add-Content -LiteralPath (Join-Path $tfDir 'variables.tf') -Value 'variable "z" {}'
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformTransform -Context $C -CheckDrift
        }
        $result.Status             | Should -Be 'fail'
        @($result.Changed).Count   | Should -Be 1
        @($result.Issues).Count    | Should -Be 1
        $result.Issues[0].File     | Should -Be 'variables.tf'
        $result.Issues[0].Severity | Should -Be 'error'
        $result.Issues[0].Code     | Should -Be 'avm.tf.mapotf-drift'
    }

    It 'reports pass under -CheckDrift when mapotf changes nothing' {
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'mapotf'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/mapotf'
                }
            }
            Mock Resolve-AvmMapotfConfigDir { '/fake/configs' }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Invoke-AvmTerraformTransform -Context $C -CheckDrift
        }
        $result.Status          | Should -Be 'pass'
        @($result.Issues).Count | Should -Be 0
    }

    It 'leaves modified .tf files byte-identical after a drift-mode run' {
        $ctx = $script:context
        $variables = Join-Path $script:moduleDir 'variables.tf'
        $originalBytes = [System.IO.File]::ReadAllBytes($variables)

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'mapotf'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/mapotf'
                }
            }
            Mock Resolve-AvmMapotfConfigDir { '/fake/configs' }
            Mock Invoke-AvmProcess {
                if ($ArgumentList -contains 'transform') {
                    $i = [array]::IndexOf([object[]]$ArgumentList, '--tf-dir')
                    $tfDir = $ArgumentList[$i + 1]
                    Add-Content -LiteralPath (Join-Path $tfDir 'variables.tf') -Value 'variable "z" {}'
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformTransform -Context $C -CheckDrift
        }

        $result.Status | Should -Be 'fail'
        [System.IO.File]::ReadAllBytes($variables) | Should -Be $originalBytes
    }

    It 'removes a .tf file that mapotf created during a drift-mode run' {
        $ctx = $script:context
        $created = Join-Path $script:moduleDir 'generated.tf'

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'mapotf'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/mapotf'
                }
            }
            Mock Resolve-AvmMapotfConfigDir { '/fake/configs' }
            Mock Invoke-AvmProcess {
                if ($ArgumentList -contains 'transform') {
                    $i = [array]::IndexOf([object[]]$ArgumentList, '--tf-dir')
                    $tfDir = $ArgumentList[$i + 1]
                    Set-Content -LiteralPath (Join-Path $tfDir 'generated.tf') -Value 'output "g" {}' -Encoding utf8
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformTransform -Context $C -CheckDrift
        }

        $result.Status | Should -Be 'fail'
        Test-Path -LiteralPath $created | Should -BeFalse
    }

    It 'recreates a .tf file that mapotf deleted during a drift-mode run' {
        $ctx = $script:context
        $variables = Join-Path $script:moduleDir 'variables.tf'
        $originalBytes = [System.IO.File]::ReadAllBytes($variables)

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'mapotf'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/mapotf'
                }
            }
            Mock Resolve-AvmMapotfConfigDir { '/fake/configs' }
            Mock Invoke-AvmProcess {
                if ($ArgumentList -contains 'transform') {
                    $i = [array]::IndexOf([object[]]$ArgumentList, '--tf-dir')
                    $tfDir = $ArgumentList[$i + 1]
                    Remove-Item -LiteralPath (Join-Path $tfDir 'variables.tf') -Force -ErrorAction SilentlyContinue
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformTransform -Context $C -CheckDrift
        }

        $result.Status | Should -Be 'fail'
        Test-Path -LiteralPath $variables | Should -BeTrue
        [System.IO.File]::ReadAllBytes($variables) | Should -Be $originalBytes
    }

    It 'restores an example and its <Name> variables.tf when a drift transform fails' -TestCases @(
        @{ Name = 'new'; Existing = $false }
        @{ Name = 'existing'; Existing = $true }
    ) {
        param($Name, $Existing)

        $ctx = $script:context
        $example = Join-Path $ctx.Root 'examples' 'default'
        $null = New-Item -ItemType Directory -Path $example -Force
        $main = Join-Path $example 'main.tf'
        $variables = Join-Path $example 'variables.tf'
        Set-Content -LiteralPath $main -Value 'module "example" { source = "../../" }' -Encoding utf8NoBOM
        if ($Existing) {
            Set-Content -LiteralPath $variables -Value 'variable "enable_telemetry" { default = true }' -Encoding utf8NoBOM
        }
        $before = @{}
        foreach ($file in Get-ChildItem -LiteralPath $ctx.Root -Recurse -Filter '*.tf' -File) {
            $before[$file.FullName] = (Get-FileHash -LiteralPath $file.FullName).Hash
        }

        {
            InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx; Example = $example } {
                param($C, $Example)
                Mock Resolve-AvmTool {
                    [pscustomobject]@{
                        Name = $Name; Version = 'test'; Source = 'cache'; Path = "/fake/$Name"
                    }
                }
                Mock Resolve-AvmMapotfConfigDir { "/fake/$ProfileName" }
                Mock Invoke-AvmProcess {
                    if ($ArgumentList[0] -eq 'transform' -and $WorkingDirectory -eq $Example) {
                        Set-Content -LiteralPath (Join-Path $Example 'variables.tf') `
                            -Value 'variable "enable_telemetry" { default = false }' -Encoding utf8NoBOM
                        Add-Content -LiteralPath (Join-Path $Example 'main.tf') -Value '# transformed'
                        return [pscustomobject]@{
                            ExitCode = 1
                            StdOut = ''
                            StdErr = 'example transform failed after writing variables.tf'
                        }
                    }
                    [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
                }
                Invoke-AvmTerraformTransform -Context $C -CheckDrift
            }
        } | Should -Throw '*example transform failed after writing variables.tf*'

        $restored = @(Get-ChildItem -LiteralPath $ctx.Root -Recurse -Filter '*.tf' -File)
        $restored | Should -HaveCount $before.Count
        foreach ($file in $restored) {
            (Get-FileHash -LiteralPath $file.FullName).Hash | Should -BeExactly $before[$file.FullName]
        }
        Test-Path -LiteralPath $variables | Should -Be $Existing
    }

    It 'still rewrites .tf files when drift mode is off' {
        $ctx = $script:context
        $variables = Join-Path $script:moduleDir 'variables.tf'
        $originalBytes = [System.IO.File]::ReadAllBytes($variables)

        $null = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'mapotf'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/mapotf'
                }
            }
            Mock Resolve-AvmMapotfConfigDir { '/fake/configs' }
            Mock Invoke-AvmProcess {
                if ($ArgumentList -contains 'transform') {
                    $i = [array]::IndexOf([object[]]$ArgumentList, '--tf-dir')
                    $tfDir = $ArgumentList[$i + 1]
                    Add-Content -LiteralPath (Join-Path $tfDir 'variables.tf') -Value 'variable "z" {}'
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformTransform -Context $C
        }

        [System.IO.File]::ReadAllBytes($variables) | Should -Not -Be $originalBytes
    }

    It 'runs the transform with network retry and no local retry loop' {
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'mapotf'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/mapotf'
                }
            }
            Mock Resolve-AvmMapotfConfigDir { '/fake/configs' }
            Mock Start-Sleep
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Invoke-AvmTerraformTransform -Context $C
        }

        $result.Status | Should -Be 'pass'
        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmProcess -Exactly 4 -ParameterFilter {
                $ArgumentList[0] -eq 'transform' -and $RetryNetworkFailure -and $IgnoreExitCode
            }
            Should -Invoke Start-Sleep -Exactly 0
        }
    }
    It 'throws AvmProcessException when mapotf transform exits non-zero' {
        $ctx = $script:context
        $err = $null
        try {
            InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
                param($C)
                Mock Resolve-AvmTool {
                    [pscustomobject]@{
                        Name = 'mapotf'; Version = 'test'; Platform = 'linux-amd64'
                        Source = 'cache'; Path = '/fake/mapotf'
                    }
                }

                Mock Resolve-AvmMapotfConfigDir { '/fake/configs' }
                Mock Start-Sleep
                Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 2; StdOut = ''; StdErr = 'boom' } }
                Invoke-AvmTerraformTransform -Context $C
            }
        }
        catch {
            $err = $_.Exception
        }
        $err                | Should -Not -BeNullOrEmpty
        $err.GetType().Name | Should -Be 'AvmProcessException'
        $err.Message        | Should -Match 'transform'
        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -eq 'transform'
            }
            Should -Invoke Start-Sleep -Exactly 0
        }
    }

    It 'throws AvmProcessException when a scoped target transform exits non-zero' {
        $ctx = $script:context
        $err = $null
        try {
            InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
                param($C)
                Mock Resolve-AvmTool {
                    [pscustomobject]@{
                        Name = 'mapotf'; Version = 'test'; Platform = 'linux-amd64'
                        Source = 'cache'; Path = '/fake/mapotf'
                    }
                }
                Mock Resolve-AvmMapotfConfigDir { "/fake/$ProfileName" }
                Mock Get-AvmTerraformTransformTarget {
                    @(
                        [pscustomobject]@{ Path = $C.Root; Scope = 'root'; Profiles = @('root', 'module', 'common') }
                        [pscustomobject]@{ Path = '/fake/module'; Scope = 'module'; Profiles = @('module', 'common') }
                    )
                }
                Mock Invoke-AvmProcess {
                    $tfDirIndex = [array]::IndexOf([object[]]$ArgumentList, '--tf-dir')
                    if ($ArgumentList[0] -eq 'transform' -and $ArgumentList[$tfDirIndex + 1] -eq '/fake/module') {
                        return [pscustomobject]@{ ExitCode = 4; StdOut = ''; StdErr = 'module transform failed' }
                    }
                    [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
                }
                Invoke-AvmTerraformTransform -Context $C
            }
        }
        catch {
            $err = $_.Exception
        }

        $err                | Should -Not -BeNullOrEmpty
        $err.GetType().Name | Should -Be 'AvmProcessException'
        $err.Message        | Should -Match 'module target'
        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $tfDirIndex = [array]::IndexOf([object[]]$ArgumentList, '--tf-dir')
                $ArgumentList[0] -eq 'transform' -and $ArgumentList[$tfDirIndex + 1] -eq '/fake/module'
            }
            Should -Invoke Invoke-AvmProcess -Exactly 0 -ParameterFilter {
                $ArgumentList[0] -eq 'clean-backup'
            }
        }
    }

    It 'throws AvmProcessException when mapotf clean-backup exits non-zero' {
        $ctx = $script:context
        $err = $null
        try {
            InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
                param($C)
                Mock Resolve-AvmTool {
                    [pscustomobject]@{
                        Name = 'mapotf'; Version = 'test'; Platform = 'linux-amd64'
                        Source = 'cache'; Path = '/fake/mapotf'
                    }
                }
                Mock Resolve-AvmMapotfConfigDir { '/fake/configs' }
                Mock Invoke-AvmProcess {
                    if ($ArgumentList[0] -eq 'clean-backup') {
                        return [pscustomobject]@{ ExitCode = 3; StdOut = ''; StdErr = 'cleanup failed' }
                    }
                    [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
                }
                Invoke-AvmTerraformTransform -Context $C
            }
        }
        catch {
            $err = $_.Exception
        }
        $err                | Should -Not -BeNullOrEmpty
        $err.GetType().Name | Should -Be 'AvmProcessException'
        $err.Message        | Should -Match 'clean-backup'
    }

    It 'propagates AvmToolException when the mapotf binary is unavailable' {
        $ctx = $script:context
        $err = $null
        try {
            InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
                param($C)
                Mock Resolve-AvmTool { throw [AvmToolException]::new('mapotf not installed') }
                Invoke-AvmTerraformTransform -Context $C
            }
        }
        catch {
            $err = $_.Exception
        }
        $err                | Should -Not -BeNullOrEmpty
        $err.GetType().Name | Should -Be 'AvmToolException'
    }

    It 'propagates AvmConfigurationException when the config bundle cannot be resolved' {
        $ctx = $script:context
        $err = $null
        try {
            InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
                param($C)
                Mock Resolve-AvmTool {
                    [pscustomobject]@{
                        Name = 'mapotf'; Version = 'test'; Platform = 'linux-amd64'
                        Source = 'cache'; Path = '/fake/mapotf'
                    }
                }
                Mock Resolve-AvmMapotfConfigDir { throw [AvmConfigurationException]::new('no configs') }
                Invoke-AvmTerraformTransform -Context $C
            }
        }
        catch {
            $err = $_.Exception
        }
        $err                | Should -Not -BeNullOrEmpty
        $err.GetType().Name | Should -Be 'AvmConfigurationException'
    }

    It 'returns a skipped envelope and runs mapotf zero times under -WhatIf' {
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'mapotf'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/mapotf'
                }
            }
            Mock Resolve-AvmMapotfConfigDir { '/fake/configs' }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Invoke-AvmTerraformTransform -Context $C -WhatIf
        }
        $result.Status         | Should -Be 'skipped'
        $result.FilesProcessed | Should -Be 2

        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmProcess -Exactly 0
        }
    }
}

Describe 'Get-AvmTerraformLocationInspection' -Tag Component {
    It 'returns an absent input without running a transform' {
        InModuleScope 'Avm.Authoring' -Parameters @{ Root = $TestDrive } {
            param($Root)
            Mock Invoke-AvmProcess { [pscustomobject]@{ StdOut = '{}' } }
            $options = [pscustomobject]@{
                ToolPath = '/fake/mapotf'
                ProfileDirs = @{ 'location-inspect' = '/fake/location-inspect' }
                EnvVars = @{}
            }

            Get-AvmTerraformLocationInspection -Path $Root -Options $options | Should -BeNullOrEmpty

            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -eq 'debug' -and
                $ArgumentList -contains '/fake/location-inspect' -and
                $ArgumentList -contains 'data.variable.location.result'
            }
        }
    }

    It 'rejects incomplete native inspection <Json>' -TestCases @(
        @{ Json = 'not-json' }
        @{ Json = '[]' }
        @{ Json = '{"another":{}}' }
        @{ Json = '{"location":{}}' }
    ) {
        param($Json)
        InModuleScope 'Avm.Authoring' -Parameters @{ Root = $TestDrive; Json = $Json } {
            param($Root, $Json)
            Mock Invoke-AvmProcess { [pscustomobject]@{ StdOut = $Json } }
            $options = [pscustomobject]@{
                ToolPath = '/fake/mapotf'
                ProfileDirs = @{ 'location-inspect' = '/fake/location-inspect' }
                EnvVars = @{}
            }

            { Get-AvmTerraformLocationInspection -Path $Root -Options $options } |
                Should -Throw -ExceptionType ([AvmConfigurationException])
        }
    }
}

Describe 'Set-AvmRequiredLocationLintDirective' -Tag Component {
    BeforeEach {
        $script:locationRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:locationRoot
        $script:locationFile = Join-Path $script:locationRoot 'variables.tf'
        $script:locationSource = @'
# Preserve this text.

variable "location" {
  type        = string
  description = "The Azure region for this module's resources or telemetry deployment."
  nullable    = false
}

variable "unrelated" {
  type = string
}
'@
        $script:locationDeclaration = @{
            type = 'string'
            description = "The Azure region for this module's resources or telemetry deployment."
            nullable = $false
            mptf = @{
                block_address = 'variable.location'
                range = @{ file_name = 'variables.tf'; start_line = 3 }
            }
        }
    }

    It 'annotates only the native source range and preserves <Ending> line endings' -TestCases @(
        @{ Ending = 'LF'; Separator = "`n" }
        @{ Ending = 'CRLF'; Separator = "`r`n" }
    ) {
        param($Ending, $Separator)
        $source = ($script:locationSource -replace '\r?\n', $Separator)
        [IO.File]::WriteAllText($script:locationFile, $source, [Text.UTF8Encoding]::new($false))
        InModuleScope 'Avm.Authoring' -Parameters @{
            Root = $script:locationRoot; Declaration = $script:locationDeclaration; Source = $source
        } {
            param($Root, $Declaration, $Source)
            Mock Get-AvmTerraformLocationInspection { $Declaration }
            $target = [pscustomobject]@{ Path = $Root }
            Set-AvmRequiredLocationLintDirective -Targets @($target) -Options @{} -WhatIf
            [IO.File]::ReadAllText((Join-Path $Root 'variables.tf')) | Should -BeExactly $Source
            Set-AvmRequiredLocationLintDirective -Targets @($target) -Options @{}
        }
        $expected = $source.Replace('variable "location" {',
            "# tflint-ignore: terraform_unused_declarations${Separator}variable `"location`" {")
        [IO.File]::ReadAllText($script:locationFile) | Should -BeExactly $expected
    }

    It 'preserves a non-canonical generated declaration' {
        Set-Content -LiteralPath $script:locationFile -Value $script:locationSource -Encoding utf8NoBOM
        $before = Get-Content -LiteralPath $script:locationFile -Raw
        $script:locationDeclaration.default = 'westus2'
        InModuleScope 'Avm.Authoring' -Parameters @{
            Root = $script:locationRoot; Declaration = $script:locationDeclaration
        } {
            param($Root, $Declaration)
            Mock Get-AvmTerraformLocationInspection { $Declaration }
            Set-AvmRequiredLocationLintDirective -Targets @([pscustomobject]@{ Path = $Root }) -Options @{}
        }
        Get-Content -LiteralPath $script:locationFile -Raw | Should -BeExactly $before
    }

    It 'rejects a stale source range without changing the file' {
        Set-Content -LiteralPath $script:locationFile -Value $script:locationSource -Encoding utf8NoBOM
        $before = Get-Content -LiteralPath $script:locationFile -Raw
        $script:locationDeclaration.mptf.range.start_line = 1
        InModuleScope 'Avm.Authoring' -Parameters @{
            Root = $script:locationRoot; Declaration = $script:locationDeclaration
        } {
            param($Root, $Declaration)
            Mock Get-AvmTerraformLocationInspection { $Declaration }
            { Set-AvmRequiredLocationLintDirective -Targets @([pscustomobject]@{ Path = $Root }) -Options @{} } |
                Should -Throw -ExceptionType ([AvmConfigurationException])
        }
        Get-Content -LiteralPath $script:locationFile -Raw | Should -BeExactly $before
    }
}

Describe 'Get-AvmProviderContractLintInspection' -Tag Component {
    It 'inspects past owned directives without modifying source and cleans its stage: failure=<Failure>' -ForEach @(
        @{ Failure = $false }
        @{ Failure = $true }
    ) {
        $root = Join-Path $TestDrive 'source'
        $scope = Join-Path $root 'examples' 'default'
        $null = New-Item -ItemType Directory -Path $scope -Force
        $source = @(
            'terraform {'
            '  required_providers {'
            '    # tflint-ignore: terraform_unused_required_providers'
            '    modtm = { source = "Azure/modtm" }'
            '  }'
            '}'
            '# tflint-ignore: terraform_unused_declarations'
            'locals { authored = true }'
        ) -join "`r`n"
        $path = Join-Path $scope 'main.tf'
        [IO.File]::WriteAllText($path, $source, [Text.UTF8Encoding]::new($false))
        InModuleScope Avm.Authoring -Parameters @{ Root = $root; Scope = $scope; Source = $source; Failure = $Failure } {
            param($Root, $Scope, $Source, $Failure)
            Mock Resolve-AvmTool { [pscustomobject]@{ Path = 'tflint' } }
            Mock Invoke-AvmProcess {
                $config = $ArgumentList[[array]::IndexOf($ArgumentList, '--config') + 1]
                $script:providerInspectionStage = [IO.Path]::GetDirectoryName($config)
                $WorkingDirectory | Should -Not -BeExactly $Scope
                [IO.File]::ReadAllText((Join-Path $WorkingDirectory 'main.tf')) | Should -BeExactly (
                    $Source.Replace('# tflint-ignore: terraform_unused_required_providers',
                        ' ' * '# tflint-ignore: terraform_unused_required_providers'.Length))
                $ArgumentList | Should -Contain '--only=terraform_unused_required_providers'
                if ($Failure) { throw [AvmProcessException]::new('native inspection failed') }
                [pscustomobject]@{ StdOut = '{"issues":[],"errors":[]}' }
            }
            if ($Failure) {
                { Get-AvmProviderContractLintInspection -Path $Scope -Root $Root -EnvVars @{} } |
                    Should -Throw '*native inspection failed*'
            }
            else {
                (Get-AvmProviderContractLintInspection -Path $Scope -Root $Root -EnvVars @{}).issues.Count | Should -Be 0
            }
            Test-Path -LiteralPath $script:providerInspectionStage | Should -BeFalse
        }
        [IO.File]::ReadAllText($path) | Should -BeExactly $source
    }
}

Describe 'Set-AvmProviderContractLintDirective' -Tag Component {
    BeforeEach {
        $script:sourceLintRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:sourceLintRoot
        $script:sourceLintFile = Join-Path $script:sourceLintRoot 'terraform.tf'
        $script:sourceLintContent = @'
terraform {
  required_providers {
    modtm = {
      source  = "Azure/modtm" # keep the source
      version = "= 0.3.5"
    }
    random = {
      source = "hashicorp/random"
    }
  }
}
'@
        $script:sourceLintInspection = @{
            errors = @()
            issues = @(
                @{
                    rule = @{ name = 'terraform_unused_required_providers' }
                    message = "provider 'modtm' is declared in required_providers but not used by the module"
                    range = @{ filename = 'terraform.tf'; start = @{ line = 3; column = 5 } }
                }
                @{
                    rule = @{ name = 'terraform_unused_required_providers' }
                    message = "provider 'random' is declared in required_providers but not used by the module"
                    range = @{ filename = 'terraform.tf'; start = @{ line = 7; column = 5 } }
                }
            )
        }
        InModuleScope Avm.Authoring -Parameters @{ Root = $script:sourceLintRoot } {
            param($Root)
            $script:contractOptions = [pscustomobject]@{
                ToolPath = 'mapotf'; ProfileDirs = @{ 'provider-contract' = 'contract' }; EnvVars = @{}
            }
            $script:contractSources = @{ $Root = @('registry.terraform.io/azure/modtm') }
            $script:contractBindings = @{ $Root = @('modtm') }
        }
    }

    It 'annotates only the proven native ModTM range with <Ending> line endings' -TestCases @(
        @{ Ending = 'LF'; Separator = "`n" }
        @{ Ending = 'CRLF'; Separator = "`r`n" }
    ) {
        param($Separator)
        $source = $script:sourceLintContent.Replace("`r`n", "`n").Replace("`n", $Separator)
        [IO.File]::WriteAllText($script:sourceLintFile, $source, [Text.UTF8Encoding]::new($false))
        InModuleScope Avm.Authoring -Parameters @{
            Root = $script:sourceLintRoot; Inspection = $script:sourceLintInspection; Source = $source
        } {
            param($Root, $Inspection, $Source)
            Mock Resolve-AvmTool { [pscustomobject]@{ Path = 'tflint' } }
            Mock Invoke-AvmProcess {
                [pscustomobject]@{ StdOut = if ($FilePath -ceq 'mapotf') { '["modtm"]' } else { $Inspection | ConvertTo-Json -Depth 10 -Compress } }
            }
            Set-AvmProviderContractLintDirective -ProviderSources $script:contractSources -ProviderBindings $script:contractBindings `
                -Options $script:contractOptions -WhatIf
            [IO.File]::ReadAllText((Join-Path $Root 'terraform.tf')) | Should -BeExactly $Source
            Set-AvmProviderContractLintDirective -ProviderSources $script:contractSources -ProviderBindings $script:contractBindings `
                -Options $script:contractOptions
        }
        $expected = $source.Replace('    modtm = {',
            "    # tflint-ignore: terraform_unused_required_providers${Separator}    modtm = {")
        [IO.File]::ReadAllText($script:sourceLintFile) | Should -BeExactly $expected
        InModuleScope Avm.Authoring -Parameters @{ Root = $script:sourceLintRoot } {
            param($Root)
            Mock Resolve-AvmTool { [pscustomobject]@{ Path = 'tflint' } }
            Mock Invoke-AvmProcess {
                [pscustomobject]@{ StdOut = if ($FilePath -ceq 'mapotf') { '["modtm"]' } else { '{"issues":[],"errors":[]}' } }
            }
            Set-AvmProviderContractLintDirective -ProviderSources $script:contractSources -ProviderBindings $script:contractBindings `
                -Options $script:contractOptions
        }
        [IO.File]::ReadAllText($script:sourceLintFile) | Should -BeExactly $expected
    }

    It 'annotates multiple proven declarations without shifting their native ranges' {
        [IO.File]::WriteAllText($script:sourceLintFile, $script:sourceLintContent, [Text.UTF8Encoding]::new($false))
        InModuleScope Avm.Authoring -Parameters @{ Inspection = $script:sourceLintInspection } {
            param($Inspection)
            Mock Resolve-AvmTool { [pscustomobject]@{ Path = 'tflint' } }
            Mock Invoke-AvmProcess {
                [pscustomobject]@{
                    StdOut = if ($FilePath -ceq 'mapotf') { '["modtm","random"]' }
                    else { $Inspection | ConvertTo-Json -Depth 10 -Compress }
                }
            }
            Set-AvmProviderContractLintDirective -ProviderSources $script:contractSources -ProviderBindings $script:contractBindings `
                -Options $script:contractOptions
        }
        $expected = $script:sourceLintContent.Replace('    modtm = {',
            "    # tflint-ignore: terraform_unused_required_providers`n    modtm = {").Replace('    random = {',
            "    # tflint-ignore: terraform_unused_required_providers`n    random = {")
        [IO.File]::ReadAllText($script:sourceLintFile).Replace("`r`n", "`n") |
            Should -BeExactly $expected.Replace("`r`n", "`n")
    }

    It 'leaves unused-provider warnings active without native contract proof' {
        [IO.File]::WriteAllText($script:sourceLintFile, $script:sourceLintContent, [Text.UTF8Encoding]::new($false))
        InModuleScope Avm.Authoring {
            Mock Resolve-AvmTool { [pscustomobject]@{ Path = 'tflint' } }
            Mock Invoke-AvmProcess { [pscustomobject]@{ StdOut = '[]' } }
            Set-AvmProviderContractLintDirective -ProviderSources $script:contractSources -ProviderBindings $script:contractBindings `
                -Options $script:contractOptions
            Should -Invoke Invoke-AvmProcess -Exactly 0 -ParameterFilter { $FilePath -ceq 'tflint' }
        }
        [IO.File]::ReadAllText($script:sourceLintFile) | Should -BeExactly $script:sourceLintContent
    }

    It 'rejects invalid native contract names: <Json>' -TestCases @(
        @{ Json = 'not-json' }
        @{ Json = '{}' }
        @{ Json = '[""]' }
        @{ Json = '[null]' }
    ) {
        param($Json)
        [IO.File]::WriteAllText($script:sourceLintFile, $script:sourceLintContent, [Text.UTF8Encoding]::new($false))
        InModuleScope Avm.Authoring -Parameters @{ Json = $Json } {
            param($Json)
            Mock Resolve-AvmTool { [pscustomobject]@{ Path = 'tflint' } }
            Mock Invoke-AvmProcess { [pscustomobject]@{ StdOut = $Json } }
            { Set-AvmProviderContractLintDirective -ProviderSources $script:contractSources -ProviderBindings $script:contractBindings `
                    -Options $script:contractOptions } | Should -Throw -ExceptionType ([AvmConfigurationException])
        }
        [IO.File]::ReadAllText($script:sourceLintFile) | Should -BeExactly $script:sourceLintContent
    }

    It 'rejects invalid native inspection <Json> without changing source' -TestCases @(
        @{ Json = 'not-json' }
        @{ Json = '[]' }
        @{ Json = '{"issues":[]}' }
        @{ Json = '{"issues":[],"errors":[{}]}' }
        @{ Json = '{"issues":[{}],"errors":[]}' }
    ) {
        param($Json)
        [IO.File]::WriteAllText($script:sourceLintFile, $script:sourceLintContent)
        InModuleScope Avm.Authoring -Parameters @{ Root = $script:sourceLintRoot; Json = $Json } {
            param($Root, $Json)
            Mock Resolve-AvmTool { [pscustomobject]@{ Path = 'tflint' } }
            Mock Invoke-AvmProcess {
                [pscustomobject]@{ StdOut = if ($FilePath -ceq 'mapotf') { '["modtm"]' } else { $Json } }
            }
            { Set-AvmProviderContractLintDirective -ProviderSources $script:contractSources -ProviderBindings $script:contractBindings `
                    -Options $script:contractOptions } |
                Should -Throw -ExceptionType ([AvmConfigurationException])
        }
        [IO.File]::ReadAllText($script:sourceLintFile) | Should -BeExactly $script:sourceLintContent
    }

    It 'rejects unsafe native source ranges: <Name>' -TestCases @(
        @{ Name = 'outside scope'; File = '../outside.tf'; Line = 3; Column = 5 }
        @{ Name = 'JSON source'; File = 'terraform.tf.json'; Line = 3; Column = 5 }
        @{ Name = 'missing line'; File = 'terraform.tf'; Line = 0; Column = 5 }
        @{ Name = 'past EOF'; File = 'terraform.tf'; Line = 99; Column = 5 }
        @{ Name = 'wrong declaration'; File = 'terraform.tf'; Line = 7; Column = 5 }
        @{ Name = 'wrong column'; File = 'terraform.tf'; Line = 3; Column = 1 }
    ) {
        param($File, $Line, $Column)
        [IO.File]::WriteAllText($script:sourceLintFile, $script:sourceLintContent)
        $script:sourceLintInspection.issues[0].range = @{ filename = $File; start = @{ line = $Line; column = $Column } }
        InModuleScope Avm.Authoring -Parameters @{
            Root = $script:sourceLintRoot; Inspection = $script:sourceLintInspection
        } {
            param($Root, $Inspection)
            Mock Resolve-AvmTool { [pscustomobject]@{ Path = 'tflint' } }
            Mock Invoke-AvmProcess {
                [pscustomobject]@{ StdOut = if ($FilePath -ceq 'mapotf') { '["modtm"]' } else { $Inspection | ConvertTo-Json -Depth 10 -Compress } }
            }
            { Set-AvmProviderContractLintDirective -ProviderSources $script:contractSources -ProviderBindings $script:contractBindings `
                    -Options $script:contractOptions } |
                Should -Throw -ExceptionType ([AvmConfigurationException])
        }
        [IO.File]::ReadAllText($script:sourceLintFile) | Should -BeExactly $script:sourceLintContent
    }
}

Describe 'Remove-AvmTelemetryTagLintDirective' -Tag Component {
    BeforeEach {
        $script:lintRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:lintRoot -Force
        $script:lintFile = Join-Path $script:lintRoot 'main.telemetry.tf'
        Set-Content -LiteralPath $script:lintFile -Encoding utf8NoBOM -Value @'
resource "azapi_resource" "other" {
  tags = var.tags
}

# tflint-ignore: avm_azapi_resource_tags_required
resource "azapi_resource" "telemetry" {
  type = "Microsoft.Resources/deployments@2025-04-01"
  body = { properties = { mode = "Incremental" } }
}
'@
        $script:lintTarget = [pscustomobject]@{ Path = $script:lintRoot; Profiles = @('root') }
    }

    It 'removes the exact legacy telemetry directive and preserves other resources' {
        $before = Get-Content -LiteralPath $script:lintFile -Raw
        InModuleScope 'Avm.Authoring' -Parameters @{ Target = $script:lintTarget } {
            param($Target)
            Remove-AvmTelemetryTagLintDirective -Targets @($Target) -WhatIf
        }
        Get-Content -LiteralPath $script:lintFile -Raw | Should -BeExactly $before

        InModuleScope 'Avm.Authoring' -Parameters @{ Target = $script:lintTarget } {
            param($Target)
            Remove-AvmTelemetryTagLintDirective -Targets @($Target)
        }
        $after = Get-Content -LiteralPath $script:lintFile -Raw
        $after | Should -Not -Match 'tflint-ignore: avm_azapi_resource_tags_required'
        $after | Should -Match '(?s)resource "azapi_resource" "other" \{\s*tags\s*=\s*var\.tags'

        InModuleScope 'Avm.Authoring' -Parameters @{ Target = $script:lintTarget } {
            param($Target)
            Remove-AvmTelemetryTagLintDirective -Targets @($Target)
        }
        Get-Content -LiteralPath $script:lintFile -Raw | Should -BeExactly $after
    }

    It 'does not add a directive to a tagless telemetry deployment' {
        Set-Content -LiteralPath $script:lintFile -Encoding utf8NoBOM -Value @'
resource "azapi_resource" "telemetry" {
  type = "Microsoft.Resources/deployments@2025-04-01"
  body = { properties = { mode = "Incremental" } }
}
'@
        InModuleScope 'Avm.Authoring' -Parameters @{ Target = $script:lintTarget } {
            param($Target)
            Remove-AvmTelemetryTagLintDirective -Targets @($Target)
        }
        $content = Get-Content -LiteralPath $script:lintFile -Raw
        $content | Should -Not -Match 'tflint-ignore: avm_azapi_resource_tags_required'
        $content | Should -Match '(?m)^resource "azapi_resource" "telemetry" \{'
    }

    It 'removes the exact legacy directive when the file uses mixed line endings' {
        $directive = '# tflint-ignore: avm_azapi_resource_tags_required'
        $mixed = $directive + "`n" + @'
resource "azapi_resource" "telemetry" {
  type = "Microsoft.Resources/deployments@2025-04-01"
}
'@
        [System.IO.File]::WriteAllText(
            $script:lintFile,
            $mixed.Replace("`n", "`r`n").Replace($directive + "`r`n", $directive + "`n"),
            [System.Text.UTF8Encoding]::new($false))

        InModuleScope 'Avm.Authoring' -Parameters @{ Target = $script:lintTarget } {
            param($Target)
            Remove-AvmTelemetryTagLintDirective -Targets @($Target)
        }

        Get-Content -LiteralPath $script:lintFile -Raw |
            Should -Not -Match 'tflint-ignore: avm_azapi_resource_tags_required'
    }

    It 'removes the exact legacy directive from a direct local module' {
        $child = Join-Path $script:lintRoot 'modules' 'network'
        $null = New-Item -ItemType Directory -Path $child -Force
        $childFile = Join-Path $child 'main.telemetry.tf'
        Copy-Item -LiteralPath $script:lintFile -Destination $childFile

        InModuleScope 'Avm.Authoring' -Parameters @{
            Target = [pscustomobject]@{ Path = $child; Scope = 'module'; Profiles = @('root', 'module', 'common') }
        } {
            param($Target)
            Remove-AvmTelemetryTagLintDirective -Targets @($Target)
        }

        Get-Content -LiteralPath $childFile -Raw |
            Should -Not -Match 'tflint-ignore: avm_azapi_resource_tags_required'
    }

    It 'does not remove a combined or authored telemetry directive' {
        Set-Content -LiteralPath $script:lintFile -Encoding utf8NoBOM -Value @'
# tflint-ignore: avm_azapi_resource_tags_required, avm_other_rule
resource "azapi_resource" "telemetry" {
  type = "Microsoft.Resources/deployments@2025-04-01"
}
'@
        $before = Get-Content -LiteralPath $script:lintFile -Raw
        InModuleScope 'Avm.Authoring' -Parameters @{ Target = $script:lintTarget } {
            param($Target)
            Remove-AvmTelemetryTagLintDirective -Targets @($Target)
        }
        Get-Content -LiteralPath $script:lintFile -Raw | Should -BeExactly $before
    }

    It 'does not remove a business-resource directive' {
        Set-Content -LiteralPath $script:lintFile -Encoding utf8NoBOM -Value @'
# tflint-ignore: avm_azapi_resource_tags_required
resource "azapi_resource" "business" {
  type = "Microsoft.Resources/deployments@2025-04-01"
}
'@
        $before = Get-Content -LiteralPath $script:lintFile -Raw
        InModuleScope 'Avm.Authoring' -Parameters @{ Target = $script:lintTarget } {
            param($Target)
            Remove-AvmTelemetryTagLintDirective -Targets @($Target)
        }
        Get-Content -LiteralPath $script:lintFile -Raw | Should -BeExactly $before
    }

    It 'does not require a telemetry resource in a prefix-free helper' {
        Set-Content -LiteralPath $script:lintFile -Encoding utf8NoBOM -Value 'resource "azapi_resource" "other" {}'
        $before = Get-Content -LiteralPath $script:lintFile -Raw
        InModuleScope 'Avm.Authoring' -Parameters @{
            Target = [pscustomobject]@{ Path = $script:lintRoot; Profiles = @('module', 'common') }
        } {
            param($Target)
            Remove-AvmTelemetryTagLintDirective -Targets @($Target)
        }
        Get-Content -LiteralPath $script:lintFile -Raw | Should -BeExactly $before
    }
}

Describe 'Get-AvmTerraformTransformTarget' -Tag Component {
    It 'requires correctly cased metadata for <Name>' -TestCases @(
        @{ Name = 'a missing file'; MetadataFile = '' }
        @{ Name = 'a wrong-cased file'; MetadataFile = 'Metadata.JSON' }
    ) {
        param($Name, $MetadataFile)

        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $root -Force
        Set-Content -LiteralPath (Join-Path $root 'main.tf') -Encoding utf8NoBOM -Value 'output "id" { value = "mock" }'
        if ($MetadataFile) {
            Set-Content -LiteralPath (Join-Path $root $MetadataFile) -Encoding utf8NoBOM -Value $script:terraformMetadata
        }

        $exception = $null
        try {
            InModuleScope 'Avm.Authoring' -Parameters @{ R = $root } {
                param($R)
                Get-AvmTerraformTransformTarget -Root $R
            }
        }
        catch { $exception = $_.Exception }
        $exception.GetType().Name | Should -Be 'AvmConfigurationException'
        $exception.Message | Should -Match 'requires metadata.json'
    }

    It 'rejects invalid metadata rather than treating the module as telemetry-free' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $root -Force
        Set-Content -LiteralPath (Join-Path $root 'main.tf') -Encoding utf8NoBOM -Value 'output "id" { value = "mock" }'
        Set-Content -LiteralPath (Join-Path $root 'metadata.json') -Encoding utf8NoBOM -Value '{"telemetryIdPrefix":'

        $exception = $null
        try {
            InModuleScope 'Avm.Authoring' -Parameters @{ R = $root } {
                param($R)
                Get-AvmTerraformTransformTarget -Root $R
            }
        }
        catch { $exception = $_.Exception }
        $exception.GetType().Name | Should -Be 'AvmConfigurationException'
        $exception.Message | Should -Match 'Cannot read Terraform module metadata'
    }

    It 'rejects a noncanonical Terraform telemetry prefix: <Prefix>' -TestCases @(
        @{ Prefix = '46d3xtrf.res.mock' }
        @{ Prefix = '46d3xtrf.res.abcdefg' }
        @{ Prefix = '46d3xtrf.res.abcdeF0' }
        @{ Prefix = '46d3xtrf.res.abcdef00' }
    ) {
        param($Prefix)
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $root -Force
        Set-Content -LiteralPath (Join-Path $root 'main.tf') -Encoding utf8NoBOM -Value 'output "id" { value = "mock" }'
        Set-Content -LiteralPath (Join-Path $root 'metadata.json') -Encoding utf8NoBOM `
            -Value ('{"telemetryIdPrefix":"' + $Prefix + '"}')

        $caught = $null
        try {
            InModuleScope 'Avm.Authoring' -Parameters @{ R = $root } {
                param($R)
                Get-AvmTerraformTransformTarget -Root $R
            }
        }
        catch { $caught = $_.Exception }
        $caught.GetType().Name | Should -Be 'AvmConfigurationException'
        $caught.Message | Should -Match 'seven lowercase hexadecimal characters'
    }

    It 'does not instrument a valid prefix-free utility root' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $root -Force
        Set-Content -LiteralPath (Join-Path $root 'main.tf') -Encoding utf8NoBOM -Value 'output "id" { value = "mock" }'
        Set-Content -LiteralPath (Join-Path $root 'metadata.json') -Encoding utf8NoBOM -Value @'
{
  "$schema": "https://raw.githubusercontent.com/Azure/azure-verified-modules-tools/main/src/Avm.Authoring/Resources/Schemas/v1/avm-module-metadata.schema.json",
  "moduleDisplayName": "Mock utility",
  "moduleDescription": "Utility without telemetry.",
  "canonicalType": "naming",
  "owners": []
}
'@

        $targets = InModuleScope 'Avm.Authoring' -Parameters @{ R = $root } {
            param($R)
            @(Get-AvmTerraformTransformTarget -Root $R)
        }
        $targets | Should -HaveCount 1
        $targets[0].Profiles | Should -Be @('module', 'common')
    }

    It 'returns scoped root, nested module, and direct example targets' {
        $root = Join-Path $TestDrive 'repo'
        $direct = Join-Path $root 'modules' 'direct'
        $nested = Join-Path $root 'modules' 'group' 'nested'
        $notModule = Join-Path $root 'modules' 'group' 'examples' 'default'
        $example = Join-Path $root 'examples' 'default'
        $testWrapper = Join-Path $root 'tests' 'wrapper'
        $childWrapper = Join-Path $direct 'tests' 'wrapper'
        $helperWrapper = Join-Path $nested 'tests' 'wrapper'
        New-Item -ItemType Directory -Path $direct, $nested, $notModule, $example, $testWrapper, $childWrapper, $helperWrapper -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $root 'metadata.json') -Value $script:terraformMetadata -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $direct 'main.tf') -Value 'output "direct" { value = true }' -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $direct 'metadata.json') -Value $script:terraformMetadata -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $nested 'terraform.tf') -Value 'terraform {}' -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $nested 'metadata.json') -Value '{"canonicalType":"helper"}' -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $notModule 'main.tf') -Value 'locals {}' -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $example 'main.tf') -Value 'locals {}' -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $testWrapper 'terraform.tf') -Value 'terraform {}' -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $childWrapper 'terraform.tf') -Value 'terraform {}' -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $helperWrapper 'terraform.tf') -Value 'terraform {}' -Encoding utf8NoBOM

        $targets = InModuleScope 'Avm.Authoring' -Parameters @{ R = $root } {
            param($R)
            @(Get-AvmTerraformTransformTarget -Root $R)
        }

        $targets | Should -HaveCount 6
        ($targets | Where-Object Path -eq $root).Profiles | Should -Be @('root', 'module', 'common')
        ($targets | Where-Object Path -eq $direct).Profiles | Should -Be @('root', 'module', 'common')
        ($targets | Where-Object Path -eq $nested).Profiles | Should -Be @('module', 'common')
        ($targets | Where-Object Path -eq $example).Profiles | Should -Be @('example', 'provider-cleanup', 'common')
        ($targets | Where-Object Path -eq $testWrapper).Profiles | Should -Be @('module-call', 'variable-order', 'provider-cleanup', 'test')
        ($targets | Where-Object Path -eq $childWrapper).Profiles | Should -Be @('module-call', 'variable-order', 'provider-cleanup', 'test')
        @($targets.Path) | Should -Not -Contain $notModule
        @($targets.Path) | Should -Not -Contain $helperWrapper
    }

    It 'excludes fixture trees from discovered test targets' {
        $root = Join-Path $TestDrive 'repo'
        $testsWrapper = Join-Path $root 'tests' 'wrapper'
        $testsFixture = Join-Path $root 'tests' 'fixtures' 'private_authentication'
        $testsUnitFixture = Join-Path $root 'tests' 'unit' 'fixtures' 'unknown-identities'
        New-Item -ItemType Directory -Path $testsWrapper, $testsFixture, $testsUnitFixture -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $root 'main.tf') -Value 'output "id" { value = "mock" }' -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $root 'metadata.json') -Value $script:terraformMetadata -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $testsWrapper 'terraform.tf') -Value 'terraform {}' -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $testsFixture 'terraform.tf') -Value 'terraform {}' -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $testsUnitFixture 'terraform.tf') -Value 'terraform {}' -Encoding utf8NoBOM

        $targets = InModuleScope 'Avm.Authoring' -Parameters @{ R = $root } {
            param($R)
            @(Get-AvmTerraformTransformTarget -Root $R)
        }

        @($targets.Path) | Should -Contain $testsWrapper
        @($targets.Path) | Should -Not -Contain $testsFixture
        @($targets.Path) | Should -Not -Contain $testsUnitFixture
    }
}

Describe 'Remove-AvmTerraformInspectionRoot' -Tag Component {
    It 'returns without error for an empty path' {
        InModuleScope 'Avm.Authoring' {
            { Remove-AvmTerraformInspectionRoot -Path '' -TimeoutSec 1 } | Should -Not -Throw
        }
    }

    It 'removes an inspection root directory when cleanup succeeds' {
        $root = Join-Path $TestDrive ('inspection-root-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $root -Force
        Set-Content -LiteralPath (Join-Path $root 'terraform.tf') -Encoding utf8NoBOM -Value 'terraform {}'

        InModuleScope 'Avm.Authoring' -Parameters @{ P = $root } {
            param($P)
            Remove-AvmTerraformInspectionRoot -Path $P -TimeoutSec 60
        }

        Test-Path -LiteralPath $root | Should -BeFalse
    }
}

Describe 'Resolve-AvmMapotfConfigDir' -Tag Component {
    BeforeAll {
        function script:New-AvmCfgBundle {
            param(
                [string] $Path,
                [string] $Profile = 'common',
                [string] $FileName = 'sample.mptf.hcl'
            )
            $profilePath = Join-Path $Path $Profile
            New-Item -ItemType Directory -Path $profilePath -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $profilePath $FileName) -Value 'transform {}' -Encoding utf8
            return $profilePath
        }
    }

    BeforeEach {
        $script:savedConfigDir = $env:AVM_MPTF_CONFIG_DIR
    }

    AfterEach {
        if ($null -eq $script:savedConfigDir) {
            Remove-Item Env:\AVM_MPTF_CONFIG_DIR -ErrorAction SilentlyContinue
        }
        else {
            $env:AVM_MPTF_CONFIG_DIR = $script:savedConfigDir
        }
    }

    It 'prefers the AVM_MPTF_CONFIG_DIR <Profile> override over the consumer and packaged bundles' -TestCases @(
        @{ Profile = 'common' }
        @{ Profile = 'example' }
    ) {
        param($Profile)

        $override = script:New-AvmCfgBundle -Profile $Profile -Path (Join-Path $TestDrive ("cfg-" + [Guid]::NewGuid().ToString('N').Substring(0, 8)))
        $root = Join-Path $TestDrive ("repo-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        script:New-AvmCfgBundle -Profile $Profile -Path ([System.IO.Path]::Combine($root, 'config', 'mapotf')) -FileName 'consumer.mptf.hcl' | Out-Null
        $env:AVM_MPTF_CONFIG_DIR = Split-Path -Parent $override

        $resolved = InModuleScope 'Avm.Authoring' -Parameters @{ R = $root; Profile = $Profile } {
            param($R, $Profile)
            Resolve-AvmMapotfConfigDir -Root $R -ProfileName $Profile
        }
        $resolved | Should -Be ((Resolve-Path -LiteralPath $override).ProviderPath)
    }

    It 'prefers the consumer config/mapotf <Profile> profile over the packaged profile' -TestCases @(
        @{ Profile = 'common' }
        @{ Profile = 'example' }
    ) {
        param($Profile)

        Remove-Item Env:\AVM_MPTF_CONFIG_DIR -ErrorAction SilentlyContinue
        $root = Join-Path $TestDrive ("repo-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        $consumer = script:New-AvmCfgBundle -Profile $Profile -Path ([System.IO.Path]::Combine($root, 'config', 'mapotf')) -FileName 'consumer.mptf.hcl'

        $resolved = InModuleScope 'Avm.Authoring' -Parameters @{ R = $root; Profile = $Profile } {
            param($R, $Profile)
            Resolve-AvmMapotfConfigDir -Root $R -ProfileName $Profile
        }
        $resolved | Should -Be ((Resolve-Path -LiteralPath $consumer).ProviderPath)
    }

    It 'skips an empty AVM_MPTF_CONFIG_DIR <Profile> profile and uses the consumer profile' -TestCases @(
        @{ Profile = 'common' }
        @{ Profile = 'example' }
    ) {
        param($Profile)

        $emptyOverride = Join-Path $TestDrive ("empty-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $emptyOverride -Force | Out-Null
        $root = Join-Path $TestDrive ("repo-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        $consumer = script:New-AvmCfgBundle -Profile $Profile -Path ([System.IO.Path]::Combine($root, 'config', 'mapotf')) -FileName 'consumer.mptf.hcl'
        $env:AVM_MPTF_CONFIG_DIR = $emptyOverride

        $resolved = InModuleScope 'Avm.Authoring' -Parameters @{ R = $root; Profile = $Profile } {
            param($R, $Profile)
            Resolve-AvmMapotfConfigDir -Root $R -ProfileName $Profile
        }
        $resolved | Should -Be ((Resolve-Path -LiteralPath $consumer).ProviderPath)
    }

    It 'falls back to the packaged profile when no override or consumer profile exists' {
        Remove-Item Env:\AVM_MPTF_CONFIG_DIR -ErrorAction SilentlyContinue
        $root = Join-Path $TestDrive ("bare-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $root -Force | Out-Null

        $resolved = InModuleScope 'Avm.Authoring' -Parameters @{ R = $root } {
            param($R)
            Resolve-AvmMapotfConfigDir -Root $R -ProfileName common
        }
        $resolved | Should -Not -BeNullOrEmpty
        (Split-Path -Leaf $resolved) | Should -Be 'common'
        $resolved | Should -Match ([regex]::Escape([System.IO.Path]::Combine('Resources', 'mapotf', 'common')))
        @(Get-ChildItem -LiteralPath $resolved -Filter '*.mptf.hcl' -File).Count | Should -BeGreaterThan 0
    }

    It 'resolves the packaged example telemetry profile without an override' {
        Remove-Item Env:\AVM_MPTF_CONFIG_DIR -ErrorAction SilentlyContinue
        $root = Join-Path $TestDrive ("bare-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $root -Force | Out-Null

        $resolved = InModuleScope 'Avm.Authoring' -Parameters @{ R = $root } {
            param($R)
            Resolve-AvmMapotfConfigDir -Root $R -ProfileName example
        }
        $resolved | Should -Not -BeNullOrEmpty
        $resolved | Should -BeExactly (Join-Path $script:moduleRoot 'Resources' 'mapotf' 'example')
        (Join-Path $resolved 'disable_telemetry.mptf.hcl') | Should -Exist
    }

    It 'keeps a consumer test profile optional after sharing provider cleanup' {
        Remove-Item Env:\AVM_MPTF_CONFIG_DIR -ErrorAction SilentlyContinue
        $root = Join-Path $TestDrive ("repo-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $root -Force | Out-Null
        $without = InModuleScope 'Avm.Authoring' -Parameters @{ R = $root } {
            param($R)
            Resolve-AvmMapotfConfigDir -Root $R -ProfileName test -Optional
        }
        $without | Should -BeNullOrEmpty

        $consumer = script:New-AvmCfgBundle -Profile 'test' -Path (Join-Path $root 'config' 'mapotf')
        $with = InModuleScope 'Avm.Authoring' -Parameters @{ R = $root } {
            param($R)
            Resolve-AvmMapotfConfigDir -Root $R -ProfileName test -Optional
        }
        $with | Should -BeExactly (Resolve-Path -LiteralPath $consumer).ProviderPath
    }

    It 'returns null for an absent optional profile' {
        Remove-Item Env:\AVM_MPTF_CONFIG_DIR -ErrorAction SilentlyContinue
        $root = Join-Path $TestDrive ("bare-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $root -Force | Out-Null

        $resolved = InModuleScope 'Avm.Authoring' -Parameters @{ R = $root } {
            param($R)
            Mock Test-Path { $false }
            Resolve-AvmMapotfConfigDir -Root $R -ProfileName example -Optional
        }
        $resolved | Should -BeNullOrEmpty
    }
}
