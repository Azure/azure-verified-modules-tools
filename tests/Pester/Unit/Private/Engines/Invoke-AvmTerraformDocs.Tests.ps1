#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $script:moduleRoot = Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..' '..' 'src' 'Avm.Authoring')
    Import-Module (Join-Path $script:moduleRoot 'Avm.Authoring.psd1') -Force
    $null = InModuleScope 'Avm.Authoring' {
        Import-AvmPowerShellModule -Name 'powershell-yaml'
    }
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-AvmTerraformDocs' {
    BeforeEach {
        $script:moduleDir = Join-Path $TestDrive ("tf-mod-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:moduleDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'main.tf') -Value 'variable "x" {}' -Encoding utf8
        $script:readme = Join-Path $script:moduleDir 'README.md'
        Set-Content -LiteralPath $script:readme -Value "# my-module`n`n<!-- BEGIN_TF_DOCS -->`n<!-- END_TF_DOCS -->`n" -Encoding utf8

        $script:context = [pscustomobject][ordered]@{
            Kind      = 'terraform-module-repo'
            Root      = $script:moduleDir
            Ecosystem = 'terraform'
            Source    = 'path-heuristic'
        }
    }

    It 'rejects a non-terraform context' {
        $bicepCtx = [pscustomobject][ordered]@{
            Kind = 'bicep-module'; Root = $TestDrive; Ecosystem = 'bicep'; Source = 'path-heuristic'
        }
        {
            InModuleScope 'Avm.Authoring' -Parameters @{ C = $bicepCtx } {
                param($C)
                Invoke-AvmTerraformDocs -Context $C
            }
        } | Should -Throw -ExceptionType ([System.ArgumentException])
    }

    It 'invokes terraform-docs in inject mode and reports README as changed when it mutates' {
        $ctx = $script:context
        $readme = $script:readme
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx; R = $readme } {
            param($C, $R)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform-docs'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform-docs'
                }
            }
            Mock Invoke-AvmProcess {
                param($FilePath, $ArgumentList, $WorkingDirectory)
                Add-Content -LiteralPath $R -Value "`n| name | description |`n|------|-------------|`n| x | something |`n"
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformDocs -Context $C
        }
        $result.Status         | Should -Be 'pass'
        $result.Engine         | Should -Be 'terraform'
        $result.Tool           | Should -Be 'terraform-docs/test'
        $result.FilesProcessed | Should -Be 1
        $result.Changed        | Should -Be @('README.md')

        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -eq 'markdown' -and `
                    $ArgumentList[1] -eq 'table' -and `
                    $ArgumentList -contains '--output-file' -and `
                    $ArgumentList -contains '--output-mode' -and `
                    $ArgumentList -contains 'inject'
            }
        }
    }

    It 'reports an empty Changed array when terraform-docs leaves README untouched' {
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform-docs'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform-docs'
                }
            }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Invoke-AvmTerraformDocs -Context $C
        }
        $result.Status  | Should -Be 'pass'
        $result.Changed | Should -BeNullOrEmpty
    }

    It 'throws AvmProcessException when terraform-docs exits non-zero' {
        $ctx = $script:context
        $err = $null
        try {
            InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
                param($C)
                Mock Resolve-AvmTool {
                    [pscustomobject]@{
                        Name = 'terraform-docs'; Version = 'test'; Platform = 'linux-amd64'
                        Source = 'cache'; Path = '/fake/terraform-docs'
                    }
                }
                Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 2; StdOut = ''; StdErr = 'no inject markers' } }
                Invoke-AvmTerraformDocs -Context $C
            }
        }
        catch {
            $err = $_.Exception
        }
        $err                | Should -Not -BeNullOrEmpty
        $err.GetType().Name | Should -Be 'AvmProcessException'
        $err.Message        | Should -Match 'no inject markers'
    }

    It 'honours a root .terraform-docs.yml via --config instead of the table fallback' {
        Set-Content -LiteralPath (Join-Path $script:moduleDir '.terraform-docs.yml') `
            -Value 'formatter: "markdown document"' -Encoding utf8
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform-docs'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform-docs'
                }
            }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Invoke-AvmTerraformDocs -Context $C
        }
        $result.Status         | Should -Be 'pass'
        $result.FilesProcessed | Should -Be 1

        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -eq '--config' -and `
                    $ArgumentList[1] -eq '.terraform-docs.yml' -and `
                    $ArgumentList[-1] -eq '.' -and `
                ($ArgumentList -notcontains 'markdown')
            }
        }
    }

    It 'documents the root and each example when examples carry a shared config' {
        Set-Content -LiteralPath (Join-Path $script:moduleDir '.terraform-docs.yml') `
            -Value 'formatter: "markdown document"' -Encoding utf8
        $examplesDir = Join-Path $script:moduleDir 'examples'
        New-Item -ItemType Directory -Path $examplesDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $examplesDir '.terraform-docs.yml') `
            -Value 'formatter: "markdown document"' -Encoding utf8
        $defaultDir = Join-Path $examplesDir 'default'
        New-Item -ItemType Directory -Path $defaultDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $defaultDir 'main.tf') -Value 'variable "y" {}' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $defaultDir 'README.md') `
            -Value "<!-- BEGIN_TF_DOCS -->`n<!-- END_TF_DOCS -->`n" -Encoding utf8

        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform-docs'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform-docs'
                }
            }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Invoke-AvmTerraformDocs -Context $C
        }
        $result.FilesProcessed | Should -Be 2

        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmProcess -Exactly 2
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -eq '--config' -and $ArgumentList[-1] -match 'default$'
            }
        }
    }

    It 'does not walk examples when examples has no .terraform-docs.yml' {
        Set-Content -LiteralPath (Join-Path $script:moduleDir '.terraform-docs.yml') `
            -Value 'formatter: "markdown document"' -Encoding utf8
        $defaultDir = Join-Path $script:moduleDir 'examples' 'default'
        New-Item -ItemType Directory -Path $defaultDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $defaultDir 'main.tf') -Value 'variable "y" {}' -Encoding utf8

        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform-docs'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform-docs'
                }
            }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Invoke-AvmTerraformDocs -Context $C
        }
        $result.FilesProcessed | Should -Be 1
    }

    It 'skips an example subdirectory that has no .tf files' {
        Set-Content -LiteralPath (Join-Path $script:moduleDir '.terraform-docs.yml') `
            -Value 'formatter: "markdown document"' -Encoding utf8
        $examplesDir = Join-Path $script:moduleDir 'examples'
        New-Item -ItemType Directory -Path $examplesDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $examplesDir '.terraform-docs.yml') `
            -Value 'formatter: "markdown document"' -Encoding utf8
        $emptyDir = Join-Path $examplesDir 'empty'
        New-Item -ItemType Directory -Path $emptyDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $emptyDir 'README.md') -Value 'no tf here' -Encoding utf8
        $realDir = Join-Path $examplesDir 'real'
        New-Item -ItemType Directory -Path $realDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $realDir 'main.tf') -Value 'variable "z" {}' -Encoding utf8

        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform-docs'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform-docs'
                }
            }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Invoke-AvmTerraformDocs -Context $C
        }
        $result.FilesProcessed | Should -Be 2

        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmProcess -Exactly 0 -ParameterFilter {
                $ArgumentList[-1] -match 'empty$'
            }
        }
    }

    It 'documents submodules when modules carry a shared config' {
        Set-Content -LiteralPath (Join-Path $script:moduleDir '.terraform-docs.yml') `
            -Value 'formatter: "markdown document"' -Encoding utf8
        $modulesDir = Join-Path $script:moduleDir 'modules'
        New-Item -ItemType Directory -Path $modulesDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $modulesDir '.terraform-docs.yml') `
            -Value 'formatter: "markdown document"' -Encoding utf8
        $subDir = Join-Path $modulesDir 'subnet'
        New-Item -ItemType Directory -Path $subDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $subDir 'main.tf') -Value 'variable "s" {}' -Encoding utf8

        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform-docs'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform-docs'
                }
            }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Invoke-AvmTerraformDocs -Context $C
        }
        $result.FilesProcessed | Should -Be 2

        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -eq '--config' -and $ArgumentList[-1] -match 'subnet$'
            }
        }
    }

    It 'packages deterministic monorepo fragments while preserving authored details' {
        $metadata = @{
            '$schema'         = 'fixture'
            moduleDisplayName = 'Example module'
            moduleDescription = 'Standard generated introduction.'
            canonicalType     = 'example'
            owners            = @('owner')
        } | ConvertTo-Json -Depth 5
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'metadata.json') `
            -Value $metadata -Encoding utf8NoBOM
        $legacyHeader = @'
# Example module

Standard generated introduction.

## Module-specific details

Keep this authored section.
'@
        [IO.File]::WriteAllText(
            (Join-Path $script:moduleDir '_header.md'),
            $legacyHeader + "`n",
            [Text.UTF8Encoding]::new($false))
        [IO.File]::WriteAllText(
            (Join-Path $script:moduleDir 'README.notes.md'),
            "## Important note`n`nKeep this sidecar.`n",
            [Text.UTF8Encoding]::new($false))
        [IO.File]::WriteAllText(
            (Join-Path $script:moduleDir '_footer.md'),
            "## Custom legal notice`n`nKeep this notice.`n",
            [Text.UTF8Encoding]::new($false))
        $ctx = [pscustomobject]@{
            Kind = 'terraform-monorepo-module'; Root = $script:moduleDir
            Ecosystem = 'terraform'; Scope = 'ptn'
        }

        Mock Get-AvmTerraformMonorepoModule -ModuleName Avm.Authoring { @{ ModulePath = 'tf/res/storage/storage-account' } }
        $first = InModuleScope 'Avm.Authoring' -Parameters @{
            T = $script:moduleDir
        } {
            param($T)
            Initialize-AvmTerraformDocsMonorepoTarget `
                -Target $T -TargetKind root
        }
        $second = InModuleScope 'Avm.Authoring' -Parameters @{
            T = $script:moduleDir
        } {
            param($T)
            Initialize-AvmTerraformDocsMonorepoTarget `
                -Target $T -TargetKind root
        }

        $first.Header | Should -BeExactly $second.Header
        $first.Footer | Should -BeExactly $second.Footer
        ([regex]::Matches($first.Header, '# Example module')).Count | Should -Be 1
        $first.Header | Should -Match 'Standard generated introduction.'
        $releaseLink = '[Release notes](https://github.com/Azure/avm/releases?q=%22tf%2Fres%2Fstorage%2Fstorage-account%2F%22)'
        ([regex]::Matches($first.Header, [regex]::Escape($releaseLink))).Count | Should -Be 1
        $first.Header | Should -Match 'Module-specific details'
        $first.Header | Should -Match 'Important note'
        $first.Footer | Should -Match 'Custom legal notice'
        $first.Footer | Should -Match 'Data Collection'
        (Get-Content -LiteralPath $first.Config -Raw) | Should -Match 'header-from: "\.avm-docs-[^/"]+/header\.md"'
        (Get-Content -LiteralPath $first.Config -Raw) | Should -Not -Match '__AVM_HEADER__'
        Remove-Item -LiteralPath $first.StageDirectory -Recurse -Force -ProgressAction SilentlyContinue
        Remove-Item -LiteralPath $second.StageDirectory -Recurse -Force -ProgressAction SilentlyContinue
    }

    It 'keeps a legacy footer verbatim when it already contains the standard footer' {
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'metadata.json') -Value (@{
                moduleDisplayName = 'Combined footer'
                moduleDescription = 'Mapped description.'
                canonicalType     = 'example'
                owners            = @('owner')
            } | ConvertTo-Json -Depth 5) -Encoding utf8NoBOM
        $standard = Get-Content -LiteralPath (
            Join-Path $script:moduleRoot 'Resources' 'terraform' 'docs' 'footer.md'
        ) -Raw
        $combined = "## Module legal notice`n`nKeep me.`n`n$standard"
        [IO.File]::WriteAllText(
            (Join-Path $script:moduleDir '_footer.md'),
            $combined.Trim() + "`n",
            [Text.UTF8Encoding]::new($false))
        $ctx = [pscustomobject]@{
            Kind = 'terraform-monorepo-module'; Root = $script:moduleDir
            Ecosystem = 'terraform'; Scope = 'ptn'
        }

        $rendered = InModuleScope 'Avm.Authoring' -Parameters @{
            T = $script:moduleDir
        } {
            param($T)
            Initialize-AvmTerraformDocsMonorepoTarget `
                -Target $T -TargetKind root
        }
        try {
            $rendered.Footer | Should -BeExactly ($combined.Trim() + "`n")
            ([regex]::Matches($rendered.Footer, '## Data Collection')).Count | Should -Be 1
        }
        finally {
            Remove-Item -LiteralPath $rendered.StageDirectory -Recurse -Force `
                -ProgressAction SilentlyContinue
        }
    }

    It 'documents mapped roots, examples, and submodules with packaged configs and removes staging' {
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'metadata.json') -Value (@{
                moduleDisplayName = 'Mapped module'
                moduleDescription = 'Mapped description.'
                canonicalType     = 'example'
                owners            = @('owner')
            } | ConvertTo-Json -Depth 5) -Encoding utf8NoBOM
        foreach ($relative in @('examples/defaults', 'modules/child')) {
            $directory = Join-Path $script:moduleDir $relative
            New-Item -ItemType Directory -Path $directory -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $directory 'main.tf') `
                -Value 'variable "x" {}' -Encoding utf8NoBOM
            [IO.File]::WriteAllText(
                (Join-Path $directory '_header.md'),
                "# $relative`n`nAuthored description.`n",
                [Text.UTF8Encoding]::new($false))
            Set-Content -LiteralPath (Join-Path $directory 'README.md') `
                -Value "<!-- BEGIN_TF_DOCS -->`n<!-- END_TF_DOCS -->`n" -Encoding utf8NoBOM
        }
        $ctx = [pscustomobject]@{
            Kind = 'terraform-monorepo-module'; Root = $script:moduleDir
            Ecosystem = 'terraform'; Scope = 'ptn'
        }
        $stagedConfigPaths = [System.Collections.Generic.List[string]]::new()

        $result = InModuleScope 'Avm.Authoring' -Parameters @{
            C = $ctx; P = $stagedConfigPaths
        } {
            param($C, $P)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform-docs'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform-docs'
                }
            }
            Mock Invoke-AvmProcess {
                param($ArgumentList, $WorkingDirectory)
                if ($ArgumentList[0] -ceq '--config') {
                    $configPath = if ([IO.Path]::IsPathRooted($ArgumentList[1])) {
                        $ArgumentList[1]
                    }
                    else {
                        Join-Path $WorkingDirectory $ArgumentList[1]
                    }
                    $P.Add($configPath)
                    Test-Path -LiteralPath $configPath -PathType Leaf |
                        Should -BeTrue
                }
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformDocs -Context $C
        }

        $result.FilesProcessed | Should -Be 3
        $stagedConfigPaths | Should -HaveCount 3
        foreach ($path in $stagedConfigPaths) {
            Test-Path -LiteralPath $path | Should -BeFalse
        }
    }

    It 'uses main.tf.json for a JSON-only mapped example' {
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'metadata.json') -Value (@{
                moduleDisplayName = 'Mapped module'
                moduleDescription = 'Mapped description.'
                canonicalType     = 'example'
                owners            = @('owner')
            } | ConvertTo-Json -Depth 5) -Encoding utf8NoBOM
        $example = Join-Path $script:moduleDir 'examples' 'json-only'
        New-Item -ItemType Directory -Path $example -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $example 'main.tf.json') `
            -Value '{"variable":{"name":{"type":"string"}}}' -Encoding utf8NoBOM
        [IO.File]::WriteAllText(
            (Join-Path $example '_header.md'),
            "# JSON-only example`n",
            [Text.UTF8Encoding]::new($false))
        $ctx = [pscustomobject]@{
            Kind = 'terraform-monorepo-module'; Root = $script:moduleDir
            Ecosystem = 'terraform'; Scope = 'ptn'
        }

        $config = InModuleScope 'Avm.Authoring' -Parameters @{ E = $example } {
            param($E)
            Initialize-AvmTerraformDocsMonorepoTarget `
                -Target $E -TargetKind example
        }
        try {
            $text = Get-Content -LiteralPath $config.Config -Raw
            $text | Should -Match '```json'
            $text | Should -Match '\{\{ include "main\.tf\.json" \}\}'
            $text | Should -Not -Match '__AVM_EXAMPLE_'
        }
        finally {
            Remove-Item -LiteralPath $config.StageDirectory -Recurse -Force `
                -ProgressAction SilentlyContinue
        }
    }

    It 'fails with one Issue per stale README in drift mode' {
        $ctx = $script:context
        $readme = $script:readme
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx; R = $readme } {
            param($C, $R)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform-docs'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform-docs'
                }
            }
            Mock Invoke-AvmProcess {
                Add-Content -LiteralPath $R -Value "`n| name | description |`n"
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformDocs -Context $C -CheckDrift
        }
        $result.Status | Should -Be 'fail'
        $result.Issues.Count | Should -Be 1
        $result.Issues[0].File | Should -Be 'README.md'
        $result.Issues[0].Code | Should -Be 'avm.tf.docs-drift'
        $result.Issues[0].Severity | Should -Be 'error'
        $result.Issues[0].Message | Should -Match 'avm docs'
    }

    It 'snapshots and restores the configured mapped output when OutputFile is overridden' {
        $metadata = @{
            moduleDisplayName = 'Mapped output'
            moduleDescription = 'Mapped output description.'
            canonicalType     = 'example'
            owners            = @('owner')
        } | ConvertTo-Json -Depth 5
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'metadata.json') `
            -Value $metadata -Encoding utf8NoBOM
        $readme = Join-Path $script:moduleDir 'README.md'
        $custom = Join-Path $script:moduleDir 'CUSTOM.md'
        Set-Content -LiteralPath $readme -Value 'readme-original' -Encoding utf8NoBOM
        Set-Content -LiteralPath $custom -Value 'custom-original' -Encoding utf8NoBOM
        $readmeBefore = [IO.File]::ReadAllBytes($readme)
        $customBefore = [IO.File]::ReadAllBytes($custom)
        $ctx = [pscustomobject]@{
            Kind = 'terraform-monorepo-module'; Root = $script:moduleDir
            Ecosystem = 'terraform'; Scope = 'ptn'
        }

        $result = InModuleScope 'Avm.Authoring' -Parameters @{
            C = $ctx; D = $script:moduleDir
        } {
            param($C, $D)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform-docs'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform-docs'
                }
            }
            Mock Invoke-AvmProcess {
                param($ArgumentList, $WorkingDirectory)
                $config = if ([IO.Path]::IsPathRooted($ArgumentList[1])) {
                    $ArgumentList[1]
                }
                else {
                    Join-Path $WorkingDirectory $ArgumentList[1]
                }
                $ArgumentList | Should -Contain '--output-file'
                $ArgumentList | Should -Contain 'CUSTOM.md'
                Set-Content -LiteralPath (Join-Path $D 'CUSTOM.md') `
                    -Value 'custom-generated' -Encoding utf8NoBOM
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformDocs -Context $C -OutputFile 'CUSTOM.md' `
                -OverrideOutputFile -CheckDrift
        }

        $result.Status | Should -Be 'fail'
        $result.Changed | Should -Be @('CUSTOM.md')
        [Convert]::ToBase64String([IO.File]::ReadAllBytes($custom)) |
            Should -BeExactly ([Convert]::ToBase64String($customBefore))
        [Convert]::ToBase64String([IO.File]::ReadAllBytes($readme)) |
            Should -BeExactly ([Convert]::ToBase64String($readmeBefore))
    }

    It 'preserves a retained config output when no explicit output override is supplied' {
        @'
formatter: "markdown document"
output:
  file: "REFERENCE.md"
  mode: replace
'@ | Set-Content -LiteralPath (Join-Path $script:moduleDir '.terraform-docs.yml') -Encoding utf8NoBOM
        $context = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $context } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform-docs'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform-docs'
                }
            }
            Mock Invoke-AvmProcess {
                Set-Content -LiteralPath (Join-Path $C.Root 'REFERENCE.md') `
                    -Value 'generated' -Encoding utf8NoBOM
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformDocs -Context $C -CheckDrift
        }

        $result.Changed | Should -Be @('REFERENCE.md')
        Test-Path -LiteralPath (Join-Path $script:moduleDir 'REFERENCE.md') | Should -BeFalse
    }

    It 'uses inline YAML output.file for the renderer and drift snapshot' {
        @'
formatter: "markdown document"
output: { file: CUSTOM.md, mode: replace }
'@ | Set-Content -LiteralPath (Join-Path $script:moduleDir '.terraform-docs.yml') -Encoding utf8NoBOM
        $custom = Join-Path $script:moduleDir 'CUSTOM.md'
        Set-Content -LiteralPath $custom -Value 'original' -Encoding utf8NoBOM
        $before = [IO.File]::ReadAllBytes($custom)
        $ctx = $script:context

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform-docs'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform-docs'
                }
            }
            Mock Invoke-AvmProcess {
                Set-Content -LiteralPath (Join-Path $C.Root 'CUSTOM.md') `
                    -Value 'generated' -Encoding utf8NoBOM
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformDocs -Context $C -CheckDrift
        }

        $result.Changed | Should -Be @('CUSTOM.md')
        [Convert]::ToBase64String([IO.File]::ReadAllBytes($custom)) |
            Should -BeExactly ([Convert]::ToBase64String($before))
    }

    It 'cleans mapped docs staging when inline output setup fails' {
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'metadata.json') -Value (@{
                moduleDisplayName = 'Cleanup failure'
                moduleDescription = 'Cleanup description.'
                canonicalType = 'example'
                owners = @('owner')
            } | ConvertTo-Json -Depth 5) -Encoding utf8NoBOM
        @'
formatter: "markdown document"
output: { file: ../unsafe.md, mode: replace }
'@ | Set-Content -LiteralPath (Join-Path $script:moduleDir '.terraform-docs.yml') -Encoding utf8NoBOM

        { InModuleScope 'Avm.Authoring' -Parameters @{ T = $script:moduleDir } {
                param($T)
                Initialize-AvmTerraformDocsMonorepoTarget -Target $T -TargetKind root
            } } | Should -Throw '*safe relative path*'
        @(Get-ChildItem -LiteralPath $script:moduleDir -Directory -Force |
                Where-Object Name -Like '.avm-docs-*') | Should -HaveCount 0
    }

    It 'uses the first deterministic Terraform source when main files are absent' {
        Set-Content -LiteralPath (Join-Path $script:moduleDir 'metadata.json') -Value (@{
                moduleDisplayName = 'Fallback source'
                moduleDescription = 'Fallback description.'
                canonicalType = 'example'
                owners = @('owner')
            } | ConvertTo-Json -Depth 5) -Encoding utf8NoBOM
        $example = Join-Path $script:moduleDir 'examples' 'fallback'
        New-Item -ItemType Directory -Path $example -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $example 'z.tf') -Value 'variable "z" {}' -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $example 'a.tf') -Value 'variable "a" {}' -Encoding utf8NoBOM
        [IO.File]::WriteAllText(
            (Join-Path $example '_header.md'),
            "# Fallback`n",
            [Text.UTF8Encoding]::new($false))

        $config = InModuleScope 'Avm.Authoring' -Parameters @{ E = $example } {
            param($E)
            Initialize-AvmTerraformDocsMonorepoTarget -Target $E -TargetKind example
        }
        try {
            $text = Get-Content -LiteralPath $config.Config -Raw
            $text | Should -Match '\{\{ include "a\.tf" \}\}'
        }
        finally {
            Remove-Item -LiteralPath $config.StageDirectory -Recurse -Force `
                -ProgressAction SilentlyContinue
        }
    }

    It 'passes with no Issues in drift mode when the README is already current' {
        $ctx = $script:context
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx } {
            param($C)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform-docs'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform-docs'
                }
            }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            Invoke-AvmTerraformDocs -Context $C -CheckDrift
        }
        $result.Status | Should -Be 'pass'
        $result.Issues.Count | Should -Be 0
    }

    It 'leaves the README byte-identical after a drift-mode run that found drift' {
        $ctx = $script:context
        $readme = $script:readme
        $originalBytes = [System.IO.File]::ReadAllBytes($readme)

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx; R = $readme } {
            param($C, $R)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform-docs'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform-docs'
                }
            }
            Mock Invoke-AvmProcess {
                Add-Content -LiteralPath $R -Value "`n| name | description |`n"
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformDocs -Context $C -CheckDrift
        }

        $result.Status | Should -Be 'fail'
        [System.IO.File]::ReadAllBytes($readme) | Should -Be $originalBytes
    }

    It 'removes a README that drift mode created' {
        $ctx = $script:context
        $readme = $script:readme
        Remove-Item -LiteralPath $readme -Force

        $null = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx; R = $readme } {
            param($C, $R)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform-docs'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform-docs'
                }
            }
            Mock Invoke-AvmProcess {
                Set-Content -LiteralPath $R -Value 'generated' -Encoding utf8
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformDocs -Context $C -CheckDrift
        }

        Test-Path -LiteralPath $readme | Should -BeFalse
    }

    It 'restores the README even when terraform-docs fails part-way through' {
        $ctx = $script:context
        $readme = $script:readme
        $originalBytes = [System.IO.File]::ReadAllBytes($readme)

        {
            InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx; R = $readme } {
                param($C, $R)
                Mock Resolve-AvmTool {
                    [pscustomobject]@{
                        Name = 'terraform-docs'; Version = 'test'; Platform = 'linux-amd64'
                        Source = 'cache'; Path = '/fake/terraform-docs'
                    }
                }
                Mock Invoke-AvmProcess {
                    Add-Content -LiteralPath $R -Value "`nhalf-written"
                    [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'boom' }
                }
                Invoke-AvmTerraformDocs -Context $C -CheckDrift
            }
        } | Should -Throw

        [System.IO.File]::ReadAllBytes($readme) | Should -Be $originalBytes
    }

    It 'still rewrites the README when drift mode is off' {
        $ctx = $script:context
        $readme = $script:readme
        $originalBytes = [System.IO.File]::ReadAllBytes($readme)

        $null = InModuleScope 'Avm.Authoring' -Parameters @{ C = $ctx; R = $readme } {
            param($C, $R)
            Mock Resolve-AvmTool {
                [pscustomobject]@{
                    Name = 'terraform-docs'; Version = 'test'; Platform = 'linux-amd64'
                    Source = 'cache'; Path = '/fake/terraform-docs'
                }
            }
            Mock Invoke-AvmProcess {
                Add-Content -LiteralPath $R -Value "`n| name | description |`n"
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Invoke-AvmTerraformDocs -Context $C
        }

        [System.IO.File]::ReadAllBytes($readme) | Should -Not -Be $originalBytes
    }
}