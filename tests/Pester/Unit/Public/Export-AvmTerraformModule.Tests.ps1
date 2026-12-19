BeforeAll {
    $script:repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    Import-Module (Join-Path $script:repoRoot 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force
    $sync = Join-Path $script:repoRoot 'repository-management' 'repository-sync' 'scripts' 'lib'
    . (Join-Path $sync 'AvmPreCommit.ps1')
    . (Join-Path $sync 'RepositoryConfig.ps1')
    $repository = 'Azure/terraform-azurerm-avm-ptn-example-repo'
    $metadata = [pscustomobject]@{
        ModuleId = 'avm-ptn-example-repo'; ModulePath = 'tf/ptn/example-repo'; Repository = $repository
        RegistryAddress = 'Azure/avm-ptn-example-repo/azurerm'
    }
    $migration = Resolve-AvmRepositoryMigration -RepositoryId $metadata.ModuleId `
        -Repository $repository -TerraformModule @($metadata)
    $script:projectionPolicy = Get-AvmPublishingPolicy -Migration $migration

    function New-ExportGitCommit {
        param(
            [Parameter(Mandatory)] [string] $Root,
            [Parameter(Mandatory)] [string] $Message
        )

        & git -C $Root add --all
        & git -C $Root commit --quiet -m $Message
    }

    function Invoke-ProjectionFixture {
        param([string] $Notes, [string] $PreviousCommit, [switch] $InvalidEncoding)

        $tag = 'tf/ptn/example-repo/0.1.4'
        $file = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $bytes = [Text.Encoding]::UTF8.GetBytes($Notes)
        if ($InvalidEncoding) { $bytes += [byte]0xff }
        [IO.File]::WriteAllBytes($file, $bytes)
        & git -C $script:source tag -a $tag --cleanup=verbatim -F $file
        $commit = & git -C $script:source rev-parse HEAD
        $object = & git -C $script:source rev-parse "refs/tags/$tag"
        $argsForProjection = @{
            Root = $script:source; Tag = $tag; TagObject = $object; Commit = $commit; ModulePath = 'tf/ptn/example-repo'
            Destination = "$file-export"; SkipModuleVersionCheck = $true; Policy = $script:projectionPolicy
            PullRequestAuthors = @(@{ Login = 'contributor'; Id = 42 }, @{ Login = 'linked-only' })
        }
        if ($PreviousCommit) { $argsForProjection.PreviousCommit = $PreviousCommit }
        & (Get-Module Avm.Authoring) {
            param($ProjectionParams)
            New-AvmTerraformPublicationProjection @ProjectionParams
        } $argsForProjection
    }
}

AfterAll {
    Get-ChildItem -LiteralPath $TestDrive -Recurse -File -Force |
        Where-Object IsReadOnly | ForEach-Object { $_.IsReadOnly = $false }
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

    It 'renders the module-specific contribution links for sync and publication' {
        $moduleLinkPattern = '\[Azure/avm\]\(https://github\.com/Azure/avm/tree/main/tf/ptn/example-repo\)'
        $guidePattern = 'contributing/terraform-monorepo/'
        foreach ($policy in @($script:projectionPolicy)) {
            $policy.GeneratedFiles['CONTRIBUTING.md'] | Should -Match $moduleLinkPattern
            $policy.GeneratedFiles['CONTRIBUTING.md'] | Should -Match $guidePattern
            $policy.GeneratedFiles['CONTRIBUTING.md'] | Should -Not -Match '\{\{modulePath\}\}'
            {
                $policy.GeneratedFiles['CONTRIBUTING.md'].Replace(
                    'https://github.com/Azure/avm/tree/main/tf/ptn/example-repo',
                    'https://github.com/Azure/avm/tree/main/tf/ptn/incorrect'
                ) | Should -Match $moduleLinkPattern
            } | Should -Throw
        }

        $tools = Join-Path $TestDrive 'reviewed-tools'
        $publishingFiles = Join-Path $tools 'repository-management' 'repository-sync' 'publishing-files'
        $null = New-Item -ItemType Directory -Path $publishingFiles -Force
        Copy-Item -Path (Join-Path $script:repoRoot 'repository-management' 'repository-sync' 'publishing-files' '*') `
            -Destination $publishingFiles
        & git -C $tools init --quiet -b main
        & git -C $tools config user.name 'AVM Policy Tests'
        & git -C $tools config user.email 'avm-policy-tests@example.invalid'
        & git -C $tools add --all
        & git -C $tools commit --quiet -m 'policy'
        $revision = (& git -C $tools rev-parse HEAD).Trim()
        $publicationPolicy = & (Get-Module Avm.Authoring) {
            param($Root, $Revision)
            Get-AvmTerraformPublicationPolicy -ToolsRoot $Root -Revision $Revision `
                -ModulePath 'tf/ptn/example-repo'
        } $tools $revision

        $publicationPolicy.GeneratedFiles['CONTRIBUTING.md'] |
            Should -BeExactly $script:projectionPolicy.GeneratedFiles['CONTRIBUTING.md']
        $publicationPolicy.PolicyBlobs['CONTRIBUTING.md'] |
            Should -BeExactly $script:projectionPolicy.PolicyBlobs['CONTRIBUTING.md']
        $destination = Join-Path $TestDrive 'policy-render'
        $null = New-Item -ItemType Directory -Path $destination -Force
        $null = & (Get-Module Avm.Authoring) {
            param($Destination, $Policy)
            Add-AvmTerraformProjectionPolicy -Destination $Destination -Expected @{} -Policy $Policy
        } $destination $publicationPolicy
        [IO.File]::ReadAllText((Join-Path $destination 'CONTRIBUTING.md')) |
            Should -BeExactly $publicationPolicy.GeneratedFiles['CONTRIBUTING.md']
    }

    It 'exports into the existing directory and keeps a plain relative child module' {
        $destination = Join-Path $TestDrive 'export'
        $null = [IO.Directory]::CreateDirectory($destination)
        if ($IsWindows) {
            [IO.File]::SetAttributes($destination, [IO.FileAttributes]::Hidden)
        }
        else {
            [IO.File]::SetUnixFileMode($destination, [IO.UnixFileMode]'UserRead,UserWrite,UserExecute')
        }
        Mock Read-AvmTerraformConfigurationDocument -ModuleName Avm.Authoring {
            [pscustomobject]@{ Documents = @(@{ module = @{ child = @{ source = './modules/child' } } }) }
        } -ParameterFilter { $Path -ceq $StageRoot }

        $result = Export-AvmTerraformModule -Root $script:source `
            -ModulePath 'tf/ptn/example-repo' -Destination $destination -SkipModuleVersionCheck

        $result.ModuleId | Should -Be 'avm-ptn-example-repo'
        if ($IsWindows) {
            [IO.File]::GetAttributes($destination).HasFlag([IO.FileAttributes]::Hidden) | Should -BeTrue
        }
        else {
            [IO.File]::GetUnixFileMode($destination) |
                Should -Be ([IO.UnixFileMode]'UserRead,UserWrite,UserExecute')
        }
        Should -Invoke Read-AvmTerraformConfigurationDocument -ModuleName Avm.Authoring -ParameterFilter {
            [IO.Path]::GetFileName([IO.Path]::GetDirectoryName($StageRoot)) -ceq 'export'
        }
        Test-Path -LiteralPath (Join-Path $destination 'modules' 'child' 'main.tf') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $destination '.github' 'workflows' 'ci.yml') | Should -BeFalse
        $sourceBlob = & git -C $script:source rev-parse 'HEAD:tf/ptn/example-repo/README.md'
        $publishedBlob = & git -C $script:source hash-object --no-filters (Join-Path $destination 'README.md')
        $publishedBlob | Should -BeExactly $sourceBlob
    }

    It 'rejects a matching but non-policy README blob without overwriting the destination' {
        $destination = Join-Path $TestDrive 'policy-target'
        $null = New-Item -ItemType Directory -Path $destination
        $readme = Join-Path $destination 'README.md'
        [IO.File]::WriteAllText($readme, 'original')
        $generated = $script:projectionPolicy.GeneratedFiles.Clone()
        $blobs = $script:projectionPolicy.PolicyBlobs.Clone()
        $generated['README.md'] = $generated['SUPPORT.md']
        $blobs['README.md'] = $blobs['SUPPORT.md']
        $generated.Remove('SUPPORT.md')
        $blobs.Remove('SUPPORT.md')
        $policy = @{ GeneratedFiles = $generated; PolicyBlobs = $blobs }
        { & (Get-Module Avm.Authoring) {
                param($destination, $policy)
                Add-AvmTerraformProjectionPolicy -Destination $destination -Expected @{} -Policy $policy
            } $destination $policy } | Should -Throw '*Invalid shared publishing policy paths*'
        [IO.File]::ReadAllText($readme) | Should -BeExactly 'original'
        @(Get-ChildItem -LiteralPath $destination) | Should -HaveCount 1
    }

    It 'prepares a filter-free Git tree with frozen notes and distinct author credit' -ForEach @(
        @{ Automated = $false }
        @{ Automated = $true }
    ) {
        $base = & git -C $script:source rev-parse HEAD
        $binary = Join-Path $script:module 'asset.bin'
        [IO.File]::WriteAllBytes($binary, [byte[]]@(0, 255, 13, 10, 128))
        [IO.File]::WriteAllText((Join-Path $script:module 'NOTICE'), 'module-owned notice')
        [IO.File]::WriteAllText((Join-Path $script:module '.gitattributes'), 'asset.bin text eol=lf')
        [IO.File]::WriteAllText((Join-Path $script:module 'README.md'), "# Example usage`n")
        & git -C $script:source add --all
        $blob = & git -C $script:source hash-object --no-filters $binary
        & git -C $script:source hash-object -w --no-filters $binary | Out-Null
        & git -C $script:source update-index --cacheinfo "100755,$blob,tf/ptn/example-repo/asset.bin"
        if (-not $IsWindows) {
            [IO.File]::SetUnixFileMode($binary, [IO.UnixFileMode]'UserRead,UserWrite,UserExecute')
        }
        & git -C $script:source update-index --skip-worktree 'tf/ptn/example-repo/asset.bin'
        & git -C $script:source commit --quiet --author 'Contributor <42+contributor@users.noreply.github.com>' `
            -m 'Update module' -m (@(
                'Co-authored-by: Contributor <contributor@users.noreply.github.com>'
                'Co-authored-by: Another <99+another@users.noreply.github.com>'
                'Co-authored-by: Unlinked Contributor <unlinked@example.invalid>'
                'Co-authored-by: private-name@example.invalid <private-name@example.invalid>'
                'Co-authored-by: other-private@example.invalid <100+known-author@users.noreply.github.com>'
            ) -join "`n")

        $signature = "-----BEGIN SSH SIGNATURE-----`nZml4dHVyZQ==`n-----END SSH SIGNATURE-----`n"
        $notes = if ($Automated) { "## Frozen notes`n`nPreserve trailing space. `n`n" } else {
            "## Frozen notes`n`nPreserve trailing space and literal `u{FFFD}. `n`n${signature}`nKeep this after the pasted signature.`n`n"
        }
        $annotation = if ($Automated) {
            "AVM Terraform release tf/ptn/example-repo/0.1.4`nBump: patch`nPull requests: #1`nProposal digest: $('a' * 64)`n`n$notes"
        } else { $notes }
        # A Git tag object with SSH armor tests message extraction without relying on a signing tool.
        $tagMessage = if ($Automated) { $annotation } else {
            $annotation + $signature
        }
        $projection = Invoke-ProjectionFixture -PreviousCommit $base -Notes $tagMessage
        $projection.Notes | Should -BeExactly $notes
        $projection.Annotation | Should -BeExactly $annotation
        $projection.Trailers | Should -Be @(
            'Co-authored-by: Another <99+another@users.noreply.github.com>'
            'Co-authored-by: contributor <42+contributor@users.noreply.github.com>'
            'Co-authored-by: known-author <100+known-author@users.noreply.github.com>'
        )
        $projection.ContributorLinks | Should -Contain 'https://github.com/linked-only'
        $projection.UnresolvedCoAuthors | Should -Be @('Unidentified co-author', 'Unlinked Contributor')
        (& git -C $projection.ObjectRepository ls-tree $projection.Tree -- 'asset.bin') |
            Should -BeExactly "100755 blob $blob`tasset.bin"
        foreach ($path in @('LICENSE', 'SECURITY.md', 'CONTRIBUTING.md', 'CODE_OF_CONDUCT.md', 'SUPPORT.md')) {
            [IO.File]::ReadAllText((Join-Path $projection.Destination $path)) |
                Should -BeExactly $script:projectionPolicy.GeneratedFiles[$path]
        }
        (& git -C $projection.ObjectRepository show "$($projection.Tree):NOTICE") |
            Should -BeExactly 'module-owned notice'
        [IO.File]::ReadAllText((Join-Path $projection.Destination 'README.md')) |
            Should -BeExactly "# Example usage`n"

        foreach ($change in @(
                @('--cacheinfo', "100644,$blob,asset.bin"),
                @('--cacheinfo', "100755,$($projection.Manifest['NOTICE'].Object),asset.bin"),
                @('--force-remove', 'asset.bin'),
                @('--add', '--cacheinfo', "100644,$blob,unexpected")
            )) {
            & git -C $projection.ObjectRepository update-index @change
            $LASTEXITCODE | Should -Be 0
            $changedTree = & git -C $projection.ObjectRepository write-tree
            { & (Get-Module Avm.Authoring) {
                    param($Projection, $Tree)
                    Assert-AvmTerraformProjectionTree -Root $Projection.ObjectRepository -Tree $Tree -Expected $Projection.Manifest
                } $projection $changedTree } | Should -Throw '*Candidate Git tree*'
            & git -C $projection.ObjectRepository read-tree $projection.Tree
        }

        $empty = @() | & git -C $projection.ObjectRepository mktree
        $treeInput = Join-Path $TestDrive 'extra-tree-input'
        $changedTree = & (Get-Module Avm.Authoring) {
            param($Projection, $EmptyTree, $InputPath)
            $root = $Projection.ObjectRepository
            $entries = (Invoke-AvmReleaseGit -Root $root -Arguments @('ls-tree', '-z', $Projection.Tree)).StdOut
            [IO.File]::WriteAllText($InputPath, $entries + "040000 tree $EmptyTree`textra`0")
            $git = (Get-Command git -CommandType Application | Select-Object -First 1).Source
            (Invoke-AvmProcess -FilePath $git -WorkingDirectory $root -StandardInputPath $InputPath `
                -ArgumentList @('mktree', '-z')).StdOut.Trim()
        } $projection $empty $treeInput
        { & (Get-Module Avm.Authoring) {
                param($Projection, $Tree)
                Assert-AvmTerraformProjectionTree -Root $Projection.ObjectRepository -Tree $Tree -Expected $Projection.Manifest
            } $projection $changedTree } | Should -Throw '*Candidate Git tree*extra*'
    }

    It 'rejects malformed UTF-8 rather than rewriting the frozen notes' {
        { Invoke-ProjectionFixture -Notes 'Manual release' -InvalidEncoding } | Should -Throw '*not valid UTF-8*'
    }

    It 'rejects a getter prefix on an otherwise valid relative child module' {
        Mock Read-AvmTerraformConfigurationDocument -ModuleName Avm.Authoring {
            [pscustomobject]@{ Documents = @(@{ module = @{ child = @{ source = 'git::./modules/child' } } }) }
        } -ParameterFilter { $Path -ceq $StageRoot }
        { Export-AvmTerraformModule -Root $script:source -ModulePath 'tf/ptn/example-repo' `
                -Destination (Join-Path $TestDrive 'forced-local') -SkipModuleVersionCheck } |
            Should -Throw '*getter-prefixed local module source*'
    }

    It 'overwrites a differing source LICENSE with the central policy' {
        $base = & git -C $script:source rev-parse HEAD
        [IO.File]::WriteAllText((Join-Path $script:module 'LICENSE'), 'different license')
        New-ExportGitCommit -Root $script:source -Message 'Add differing license'

        $projection = Invoke-ProjectionFixture -PreviousCommit $base -Notes "Emergency notes`n"

        (& git -C $projection.ObjectRepository rev-parse "$($projection.Tree):LICENSE") |
            Should -BeExactly $script:projectionPolicy.PolicyBlobs['LICENSE']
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

        1..2 | ForEach-Object {
            { Export-AvmTerraformModule -Root $script:source `
                    -ModulePath 'tf/ptn/example-repo' -Destination $destination -SkipModuleVersionCheck } |
                Should -Throw '*outside the exported projection*'
            Test-Path -LiteralPath $destination | Should -BeFalse
        }
    }

    It 'rejects absolute local module source <Source>' -ForEach @(
        @{ Source = '/opt/shared/module' }
        @{ Source = 'C:\shared\module' }
        @{ Source = 'C:shared\module' }
        @{ Source = 'file:///opt/shared/module' }
        @{ Source = 'git::file:///opt/shared/module' }
        @{ Source = 'hg::C:\shared\module' }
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

    It 'rejects a checkout that advanced beyond the selected commit' {
        $selected = & git -C $script:source rev-parse HEAD
        [IO.File]::AppendAllText((Join-Path $script:module 'README.md'), "`nNew checkout text`n")
        New-ExportGitCommit -Root $script:source -Message 'Advance after selection'
        { Export-AvmTerraformModule -Root $script:source -ModulePath 'tf/ptn/example-repo' `
                -Commit $selected -Destination (Join-Path $TestDrive 'wrong-commit') -SkipModuleVersionCheck } |
            Should -Throw '*must match the selected commit*'
    }

    It 'exports a pinned commit without invoking worktree clean filters' {
        [IO.File]::WriteAllText((Join-Path $script:module '.gitattributes'), 'README.md filter=avmfixture')
        New-ExportGitCommit -Root $script:source -Message 'Declare a clean filter'
        $selected = & git -C $script:source rev-parse HEAD
        [IO.File]::WriteAllText((Join-Path $script:module 'README.md'), 'Dirty checkout content')

        $previousTrace = $env:GIT_TRACE
        $trace = Join-Path $TestDrive 'pinned-git-trace'
        try {
            $env:GIT_TRACE = $trace
            $result = Export-AvmTerraformModule -Root $script:source -ModulePath 'tf/ptn/example-repo' `
                -Commit $selected -Destination (Join-Path $TestDrive 'pinned') -SkipModuleVersionCheck
            [IO.File]::ReadAllText((Join-Path $result.Destination 'README.md')) | Should -Match '# Example'
            [IO.File]::ReadAllText($trace) | Should -Not -Match 'built-in: git status'
            { Export-AvmTerraformModule -Root $script:source -ModulePath 'tf/ptn/example-repo' `
                    -Destination (Join-Path $TestDrive 'unpinned') -SkipModuleVersionCheck } |
                Should -Throw '*differs from the selected Git tree*'
            [IO.File]::ReadAllText($trace) | Should -Match 'built-in: git status'
        }
        finally {
            $env:GIT_TRACE = $previousTrace
        }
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
