#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..' '..' '..' 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force
    $script:authoring = Get-Module Avm.Authoring
    $script:process = & $script:authoring { (Get-Command Invoke-AvmProcess).ScriptBlock }
    $key = [Security.Cryptography.RSA]::Create(2048)
    try { $script:fixtureKey = ConvertTo-SecureString $key.ExportPkcs8PrivateKeyPem() -AsPlainText -Force }
    finally { $key.Dispose() }

    function Invoke-FixtureGit([string] $Root, [string[]] $GitArgs) {
        if (Test-Path -LiteralPath (Join-Path $Root 'HEAD')) { $GitArgs = @("--git-dir=$Root") + $GitArgs }
        (& $script:authoring { param($Root, $GitArgs) Invoke-AvmReleaseGit -Root $Root -Arguments $GitArgs } `
                $Root (@('-C', $Root) + $GitArgs)).StdOut.Trim()
    }
    function Publish-Fixture {
        & $script:authoring { param($Request) Publish-AvmTerraformPublication @Request } $script:request
    }
}

Describe 'Terraform standalone publication delivery' -Tag Component {
    BeforeEach {
        $script:root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
        $source, $remote = 'projection', 'destination.git' | ForEach-Object {
            (New-Item -ItemType Directory -Path (Join-Path $script:root $_)).FullName
        }
        $null = Invoke-FixtureGit $source @('init', '--quiet', '--initial-branch=main')
        [IO.File]::WriteAllText((Join-Path $source 'main.tf'), "# base`n")
        $null = Invoke-FixtureGit $source @('add', 'main.tf')
        $null = Invoke-FixtureGit $source @('-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', 'commit', '-m', 'legacy')
        $parent = Invoke-FixtureGit $source @('rev-parse', 'HEAD')
        $null = Invoke-FixtureGit $remote @('init', '--bare')
        $null = Invoke-FixtureGit $remote @('fetch', $source, 'main:refs/heads/main')
        [IO.File]::WriteAllText((Join-Path $source 'main.tf'), "# candidate`n")
        [IO.File]::WriteAllText((Join-Path $source 'LICENSE'), "Fixture policy`n")
        $null = Invoke-FixtureGit $source @('add', 'main.tf', 'LICENSE')
        $tree = Invoke-FixtureGit $source @('write-tree')
        $script:state = @{
            Remote = $remote; Interrupt = ''; RepositoryId = 1234; GrantId = 1234; DefaultBranch = 'main'; DriftAtStage = $false
            Releases = @()
            Writes = [Collections.Generic.List[string]]::new()
        }
        $script:request = @{
            ModuleId = 'avm-ptn-example-repo'; ModulePath = 'tf/ptn/example-repo'
            Repository = 'Azure/terraform-azurerm-avm-ptn-example-repo'; RepositoryId = 1234; DefaultBranch = 'main'
            ExpectedParent = $parent; SourceTag = 'tf/ptn/example-repo/0.1.4'; SourceObject = 'a' * 40
            SourceCommit = 'b' * 40; ToolsRevision = 'c' * 40; SourceTimestamp = [datetimeoffset]'2026-01-01T00:00:00Z'
            Projection = [pscustomobject]@{
                ObjectRepository = $source; Tree = $tree; Notes = "Frozen release notes`n"; ContributorLinks = @('https://github.com/example')
                Trailers = @('Co-authored-by: Example <1+example@users.noreply.github.com>') * 2
            }
            ValidatedTree = $tree; PolicyPaths = @('LICENSE'); AppPrivateKey = $script:fixtureKey; PullRequests = @(42)
        }

        Mock Invoke-AvmProcess -ModuleName Avm.Authoring -ParameterFilter { $ArgumentList[0] -in 'ls-remote', 'fetch', 'push' } {
            $remoteIndex = if ($ArgumentList[0] -in 'push', 'ls-remote') { 2 } else { 3 }
            $ArgumentList[$remoteIndex] | Should -BeExactly 'https://github.com/Azure/terraform-azurerm-avm-ptn-example-repo.git'
            $EnvVars.GIT_CONFIG_VALUE_1 | Should -BeExactly 'false'
            $ArgumentList[$remoteIndex] = $script:state.Remote
            $result = & $script:process -FilePath $FilePath -WorkingDirectory $WorkingDirectory `
                -ArgumentList $ArgumentList -EnvVars $EnvVars -IgnoreExitCode
            if ($ArgumentList[0] -eq 'push') {
                $ref = $ArgumentList[-1].Split(':')[1]
                $ArgumentList[1] | Should -BeExactly "--force-with-lease=${ref}:"
                $script:state.Writes.Add($ref)
                if ($script:state.DriftAtStage -and $ref -like 'refs/heads/avm-publisher/staging/*') { $script:state.DefaultBranch = 'renamed' }
                if ($script:state.Interrupt -ceq $ref) { throw [OperationCanceledException]::new('Publication interrupted.') }
            }
            return $result
        }
        Mock Invoke-AvmWebRequest -ModuleName Avm.Authoring {
            $MaximumRedirection | Should -Be 0
            $repo = 'Azure/terraform-azurerm-avm-ptn-example-repo'
            $code = 200
            $payload = switch ("$Method $Uri") {
                'GET https://api.github.com/repositories/1234' {
                    @{ id = $script:state.RepositoryId; full_name = $repo; default_branch = $script:state.DefaultBranch }
                }
                "GET https://api.github.com/repos/$repo/installation" {
                    $Headers.Authorization | Should -Match '^Bearer [\w-]+\.[\w-]+\.[\w-]+$'
                    @{ id = 5678; app_id = 1049636 }
                }
                'POST https://api.github.com/app/installations/5678/access_tokens' {
                    $scope = ConvertFrom-Json $Body -AsHashtable
                    $scope.repository_ids | Should -HaveCount 1
                    $scope.repository_ids[0] | Should -Be 1234
                    $scope.permissions.Keys | Should -HaveCount 1
                    $scope.permissions.contents | Should -BeExactly 'write'
                    $code = 201
                    @{ token = 'fixture-only'; repositories = @(@{ id = $script:state.GrantId }); permissions = @{ contents = 'write'; metadata = 'read' } }
                }
                "GET https://api.github.com/repos/$repo/releases?per_page=100&page=1" {
                    $Headers.Authorization | Should -BeExactly 'Bearer fixture-only'
                    ,$script:state.Releases
                }
                "POST https://api.github.com/repos/$repo/releases" {
                    $Headers.Authorization | Should -BeExactly 'Bearer fixture-only'
                    $record = ConvertFrom-Json $Body -AsHashtable
                    $record.id = 1
                    $record.assets = @()
                    $script:state.Releases += $record
                    $script:state.Writes.Add('Release')
                    if ($script:state.Interrupt -eq 'Release') { throw [OperationCanceledException]::new('Publication interrupted.') }
                    $code = 201
                    $record
                }
                "PATCH https://api.github.com/repos/$repo/releases/1" {
                    $script:state.Releases[0].draft = (ConvertFrom-Json $Body -AsHashtable).draft
                    $script:state.Writes.Add('Finalize draft')
                    $script:state.Releases[0]
                }
                default { throw [InvalidOperationException]::new("Unexpected request: $Method $Uri") }
            }
            [pscustomobject]@{ StatusCode = $code; Content = ConvertTo-Json -InputObject $payload -Depth 6 -Compress }
        }
    }

    AfterEach {
        Get-ChildItem -LiteralPath $script:root -Force -Recurse -File |
            Where-Object IsReadOnly | ForEach-Object { $_.IsReadOnly = $false }
    }

    It 'resumes after interruption at <boundary> without replaying any write' -ForEach @(
        @{ boundary = 'refs/heads/avm-publisher/staging/v0.1.4' }
        @{ boundary = 'refs/tags/v0.1.4' }
        @{ boundary = 'Release' }
    ) {
        $script:state.Interrupt = $boundary
        { Publish-Fixture } | Should -Throw '*Publication interrupted*'
        $staged = Invoke-FixtureGit $script:state.Remote @('rev-parse', 'refs/heads/avm-publisher/staging/v0.1.4')
        $result = Publish-Fixture
        $result.Status | Should -BeExactly 'AwaitingRegistry'
        $result.Commit | Should -BeExactly $staged
        (Publish-Fixture).TagObject | Should -BeExactly $result.TagObject
        (Invoke-FixtureGit $script:state.Remote @('rev-parse', 'refs/tags/v0.1.4')) | Should -BeExactly $result.TagObject
        (Invoke-FixtureGit $script:state.Remote @('rev-parse', 'refs/heads/main')) | Should -BeExactly $script:request.ExpectedParent
        (Invoke-FixtureGit $script:state.Remote @('show', '-s', '--format=%P %T', $staged)) |
            Should -BeExactly "$($script:request.ExpectedParent) $($script:request.ValidatedTree)"
        @( (Invoke-FixtureGit $script:state.Remote @('show', '-s', '--format=%B', $staged)) -split "`n" |
                Where-Object { $_ -match '^Co-authored-by:' } ).Count | Should -Be 1
        $script:state.Releases[0].body | Should -Match '^Frozen release notes\n\n\nSource: .*[\s\S]*Pull request: .*42[\s\S]*Contributor: '
        ($script:state.Writes -join ',') | Should -BeExactly 'refs/heads/avm-publisher/staging/v0.1.4,refs/tags/v0.1.4,Release'
    }

    It 'recognizes a delivered first-parent candidate after cleanup and later releases' {
        $result = Publish-Fixture
        $null = Invoke-FixtureGit $script:state.Remote @('update-ref', '-d', 'refs/heads/avm-publisher/staging/v0.1.4')
        $null = Invoke-FixtureGit $script:state.Remote @('update-ref', 'refs/heads/main', $result.Commit)
        (Publish-Fixture).Status | Should -BeExactly 'Delivered'
        $later = Invoke-FixtureGit $script:state.Remote @('-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
            'commit-tree', $result.Tree, '-p', $result.Commit, '-m', 'later release')
        $null = Invoke-FixtureGit $script:state.Remote @('update-ref', 'refs/heads/main', $later)
        $null = Invoke-FixtureGit $script:state.Remote @('update-ref', 'refs/tags/v0.1.5', $later)
        $script:state.Releases += @{ tag_name = 'v0.1.5' }
        (Publish-Fixture).Status | Should -BeExactly 'Delivered'
        $script:state.Writes | Should -HaveCount 3
        $script:state.Releases = @()
        { Publish-Fixture } | Should -Throw '*missing tag or complete Release*'
    }

    It 'recovers the pinned candidate and Release from a fresh Tools revision' {
        $script:state.Interrupt = 'refs/heads/avm-publisher/staging/v0.1.4'
        { Publish-Fixture } | Should -Throw '*Publication interrupted*'
        $stage = Invoke-FixtureGit $script:state.Remote @('rev-parse', 'refs/heads/avm-publisher/staging/v0.1.4')
        $fresh = (New-Item -ItemType Directory -Path (Join-Path $script:root 'fresh-projection')).FullName
        $null = Invoke-FixtureGit $fresh @('init', '--quiet')
        [IO.File]::WriteAllText((Join-Path $fresh 'LICENSE'), "Updated policy`n")
        $null = Invoke-FixtureGit $fresh @('add', 'LICENSE')
        $script:request.Projection.ObjectRepository = $fresh
        $script:request.Projection.Tree = $script:request.ValidatedTree = Invoke-FixtureGit $fresh @('write-tree')
        $script:request.ToolsRevision = 'e' * 40
        $script:request.PullRequests = @(90)

        $result = Publish-Fixture
        $result.Commit | Should -BeExactly $stage
        $result.Tree | Should -Not -Be $script:request.ValidatedTree
        $script:state.Releases[0].body | Should -Match '/pull/42'
        $script:state.Releases[0].body | Should -Not -Match '/pull/90'
        $null = Invoke-FixtureGit $script:state.Remote @('update-ref', 'refs/heads/main', $stage)
        $null = Invoke-FixtureGit $script:state.Remote @('update-ref', '-d', 'refs/heads/avm-publisher/staging/v0.1.4')
        $script:request.ExpectedParent = $stage
        (Publish-Fixture).Status | Should -BeExactly 'Delivered'
        $script:state.Writes | Should -HaveCount 3
    }

    It 'blocks an oversized final Release body before staging, without altering the frozen notes' {
        $notes = 'x' * 125000
        $script:request.Projection.Notes = $notes
        { Publish-Fixture } | Should -Throw '*125,000-character limit*'
        $script:request.Projection.Notes | Should -BeExactly $notes
        $script:state.Writes | Should -HaveCount 0
    }

    It 'finalizes only an exact matching draft and blocks a conflicting Release' {
        $null = Publish-Fixture
        $script:state.Releases[0].draft = $true
        (Publish-Fixture).Status | Should -BeExactly 'AwaitingRegistry'
        $script:state.Writes[-1] | Should -BeExactly 'Finalize draft'
        $script:state.Releases[0].assets = @(@{ name = 'unexpected.zip' })
        { Publish-Fixture } | Should -Throw '*Conflicting GitHub Release*'
        $script:state.Writes | Should -HaveCount 4
    }

    It 'blocks a different annotation even when the legacy tag still targets the candidate' {
        $result = Publish-Fixture
        $null = Invoke-FixtureGit $script:state.Remote @('-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
            'tag', '--force', '--annotate', 'v0.1.4', $result.Commit, '-m', 'different annotation')
        { Publish-Fixture } | Should -Throw '*Conflicting branch, staging ref or tag*'
        $script:state.Writes | Should -HaveCount 3
    }

    It 'blocks before creating the tag if the destination identity drifts after staging' {
        $script:state.DriftAtStage = $true
        { Publish-Fixture } | Should -Throw '*repository identity changed*'
        $script:state.Writes | Should -HaveCount 1
    }

    It 'blocks a conflicting <ref> before further writes' -ForEach @(
        @{ ref = 'refs/heads/avm-publisher/staging/v0.1.4' }
        @{ ref = 'refs/tags/v0.1.4' }
    ) {
        $null = Invoke-FixtureGit $script:state.Remote @('update-ref', $ref, $script:request.ExpectedParent)
        { Publish-Fixture } | Should -Throw '*Conflicting branch, staging ref or tag*'
        $script:state.Writes | Should -HaveCount 0
    }

    It 'rejects a mismatched <field> before any destination Git or Release operation' -ForEach @(
        @{ field = 'RepositoryId'; errorText = '*repository identity changed*' }
        @{ field = 'GrantId'; errorText = '*did not grant only the requested publication access*' }
    ) {
        $script:state[$field] = 1111
        { Publish-Fixture } | Should -Throw $errorText
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Times 0 -Exactly -ParameterFilter {
            $ArgumentList[0] -in 'ls-remote', 'fetch', 'push'
        }
        $script:state.Writes | Should -HaveCount 0
    }
}
