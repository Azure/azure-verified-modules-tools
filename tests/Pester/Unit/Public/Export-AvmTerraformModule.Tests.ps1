BeforeAll {
    $script:repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    Import-Module (Join-Path $script:repoRoot 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force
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
  "repository": "Azure/terraform-azurerm-avm-ptn-example-repo",
  "registryAddress": "Azure/avm-ptn-example-repo/azurerm"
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
    }

    It 'exports one clean module and keeps local child modules' {
        & git -C $script:source add --all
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
        & git -C $script:source add --all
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
        & git -C $script:source add --all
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
        & git -C $script:source add --all
        $destination = Join-Path $TestDrive 'lfs'

        { Export-AvmTerraformModule -Root $script:source `
                -ModulePath 'tf/ptn/example-repo' -Destination $destination -SkipModuleVersionCheck } |
            Should -Throw '*Git LFS*'
    }
}
