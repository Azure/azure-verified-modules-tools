#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $root = Join-Path $PSScriptRoot '..' '..' '..' '..'
    Import-Module (Join-Path $root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force
    . (Join-Path $root 'scripts' 'workflow-reporting' 'Get-AvmMetadataOnlyModules.ps1')
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Metadata-only module routing' {
    It 'allows formatting and unrelated metadata changes' {
        InModuleScope Avm.Authoring {
            $base = '{"moduleDisplayName":"Example","moduleDescription":"Example.","telemetryIdPrefix":"46d3xtrf.ptn.a1b2c3d","owners":["one"]}'
            $head = @'
{
  "owners": ["one", "two"],
  "telemetryIdPrefix": "46d3xtrf.ptn.a1b2c3d",
  "moduleDescription": "Example.",
  "moduleDisplayName": "Example",
  "unrelated": true
}
'@
            Test-AvmMetadataOnlyJsonInternal -BaseJson $base -HeadJson $head `
                -Ecosystem terraform | Should -BeTrue
        }
    }

    It 'requires full checks for <Field> in <Ecosystem>' -ForEach @(
        @{ Ecosystem = 'bicep'; Field = 'telemetryIdPrefix'; Value = '46d3xbcp.res.a1b2c3d' }
        @{ Ecosystem = 'bicep'; Field = 'moduleDisplayName'; Value = 'Renamed' }
        @{ Ecosystem = 'bicep'; Field = 'moduleDescription'; Value = 'Renamed.' }
        @{ Ecosystem = 'terraform'; Field = 'telemetryIdPrefix'; Value = '46d3xtrf.ptn.a1b2c3d' }
        @{ Ecosystem = 'terraform'; Field = 'moduleDisplayName'; Value = 'Renamed' }
        @{ Ecosystem = 'terraform'; Field = 'moduleDescription'; Value = 'Renamed.' }
        @{ Ecosystem = 'terraform'; Field = 'moduleId'; Value = 'avm-ptn-renamed' }
        @{ Ecosystem = 'terraform'; Field = 'repository'; Value = 'Azure/terraform-azurerm-avm-ptn-renamed' }
    ) {
        $base = @{
            telemetryIdPrefix = '46d3xbcp.res.z9y8x7w'
            moduleDisplayName = 'Example'
            moduleDescription = 'Example.'
            moduleId = 'avm-ptn-example'
            repository = 'Azure/terraform-azurerm-avm-ptn-example'
        }
        $head = $base.Clone()
        $head[$Field] = $Value
        InModuleScope Avm.Authoring -Parameters @{
            B = (ConvertTo-Json $base -Compress)
            H = (ConvertTo-Json $head -Compress)
            E = $Ecosystem
        } {
            param($B, $H, $E)
            Test-AvmMetadataOnlyJsonInternal -BaseJson $B -HeadJson $H `
                -Ecosystem $E | Should -BeFalse
        }
    }

    It 'requires every changed metadata file to pre-exist and map to a recognized scope' {
        InModuleScope Avm.Authoring -Parameters @{ Root = $TestDrive } {
            param($Root)
            $modulePath = 'tf/ptn/example'
            Mock Get-AvmModuleContextInternal {
                [pscustomobject]@{ Root = (Join-Path $Root $modulePath); Ecosystem = 'terraform' }
            }
            Mock Get-AvmMetadataScope {
                [pscustomobject]@{ Path = (Join-Path $Root $modulePath) }
            }
            Mock Read-AvmMetadataAtCommitInternal {
                if ($Commit -ceq 'b' * 40) { return $null }
                return '{"moduleDisplayName":"Example"}'
            }
            @(Test-AvmMetadataOnlyModuleChangesInternal -Root $Root `
                    -BaseCommit ('b' * 40) -HeadCommit ('a' * 40) `
                    -ChangedFiles @("$modulePath/metadata.json") `
                    -ModulePaths @($modulePath) -Ecosystem terraform) |
                Should -BeNullOrEmpty
        }
    }

    It 'keeps normal checks for an unrecognized metadata scope' {
        InModuleScope Avm.Authoring -Parameters @{ Root = $TestDrive } {
            param($Root)
            $modulePath = 'tf/ptn/example'
            Mock Get-AvmModuleContextInternal {
                [pscustomobject]@{ Root = (Join-Path $Root $modulePath); Ecosystem = 'terraform' }
            }
            Mock Get-AvmMetadataScope {
                [pscustomobject]@{ Path = (Join-Path $Root $modulePath) }
            }
            @(Test-AvmMetadataOnlyModuleChangesInternal -Root $Root `
                    -BaseCommit ('b' * 40) -HeadCommit ('a' * 40) `
                    -ChangedFiles @("$modulePath/tests/metadata.json") `
                    -ModulePaths @($modulePath) -Ecosystem terraform) |
                Should -BeNullOrEmpty
        }
    }

    It 'does not treat ignored path metadata as metadata-only during release classification' {
        InModuleScope Avm.Authoring -Parameters @{ Root = $TestDrive } {
            param($Root)
            $modulePath = 'tf/ptn/example'
            Mock Read-AvmMetadataAtCommitInternal {
                '{"owners":[]}'
            }
            @(Test-AvmMetadataOnlyModuleChangesInternal -Root $Root `
                    -BaseCommit ('b' * 40) -HeadCommit ('a' * 40) `
                    -ChangedFiles @("$modulePath/.config/metadata.json") `
                    -ModulePaths @($modulePath) -Ecosystem terraform `
                    -SkipScopeValidation) | Should -BeNullOrEmpty
        }
    }

    Context 'validation' {
        BeforeEach {
            $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $path = 'tf/ptn/example'
            $folder = Join-Path $root $path
            New-Item -ItemType Directory -Path $folder -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $folder 'metadata.json') -Value '{}' -Encoding utf8NoBOM
            $authoring = New-Module {
                function Test-AvmMetadataOnlyModule {
                    param($Root, $BaseCommit, $HeadCommit, $ChangedFiles, $ModulePaths, $Ecosystem, [switch] $SkipModuleVersionCheck)
                    $script:selected
                }
                function Test-AvmModuleMetadataTree {
                    param($Path, $Ecosystem, [switch] $SkipModuleVersionCheck)
                    [pscustomobject]@{
                        Status = $script:status
                        Issues = @([pscustomobject]@{ File = 'metadata.json'; Message = 'invalid' })
                    }
                }
                $script:selected = @('tf/ptn/example')
                $script:status = 'pass'
            }
        }

        It 'returns the module after the exported metadata check passes' {
            @(Test-AvmWorkflowMetadataOnlyModules -ChangedFiles @("$path/metadata.json") `
                    -ModulePaths @($path) -Root $root -Ecosystem terraform -Authoring $authoring `
                    -BaseCommit ('b' * 40) -HeadCommit ('h' * 40)) |
                Should -Be @($path)
        }

        It 'fails when metadata validation fails' {
            & $authoring { $script:status = 'fail' }
            { Test-AvmWorkflowMetadataOnlyModules -ChangedFiles @("$path/metadata.json") `
                    -ModulePaths @($path) -Root $root -Ecosystem terraform -Authoring $authoring `
                    -BaseCommit ('b' * 40) -HeadCommit ('h' * 40) } |
                Should -Throw '*Metadata validation failed*invalid*'
        }
    }
}
