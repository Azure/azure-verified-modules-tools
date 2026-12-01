#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

Describe 'Integration: Terraform monorepo docs with pinned terraform-docs' -Tag Integration -Skip:($env:AVM_OFFLINE -eq '1') {
    BeforeAll {
        $script:repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
        Import-Module (Join-Path $script:repoRoot 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force
    }

    AfterAll {
        Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
    }

    Context '<Name>' -ForEach (@(
            @{ Name = 'terraform-azure-avm-res-mock' }
        ) | Where-Object {
            -not $env:AVM_INTEGRATION_FIXTURE -or
            $_.Name -ceq $env:AVM_INTEGRATION_FIXTURE
        }) {
        It 'renders metadata and JSON-only example through target-relative packaged fragments' {
            $root = Join-Path $TestDrive 'repository'
            $module = Join-Path $root 'tf' 'ptn' 'example-repo'
            $example = Join-Path $module 'examples' 'json-only'
            New-Item -ItemType Directory -Path $example -Force | Out-Null
            @'
{
  "avm-ptn-example-repo": {
    "path": "tf/ptn/example-repo",
    "repository": "Azure/terraform-azurerm-avm-ptn-example-repo",
    "registryAddress": "Azure/avm-ptn-example-repo/azurerm"
  }
}
'@ | Set-Content -LiteralPath (Join-Path $root 'tf' 'module-map.json') -Encoding utf8NoBOM
            @'
{
  "moduleDisplayName": "Pinned docs module",
  "moduleDescription": "Generated from metadata.",
  "canonicalType": "example",
  "owners": ["owner"]
}
'@ | Set-Content -LiteralPath (Join-Path $module 'metadata.json') -Encoding utf8NoBOM
            Set-Content -LiteralPath (Join-Path $module 'main.tf') `
                -Value 'variable "name" { type = string }' -Encoding utf8NoBOM
            Set-Content -LiteralPath (Join-Path $module 'README.md') `
                -Value "<!-- BEGIN_TF_DOCS -->`n<!-- END_TF_DOCS -->`n" -Encoding utf8NoBOM
            Set-Content -LiteralPath (Join-Path $example 'main.tf.json') `
                -Value '{"variable":{"name":{"type":"string"}}}' -Encoding utf8NoBOM
            [IO.File]::WriteAllText(
                (Join-Path $example '_header.md'),
                "# JSON-only example`n",
                [Text.UTF8Encoding]::new($false))
            Set-Content -LiteralPath (Join-Path $example 'README.md') `
                -Value "<!-- BEGIN_TF_DOCS -->`n<!-- END_TF_DOCS -->`n" -Encoding utf8NoBOM

            $result = Invoke-AvmDocs -Path $module -Ecosystem terraform `
                -SkipModuleVersionCheck

            $result.Status | Should -Be 'pass'
            $result.FilesProcessed | Should -Be 2
            $readme = Get-Content -LiteralPath (Join-Path $module 'README.md') -Raw
            $readme | Should -Match '# Pinned docs module'
            $readme | Should -Match 'Generated from metadata.'
            $exampleReadme = Get-Content -LiteralPath (Join-Path $example 'README.md') -Raw
            $exampleReadme | Should -Match '# JSON-only example'
            $exampleReadme | Should -Match '```json'
            $exampleReadme | Should -Match '"variable"'
            @(Get-ChildItem -LiteralPath $module -Recurse -Directory -Force |
                    Where-Object Name -Like '.avm-docs-*') | Should -HaveCount 0
        }

        It 'rejects local JSON module sources that use omitted workflow projection paths' {
            $root = Join-Path $TestDrive 'omitted-projection'
            $module = Join-Path $root 'tf' 'ptn' 'projection'
            $local = Join-Path $module '.github' 'local'
            New-Item -ItemType Directory -Path $local -Force | Out-Null
            & git -C $root init --quiet -b main
            @'
{
  "avm-ptn-projection": {
    "path": "tf/ptn/projection",
    "repository": "Azure/terraform-azurerm-avm-ptn-projection",
    "registryAddress": "Azure/avm-ptn-projection/azurerm"
  }
}
'@ | Set-Content -LiteralPath (Join-Path $root 'tf' 'module-map.json') -Encoding utf8NoBOM
            Set-Content -LiteralPath (Join-Path $module 'README.md') `
                -Value '# Projection' -Encoding utf8NoBOM
            @'
{
  "module": {
    "local": {
      "source": ".\\\\github\\\\local"
    }
  }
}
'@ | Set-Content -LiteralPath (Join-Path $module 'main.tf.json') -Encoding utf8NoBOM
            Set-Content -LiteralPath (Join-Path $local 'main.tf') `
                -Value 'variable "name" {}' -Encoding utf8NoBOM

            { Export-AvmTerraformModule -Root $root -ModulePath 'tf/ptn/projection' `
                    -Destination (Join-Path $TestDrive 'projection-export') `
                    -SkipModuleVersionCheck } | Should -Throw '*exported projection*'
        }

        It 'accepts a projected Windows-spelled JSON local module source' {
            $root = Join-Path $TestDrive 'projected-local'
            $module = Join-Path $root 'tf' 'ptn' 'projected'
            $local = Join-Path $module 'modules' 'child'
            New-Item -ItemType Directory -Path $local -Force | Out-Null
            & git -C $root init --quiet -b main
            @'
{
  "avm-ptn-projected": {
    "path": "tf/ptn/projected",
    "repository": "Azure/terraform-azurerm-avm-ptn-projected",
    "registryAddress": "Azure/avm-ptn-projected/azurerm"
  }
}
'@ | Set-Content -LiteralPath (Join-Path $root 'tf' 'module-map.json') -Encoding utf8NoBOM
            Set-Content -LiteralPath (Join-Path $module 'README.md') `
                -Value '# Projected' -Encoding utf8NoBOM
            @'
{
  "module": {
    "child": {
      "source": ".\\\\modules\\\\child"
    }
  }
}
'@ | Set-Content -LiteralPath (Join-Path $module 'main.tf.json') -Encoding utf8NoBOM
            Set-Content -LiteralPath (Join-Path $local 'main.tf') `
                -Value 'variable "name" {}' -Encoding utf8NoBOM

            $result = Export-AvmTerraformModule -Root $root -ModulePath 'tf/ptn/projected' `
                -Destination (Join-Path $TestDrive 'projected-export') `
                -SkipModuleVersionCheck

            Test-Path -LiteralPath (Join-Path $result.Destination 'modules' 'child' 'main.tf') |
                Should -BeTrue
        }
    }
}
