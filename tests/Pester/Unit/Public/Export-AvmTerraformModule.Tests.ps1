BeforeAll {
    $script:repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    Import-Module (Join-Path $script:repoRoot 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force

    function New-ExportGitCommit {
        param(
            [Parameter(Mandatory)] [string] $Root,
            [Parameter(Mandatory)] [string] $Message
        )

        & git -C $Root add --all
        & git -C $Root commit --quiet -m $Message
    }
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Export-AvmTerraformModule' {
    BeforeEach {
        $script:source = Join-Path $TestDrive ('source-' + [guid]::NewGuid().ToString('N'))
        $script:module = Join-Path $script:source 'tf' 'ptn' 'example-repo'
        $null = New-Item -ItemType Directory -Path (Join-Path $script:module 'modules' 'child') -Force
        $null = New-Item -ItemType Directory -Path (Join-Path $script:module '.github' 'workflows') -Force
        & git -C $script:source init --quiet -b main
        & git -C $script:source config user.name 'AVM Export Tests'
        & git -C $script:source config user.email 'avm-export-tests@example.invalid'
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
'@ | Set-Content -LiteralPath (Join-Path $script:module 'metadata.json') -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $script:module 'README.md') -Value '# Example' -Encoding utf8NoBOM
        @'
module "child" {
  source = "./modules/child"
}
'@ | Set-Content -LiteralPath (Join-Path $script:module 'main.tf') -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $script:module 'modules' 'child' 'main.tf') `
            -Value 'variable "name" {}' -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $script:module '.github' 'workflows' 'ci.yml') `
            -Value 'name: old' -Encoding utf8NoBOM
        Mock Resolve-AvmTool -ModuleName Avm.Authoring {
            [pscustomobject]@{ Path = 'conftest-fixture' }
        }
        Mock Read-AvmTerraformConfigurationDocument -ModuleName Avm.Authoring {
            [pscustomobject]@{
                Path      = $Path
                Files     = @()
                Documents = @()
            }
        }
        New-ExportGitCommit -Root $script:source -Message 'Initial module'
    }

    It 'exports one clean module and keeps local child modules' {
        $destination = Join-Path $TestDrive 'export'

        $result = Export-AvmTerraformModule -Root $script:source `
            -ModulePath 'tf/ptn/example-repo' -Destination $destination -SkipModuleVersionCheck

        $result.ModuleId | Should -Be 'avm-ptn-example-repo'
        Test-Path -LiteralPath (Join-Path $destination 'modules' 'child' 'main.tf') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $destination '.github' 'workflows' 'ci.yml') | Should -BeFalse
        $readme = Get-Content -LiteralPath (Join-Path $destination 'README.md') -Raw
        ([regex]::Matches($readme, 'avm-monorepo-development-location')).Count | Should -Be 1
        $readme | Should -Match '# Example'
    }

    It 'rejects a relative source outside the module root' {
        @'
module "sibling" {
  source = "../../sibling"
}
'@ | Set-Content -LiteralPath (Join-Path $script:module 'main.tf') -Encoding utf8NoBOM
        New-ExportGitCommit -Root $script:source -Message 'Outside source'
        $destination = Join-Path $TestDrive 'outside'
        Mock Read-AvmTerraformConfigurationDocument -ModuleName Avm.Authoring {
            [pscustomobject]@{
                Path      = $Path
                Files     = @()
                Documents = @(
                    @{
                        module = @{
                            sibling = @(@{ source = '../../sibling' })
                        }
                    }
                )
            }
        }

        { Export-AvmTerraformModule -Root $script:source `
                -ModulePath 'tf/ptn/example-repo' -Destination $destination -SkipModuleVersionCheck } |
            Should -Throw '*outside*'
    }

    It 'rejects absolute local module source <Source>' -ForEach @(
        @{ Source = '/opt/shared/module' }
        @{ Source = 'C:\shared\module' }
        @{ Source = 'C:shared\module' }
        @{ Source = 'file:///opt/shared/module' }
    ) {
        param($Source)
        New-ExportGitCommit -Root $script:source -Message 'Absolute source'
        $destination = Join-Path $TestDrive ('absolute-' + [guid]::NewGuid().ToString('N'))
        $script:absoluteModuleSource = $Source
        Mock Read-AvmTerraformConfigurationDocument -ModuleName Avm.Authoring {
            [pscustomobject]@{
                Path      = $Path
                Files     = @()
                Documents = @(
                    @{
                        module = @{
                            external = @(@{ source = $script:absoluteModuleSource })
                        }
                    }
                )
            }
        }

        { Export-AvmTerraformModule -Root $script:source `
                -ModulePath 'tf/ptn/example-repo' -Destination $destination `
                -SkipModuleVersionCheck } |
            Should -Throw '*absolute local module source*'
    }

    It 'uses parsed module sources for HCL trailing comments and Terraform JSON' {
        @'
{
  "module": {
    "json_child": {
      "source": "../outside-json"
    }
  }
}
'@ | Set-Content -LiteralPath (Join-Path $script:module 'json.tf.json') -Encoding utf8NoBOM
        New-ExportGitCommit -Root $script:source -Message 'JSON source'
        $destination = Join-Path $TestDrive 'parsed'
        Mock Read-AvmTerraformConfigurationDocument -ModuleName Avm.Authoring {
            [pscustomobject]@{
                Path      = $Path
                Files     = @()
                Documents = @(
                    @{
                        module = @{
                            commented = @(@{ source = './modules/child' })
                            json      = @(@{ source = '../outside-json' })
                        }
                    }
                )
            }
        }

        { Export-AvmTerraformModule -Root $script:source `
                -ModulePath 'tf/ptn/example-repo' -Destination $destination `
                -SkipModuleVersionCheck } | Should -Throw '*outside*'
    }

    It 'rejects Git LFS content instead of publishing a pointer' {
        Set-Content -LiteralPath (Join-Path $script:module 'asset.bin') `
            -Value "version https://git-lfs.github.com/spec/v1`noid sha256:abc`nsize 1" -Encoding utf8NoBOM
        New-ExportGitCommit -Root $script:source -Message 'LFS pointer'
        $destination = Join-Path $TestDrive 'lfs'

        { Export-AvmTerraformModule -Root $script:source `
                -ModulePath 'tf/ptn/example-repo' -Destination $destination -SkipModuleVersionCheck } |
            Should -Throw '*Git LFS*'
    }

    It 'exports only committed manifest files' {
        Set-Content -LiteralPath (Join-Path $script:module 'untracked.txt') `
            -Value 'not committed' -Encoding utf8NoBOM
        $destination = Join-Path $TestDrive 'manifest'

        Export-AvmTerraformModule -Root $script:source `
            -ModulePath 'tf/ptn/example-repo' -Destination $destination `
            -SkipModuleVersionCheck | Out-Null

        Test-Path -LiteralPath (Join-Path $destination 'untracked.txt') |
            Should -BeFalse
    }

    It 'copies tracked bytes from the Git index instead of the working tree' {
        $readmePath = Join-Path $script:module 'README.md'
        & git -C $script:source update-index --skip-worktree `
            'tf/ptn/example-repo/README.md'
        Set-Content -LiteralPath $readmePath -Value '# Tampered' `
            -Encoding utf8NoBOM
        $destination = Join-Path $TestDrive 'blob'

        Export-AvmTerraformModule -Root $script:source `
            -ModulePath 'tf/ptn/example-repo' -Destination $destination `
            -SkipModuleVersionCheck | Out-Null

        Get-Content -LiteralPath (Join-Path $destination 'README.md') -Raw |
            Should -Match '# Example'
        Get-Content -LiteralPath (Join-Path $destination 'README.md') -Raw |
            Should -Not -Match 'Tampered'
    }

    It 'exports the recorded LF blob when checkout conversion requests CRLF' {
        $attributes = Join-Path $script:module '.gitattributes'
        $data = Join-Path $script:module 'data.txt'
        Set-Content -LiteralPath $attributes -Value '*.txt text eol=crlf' `
            -NoNewline -Encoding utf8NoBOM
        [IO.File]::WriteAllBytes(
            $data,
            [Text.Encoding]::UTF8.GetBytes("first`nsecond`n"))
        & git -C $script:source add --all
        & git -C $script:source commit --quiet -m 'Add CRLF checkout fixture'
        & git -C $script:source checkout --quiet --force HEAD
        $destination = Join-Path $TestDrive 'raw-blob'

        Export-AvmTerraformModule -Root $script:source `
            -ModulePath 'tf/ptn/example-repo' -Destination $destination `
            -SkipModuleVersionCheck | Out-Null

        [Convert]::ToHexString(
            [IO.File]::ReadAllBytes((Join-Path $destination 'data.txt'))) |
            Should -BeExactly '66697273740A7365636F6E640A'
    }

    It 'preserves a tracked executable mode' -Skip:$IsWindows {
        $sourceFile = Join-Path $script:module 'main.tf'
        [IO.File]::SetUnixFileMode(
            $sourceFile,
            ([IO.File]::GetUnixFileMode($sourceFile) -bor
                [IO.UnixFileMode]::UserExecute -bor
                [IO.UnixFileMode]::GroupExecute -bor
                [IO.UnixFileMode]::OtherExecute))
        & git -C $script:source update-index --chmod=+x `
            'tf/ptn/example-repo/main.tf'
        & git -C $script:source commit --quiet -m 'Make module source executable'
        $destination = Join-Path $TestDrive 'executable'

        Export-AvmTerraformModule -Root $script:source `
            -ModulePath 'tf/ptn/example-repo' -Destination $destination `
            -SkipModuleVersionCheck | Out-Null

        ((Get-Item -LiteralPath (Join-Path $destination 'main.tf')).UnixFileMode `
                -band [IO.UnixFileMode]::UserExecute) |
            Should -Be ([IO.UnixFileMode]::UserExecute)
    }

    It 'rejects a dirty tracked tree before export' {
        Set-Content -LiteralPath (Join-Path $script:module 'README.md') `
            -Value '# Changed' -Encoding utf8NoBOM
        $destination = Join-Path $TestDrive 'dirty'

        { Export-AvmTerraformModule -Root $script:source `
                -ModulePath 'tf/ptn/example-repo' -Destination $destination `
                -SkipModuleVersionCheck } |
            Should -Throw '*differs from the selected Git tree*'
    }

    It 'rejects a tracked symbolic-link mode' {
        $relative = 'tf/ptn/example-repo/link'
        $link = Join-Path $script:source $relative
        Set-Content -LiteralPath $link -Value '../target' -Encoding utf8NoBOM
        $object = (& git -C $script:source hash-object -w $link).Trim()
        & git -C $script:source update-index --add --cacheinfo `
            "120000,$object,$relative"
        & git -C $script:source commit --quiet -m 'Add symbolic link'
        $destination = Join-Path $TestDrive 'symlink'

        { Export-AvmTerraformModule -Root $script:source `
                -ModulePath 'tf/ptn/example-repo' -Destination $destination `
                -SkipModuleVersionCheck } |
            Should -Throw '*symbolic link*'
    }

    It 'rejects a tracked submodule mode' {
        $relative = 'tf/ptn/example-repo/submodule'
        $object = (& git -C $script:source rev-parse HEAD).Trim()
        & git -C $script:source update-index --add --cacheinfo `
            "160000,$object,$relative"
        & git -C $script:source commit --quiet -m 'Add gitlink'
        $destination = Join-Path $TestDrive 'submodule'

        { Export-AvmTerraformModule -Root $script:source `
                -ModulePath 'tf/ptn/example-repo' -Destination $destination `
                -SkipModuleVersionCheck } |
            Should -Throw '*Git submodule*'
    }
}
