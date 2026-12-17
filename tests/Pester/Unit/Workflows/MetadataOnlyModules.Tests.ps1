#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' '..' '..' 'scripts' 'workflow-reporting' 'Get-AvmMetadataOnlyModules.ps1')
}

Describe 'Metadata-only module routing' {
    It 'selects only modules whose own changes are exclusively metadata' {
        $paths = @('avm/res/example/one', 'avm/res/example/two', 'avm/res/example/three')
        $files = @(
            'avm/res/example/one/metadata.json'
            'avm/res/example/one/child/metadata.json'
            'avm/res/example/two/metadata.json'
            'avm/res/example/two/main.bicep'
            'avm/res/example/three-other/metadata.json'
        )
        @(Get-AvmMetadataOnlyModules -ChangedFiles $files -ModulePaths $paths) |
            Should -Be @('avm/res/example/one')
    }

    It 'does not classify a differently cased metadata file as metadata-only' {
        @(Get-AvmMetadataOnlyModules -ChangedFiles @('tf/ptn/example/Metadata.json') `
                -ModulePaths @('tf/ptn/example')) | Should -BeNullOrEmpty
    }

    Context 'validation' {
        BeforeEach {
            $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $path = 'tf/ptn/example'
            $folder = Join-Path $root $path
            New-Item -ItemType Directory -Path $folder -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $folder 'metadata.json') -Value '{}' -Encoding utf8NoBOM
            $authoring = New-Module {
                function Get-AvmModuleContextInternal {
                    param($Path, $Ecosystem)
                    [pscustomobject]@{ Root = $Path; Ecosystem = $Ecosystem }
                }
                function Get-AvmMetadataScope {
                    param($Context)
                    [pscustomobject]@{ Path = $Context.Root }
                }
                function Test-AvmMetadataModules {
                    param($Context)
                    [pscustomobject]@{ Status = $script:status; Issues = @([pscustomobject]@{ File = 'metadata.json'; Message = 'invalid' }) }
                }
                $script:status = 'pass'
            }
        }

        It 'returns the validated module' {
            @(Test-AvmWorkflowMetadataOnlyModules -ChangedFiles @("$path/metadata.json") `
                    -ModulePaths @($path) -Root $root -Ecosystem terraform -Authoring $authoring) |
                Should -Be @($path)
        }

        It 'fails when metadata validation fails' {
            & $authoring { $script:status = 'fail' }
            { Test-AvmWorkflowMetadataOnlyModules -ChangedFiles @("$path/metadata.json") `
                    -ModulePaths @($path) -Root $root -Ecosystem terraform -Authoring $authoring } |
                Should -Throw '*Metadata validation failed*invalid*'
        }

        It 'fails when changed metadata is deleted' {
            Remove-Item -LiteralPath (Join-Path $folder 'metadata.json')
            { Test-AvmWorkflowMetadataOnlyModules -ChangedFiles @("$path/metadata.json") `
                    -ModulePaths @($path) -Root $root -Ecosystem terraform -Authoring $authoring } |
                Should -Throw '*is missing*'
        }

        It 'keeps normal checks for an unrecognized metadata scope' {
            $child = Join-Path $folder 'tests'
            New-Item -ItemType Directory -Path $child | Out-Null
            Set-Content -LiteralPath (Join-Path $child 'metadata.json') -Value '{}' -Encoding utf8NoBOM
            @(Test-AvmWorkflowMetadataOnlyModules -ChangedFiles @("$path/tests/metadata.json") `
                    -ModulePaths @($path) -Root $root -Ecosystem terraform -Authoring $authoring) |
                Should -BeNullOrEmpty
        }
    }
}
