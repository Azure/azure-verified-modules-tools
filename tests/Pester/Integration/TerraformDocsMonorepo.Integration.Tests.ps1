#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

Describe 'Integration: Terraform monorepo docs with pinned terraform-docs' -Tag Integration -Skip:($env:AVM_OFFLINE -eq '1') {
    BeforeAll {
        $script:repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
        Import-Module (Join-Path $script:repoRoot 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force

        function Set-TestTerraformMonorepoMetadata {
            param(
                [Parameter(Mandatory)][string] $RepositoryRoot,
                [Parameter(Mandatory)][string] $ModulePath,
                [string] $DisplayName = 'Example module',
                [string] $Description = 'Example module description.'
            )

            $moduleId = 'avm-ptn-' + (($ModulePath -split '/')[2])
            $moduleRoot = Join-Path $RepositoryRoot $ModulePath
            New-Item -ItemType Directory -Path $moduleRoot -Force | Out-Null
            @{
                '$schema' = 'https://raw.githubusercontent.com/Azure/azure-verified-modules-tools/main/src/Avm.Authoring/Resources/Schemas/v1/avm-module-metadata.schema.json'
                moduleDisplayName = $DisplayName
                moduleDescription = $Description
                canonicalType = 'example/module'
                owners = @()
                telemetryIdPrefix = '46d3xtrf.ptn.a1b2c3d'
                moduleId = $moduleId
                repository = "Azure/terraform-azurerm-$moduleId"
                registryAddress = "Azure/$moduleId/azurerm"
            } | ConvertTo-Json -Depth 10 |
                Set-Content -LiteralPath (Join-Path $moduleRoot 'metadata.json') -Encoding utf8NoBOM
        }

        function Complete-TestGitTree {
            param([Parameter(Mandatory)][string] $Root)

            & git -C $Root config user.name 'AVM Integration Tests'
            & git -C $Root config user.email 'avm-integration-tests@example.invalid'
            & git -C $Root add --all
            & git -C $Root commit --quiet -m 'Fixture module'
        }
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
            Set-TestTerraformMonorepoMetadata -RepositoryRoot $root `
                -ModulePath 'tf/ptn/example-repo' -DisplayName 'Pinned docs module' `
                -Description 'Generated from metadata.'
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
            Set-TestTerraformMonorepoMetadata -RepositoryRoot $root `
                -ModulePath 'tf/ptn/projection'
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
            Complete-TestGitTree -Root $root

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
            Set-TestTerraformMonorepoMetadata -RepositoryRoot $root `
                -ModulePath 'tf/ptn/projected'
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
            Complete-TestGitTree -Root $root

            $result = Export-AvmTerraformModule -Root $root -ModulePath 'tf/ptn/projected' `
                -Destination (Join-Path $TestDrive 'projected-export') `
                -SkipModuleVersionCheck

            Test-Path -LiteralPath (Join-Path $result.Destination 'modules' 'child' 'main.tf') |
                Should -BeTrue
        }

        It 'accepts an example module source that resolves to the exported projection root' {
            $root = Join-Path $TestDrive 'projection-root-reference'
            $module = Join-Path $root 'tf' 'ptn' 'root-reference'
            $example = Join-Path $module 'examples' 'root'
            New-Item -ItemType Directory -Path $example -Force | Out-Null
            & git -C $root init --quiet -b main
            Set-TestTerraformMonorepoMetadata -RepositoryRoot $root `
                -ModulePath 'tf/ptn/root-reference'
            Set-Content -LiteralPath (Join-Path $module 'README.md') -Value '# Root reference' -Encoding utf8NoBOM
            Set-Content -LiteralPath (Join-Path $module 'main.tf') -Value 'variable "name" {}' -Encoding utf8NoBOM
            @'
{
  "module": {
    "root": {
      "source": "../.."
    }
  }
}
'@ | Set-Content -LiteralPath (Join-Path $example 'main.tf.json') -Encoding utf8NoBOM
            Complete-TestGitTree -Root $root

            $result = Export-AvmTerraformModule -Root $root -ModulePath 'tf/ptn/root-reference' `
                -Destination (Join-Path $TestDrive 'root-reference-export') `
                -SkipModuleVersionCheck

            Test-Path -LiteralPath (Join-Path $result.Destination 'main.tf') | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $result.Destination 'examples' 'root' 'main.tf.json') |
                Should -BeTrue
        }

        It 'renders inline output YAML and a non-main Terraform example source' {
            $root = Join-Path $TestDrive 'inline-output'
            $module = Join-Path $root 'tf' 'ptn' 'inline-output'
            $example = Join-Path $module 'examples' 'named'
            New-Item -ItemType Directory -Path $example -Force | Out-Null
            Set-TestTerraformMonorepoMetadata -RepositoryRoot $root `
                -ModulePath 'tf/ptn/inline-output' -DisplayName 'Inline output' `
                -Description 'Inline output description.'
            Set-Content -LiteralPath (Join-Path $module 'main.tf') -Value 'variable "name" {}' -Encoding utf8NoBOM
            Set-Content -LiteralPath (Join-Path $module 'README.md') `
                -Value "<!-- BEGIN_TF_DOCS -->`n<!-- END_TF_DOCS -->`n" -Encoding utf8NoBOM
            [IO.File]::WriteAllText(
                (Join-Path $example '_header.md'),
                "# Named example`n",
                [Text.UTF8Encoding]::new($false))
            Set-Content -LiteralPath (Join-Path $example 'example.tf') `
                -Value 'variable "example" { type = string }' -Encoding utf8NoBOM
            Set-Content -LiteralPath (Join-Path $example 'README.md') `
                -Value "<!-- BEGIN_TF_DOCS -->`n<!-- END_TF_DOCS -->`n" -Encoding utf8NoBOM
            @'
formatter: "markdown document"
header-from: _header.md
output: { file: CUSTOM.md, mode: replace }
content: |-
  {{ .Header }}

  ```hcl
  {{ include "__AVM_EXAMPLE_SOURCE__" }}
  ```
'@ | Set-Content -LiteralPath (Join-Path $module 'examples' '.terraform-docs.yml') -Encoding utf8NoBOM

            $result = Invoke-AvmDocs -Path $module -Ecosystem terraform `
                -SkipModuleVersionCheck

            $result.FilesProcessed | Should -Be 2
            $custom = Join-Path $example 'CUSTOM.md'
            Test-Path -LiteralPath $custom | Should -BeTrue
            $rendered = Get-Content -LiteralPath $custom -Raw
            $rendered | Should -Match '# Named example'
            $rendered | Should -Match 'variable "example"'
        }

        It 'honors an explicit output override for a legacy inline config' {
            $module = Join-Path $TestDrive 'legacy-inline-output'
            New-Item -ItemType Directory -Path $module -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $module 'main.tf') `
                -Value 'variable "name" { type = string }' -Encoding utf8NoBOM
            Set-Content -LiteralPath (Join-Path $module 'README.md') `
                -Value "<!-- BEGIN_TF_DOCS -->`n<!-- END_TF_DOCS -->`n" -Encoding utf8NoBOM
            @'
formatter: "markdown document"
output: { file: CUSTOM.md, mode: replace }
content: |-
  {{ .Inputs }}
'@ | Set-Content -LiteralPath (Join-Path $module '.terraform-docs.yml') -Encoding utf8NoBOM

            $result = Invoke-AvmDocs -Path $module -Ecosystem terraform `
                -OutputFile 'OVERRIDE.md' -SkipModuleVersionCheck

            $result.Status | Should -Be 'pass'
            Test-Path -LiteralPath (Join-Path $module 'OVERRIDE.md') | Should -BeTrue
            Get-Content -LiteralPath (Join-Path $module 'OVERRIDE.md') -Raw |
                Should -Match 'name'
            Test-Path -LiteralPath (Join-Path $module 'CUSTOM.md') | Should -BeFalse
        }
    }
}
