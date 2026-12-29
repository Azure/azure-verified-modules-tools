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
        $policyPaths = @('LICENSE', 'SECURITY.md', 'CONTRIBUTING.md', 'CODE_OF_CONDUCT.md', 'SUPPORT.md')
        foreach ($path in $policyPaths) { [IO.File]::WriteAllText((Join-Path $source $path), "Fixture policy`n") }
        $null = Invoke-FixtureGit $source (@('add', 'main.tf') + $policyPaths)
        $tree = Invoke-FixtureGit $source @('write-tree')
        $script:state = @{
            Remote = $remote; Interrupt = ''; RepositoryId = 1234; GrantId = 1234; DefaultBranch = 'main'; DriftAtStage = $false
            Releases = @(); UncertainPush = ''; InterruptWithDraft = $false; ReadMigration = $false; StaleReleaseReads = 0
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
            ValidatedTree = $tree; PolicyPaths = $policyPaths; AppPrivateKey = $script:fixtureKey; PullRequests = @(42)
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
                $ArgumentList[1] | Should -Match ($ref -ceq 'refs/heads/main' ? '\A--force-with-lease=refs/heads/main:[0-9a-f]{40}\z' : "\A--force-with-lease=${ref}:\z")
                $script:state.Writes.Add($ref)
                if ($script:state.DriftAtStage -and $ref -ceq 'refs/heads/main') { $script:state.DefaultBranch = 'renamed' }
                if ($script:state.Interrupt -ceq $ref) { throw [OperationCanceledException]::new('Publication interrupted.') }
                if ($script:state.UncertainPush -ceq $ref) { throw [TimeoutException]::new('Push response lost.') }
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
                    $expected = if ($script:state.ReadMigration) { 'actions_variables=read' } else { 'contents=write' }
                    (($scope.permissions.GetEnumerator() | Sort-Object Key | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ',') |
                        Should -BeExactly $expected
                    $code = 201
                    $scope.permissions['metadata'] = 'read'
                    @{ token = 'fixture-only'; repositories = @(@{ id = $script:state.GrantId }); permissions = $scope.permissions }
                }
                "GET https://api.github.com/repos/$repo/releases?per_page=100&page=1" {
                    $Headers.Authorization | Should -BeExactly 'Bearer fixture-only'
                    if ($script:state.Releases.Count -and $script:state.StaleReleaseReads -gt 0) {
                        $script:state.StaleReleaseReads--
                        return [pscustomobject]@{ StatusCode = 200; Content = '[]' }
                    }
                    ,$script:state.Releases
                }
                "POST https://api.github.com/repos/$repo/releases" {
                    $Headers.Authorization | Should -BeExactly 'Bearer fixture-only'
                    $record = ConvertFrom-Json $Body -AsHashtable
                    $record.id = 1
                    $record.assets = @()
                    if ($script:state.InterruptWithDraft) { $record.draft = $true }
                    $script:state.Releases += $record
                    $script:state.Writes.Add('Release')
                    if ($script:state.InterruptWithDraft) { throw [OperationCanceledException]::new('Draft interrupted.') }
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

    It 'waits for a lagging Release readback instead of failing or writing twice' {
        $script:state.StaleReleaseReads = 3
        Mock Start-Sleep -ModuleName Avm.Authoring {}
        $result = Publish-Fixture
        $result.Status | Should -BeExactly 'Published'
        @($result.PSObject.Properties.Name) | Should -Not -Contain 'Parent'
        Should -Invoke Start-Sleep -ModuleName Avm.Authoring -Exactly 3
        ($script:state.Writes -join ',') | Should -BeExactly 'refs/heads/main,refs/tags/v0.1.4,Release'
    }

    It 'recovers an interrupted publication from deep in the default branch history' {
        $script:state.Interrupt = 'refs/heads/main'
        { Publish-Fixture } | Should -Throw '*Publication interrupted*'
        $script:state.Interrupt = ''
        $published = $tip = Invoke-FixtureGit $script:state.Remote @('rev-parse', 'refs/heads/main')
        foreach ($index in 1..60) {
            $tip = Invoke-FixtureGit $script:state.Remote @('-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
                'commit-tree', "$published^{tree}", '-p', $tip, '-m', "policy sync $index")
        }
        $null = Invoke-FixtureGit $script:state.Remote @('update-ref', 'refs/heads/main', $tip)
        $script:request.ExpectedParent = $tip
        (Publish-Fixture).Commit | Should -BeExactly $published
        (Invoke-FixtureGit $script:state.Remote @('rev-parse', 'refs/heads/main')) | Should -BeExactly $tip
    }

    It 'resumes after interruption at <boundary> without replaying any write' -ForEach @(
        @{ boundary = 'refs/heads/main' }
        @{ boundary = 'refs/tags/v0.1.4' }
        @{ boundary = 'Release' }
    ) {
        $script:state.Interrupt = $boundary
        { Publish-Fixture } | Should -Throw '*Publication interrupted*'
        $published = Invoke-FixtureGit $script:state.Remote @('rev-parse', 'refs/heads/main')
        $result = Publish-Fixture
        $result.Status | Should -BeExactly 'Published'
        $result.Commit | Should -BeExactly $published
        (Publish-Fixture).TagObject | Should -BeExactly $result.TagObject
        (Invoke-FixtureGit $script:state.Remote @('rev-parse', 'refs/tags/v0.1.4')) | Should -BeExactly $result.TagObject
        (Invoke-FixtureGit $script:state.Remote @('show', '-s', '--format=%P %T', $published)) |
            Should -BeExactly "$($script:request.ExpectedParent) $($script:request.ValidatedTree)"
        @( (Invoke-FixtureGit $script:state.Remote @('show', '-s', '--format=%B', $published)) -split "`n" |
                Where-Object { $_ -match '^Co-authored-by:' } ).Count | Should -Be 1
        $script:state.Releases[0].body | Should -Match '^Frozen release notes\n\n\nSource: .*[\s\S]*Pull request: .*42[\s\S]*Contributor: '
        ($script:state.Writes -join ',') | Should -BeExactly 'refs/heads/main,refs/tags/v0.1.4,Release'
    }

    It 'reads back an uncertain tag push without replaying it' {
        $script:state.UncertainPush = 'refs/tags/v0.1.4'
        $result = Publish-Fixture
        $result.Status | Should -BeExactly 'Published'
        (Invoke-FixtureGit $script:state.Remote @('rev-parse', 'refs/tags/v0.1.4')) | Should -BeExactly $result.TagObject
        ($script:state.Writes -join ',') | Should -BeExactly 'refs/heads/main,refs/tags/v0.1.4,Release'
    }

    It 'scopes the migration marker token to Actions Variables read on the exact repository' {
        $script:state.ReadMigration = $true
        $token = & $script:authoring {
            param($request)
            Get-AvmTerraformPublicationToken -Repository $request.Repository -RepositoryId $request.RepositoryId `
                -DefaultBranch main -AppPrivateKey $request.AppPrivateKey -ReadMigration
        } $script:request
        $token | Should -BeExactly 'fixture-only'
    }

    It 'finalizes the exact matching interrupted draft rather than creating another Release' {
        $script:state.InterruptWithDraft = $true
        { Publish-Fixture } | Should -Throw '*Draft interrupted*'
        $result = Publish-Fixture
        $result.Status | Should -BeExactly 'Published'
        $script:state.Releases | Should -HaveCount 1
        $script:state.Releases[0].draft | Should -BeFalse
        ($script:state.Writes -join ',') |
            Should -BeExactly 'refs/heads/main,refs/tags/v0.1.4,Release,Finalize draft'
    }

    It 'recognizes a delivered first-parent candidate after cleanup and later releases' {
        $result = Publish-Fixture
        (Publish-Fixture).Status | Should -BeExactly 'Published'
        $later = Invoke-FixtureGit $script:state.Remote @('-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
            'commit-tree', $result.Tree, '-p', $result.Commit, '-m', 'later release')
        $null = Invoke-FixtureGit $script:state.Remote @('update-ref', 'refs/heads/main', $later)
        $null = Invoke-FixtureGit $script:state.Remote @('update-ref', 'refs/tags/v0.1.5', $later)
        $script:state.Releases += @{ tag_name = 'v0.1.5' }
        (Publish-Fixture).Status | Should -BeExactly 'Delivered'
        $script:state.Writes | Should -HaveCount 3
        $script:state.Releases = @()
        (Publish-Fixture).Status | Should -BeExactly 'Published'
        $script:state.Writes[-1] | Should -BeExactly 'Release'
        (Invoke-FixtureGit $script:state.Remote @('rev-parse', 'refs/heads/main')) | Should -BeExactly $later
    }

    It 'finishes a publication interrupted at <boundary> after a later policy commit, without moving main' -ForEach @(
        @{ boundary = 'refs/heads/main' }
        @{ boundary = 'refs/tags/v0.1.4' }
        @{ boundary = 'Release' }
    ) {
        $script:state.Interrupt = $boundary
        { Publish-Fixture } | Should -Throw '*Publication interrupted*'
        $script:state.Interrupt = ''
        $published = Invoke-FixtureGit $script:state.Remote @('rev-parse', 'refs/heads/main')
        $policy = Invoke-FixtureGit $script:state.Remote @('-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
            'commit-tree', "$published^{tree}", '-p', $published, '-m', 'policy sync')
        $null = Invoke-FixtureGit $script:state.Remote @('update-ref', 'refs/heads/main', $policy)
        $script:request.ExpectedParent = $policy

        $result = Publish-Fixture
        $result.Commit | Should -BeExactly $published
        (Invoke-FixtureGit $script:state.Remote @('rev-parse', 'refs/heads/main')) | Should -BeExactly $policy
        (Invoke-FixtureGit $script:state.Remote @('rev-parse', 'refs/tags/v0.1.4^{commit}')) | Should -BeExactly $published
        $script:state.Releases | Should -HaveCount 1
        $script:state.Releases[0].target_commitish | Should -BeExactly $published
        ($script:state.Writes -join ',') | Should -BeExactly 'refs/heads/main,refs/tags/v0.1.4,Release'
    }

    It 'recovers an old banner-bearing candidate and Release from a fresh Tools revision' {
        [IO.File]::WriteAllText((Join-Path $script:request.Projection.ObjectRepository 'README.md'),
            "<!-- avm-monorepo-development-location -->`n# Example`n")
        $null = Invoke-FixtureGit $script:request.Projection.ObjectRepository @('add', 'README.md')
        $script:request.Projection.Tree = $script:request.ValidatedTree =
            Invoke-FixtureGit $script:request.Projection.ObjectRepository @('write-tree')
        $script:state.Interrupt = 'refs/heads/main'
        { Publish-Fixture } | Should -Throw '*Publication interrupted*'
        $stage = Invoke-FixtureGit $script:state.Remote @('rev-parse', 'refs/heads/main')
        $fresh = (New-Item -ItemType Directory -Path (Join-Path $script:root 'fresh-projection')).FullName
        $null = Invoke-FixtureGit $fresh @('init', '--quiet')
        [IO.File]::WriteAllText((Join-Path $fresh 'LICENSE'), "Updated policy`n")
        [IO.File]::WriteAllText((Join-Path $fresh 'README.md'), "# Example`n")
        $null = Invoke-FixtureGit $fresh @('add', 'LICENSE', 'README.md')
        $script:request.Projection.ObjectRepository = $fresh
        $script:request.Projection.Tree = $script:request.ValidatedTree = Invoke-FixtureGit $fresh @('write-tree')
        $script:request.ToolsRevision = 'e' * 40
        $script:request.PullRequests = @(90)

        $result = Publish-Fixture
        $result.Commit | Should -BeExactly $stage
        $result.Tree | Should -Not -Be $script:request.ValidatedTree
        (Invoke-FixtureGit $script:state.Remote @('show', "${stage}:README.md")) |
            Should -BeExactly "<!-- avm-monorepo-development-location -->`n# Example"
        $script:state.Releases[0].body | Should -Match '/pull/42'
        $script:state.Releases[0].body | Should -Not -Match '/pull/90'
        (Publish-Fixture).Status | Should -BeExactly 'Published'
        $script:state.Writes | Should -HaveCount 3
    }

    It 'blocks an oversized final Release body before any write, without altering the frozen notes' {
        $notes = 'x' * 125000
        $script:request.Projection.Notes = $notes
        { Publish-Fixture } | Should -Throw '*125,000-character limit*'
        $script:request.Projection.Notes | Should -BeExactly $notes
        $script:state.Writes | Should -HaveCount 0
    }

    It 'finalizes only an exact matching draft and blocks a conflicting Release' {
        $null = Publish-Fixture
        $script:state.Releases[0].draft = $true
        (Publish-Fixture).Status | Should -BeExactly 'Published'
        $script:state.Writes[-1] | Should -BeExactly 'Finalize draft'
        $script:state.Releases[0].assets = @(@{ name = 'unexpected.zip' })
        { Publish-Fixture } | Should -Throw '*Conflicting GitHub Release*'
        $script:state.Writes | Should -HaveCount 4
    }

    It 'blocks a different annotation even when the legacy tag still targets the candidate' {
        $result = Publish-Fixture
        $null = Invoke-FixtureGit $script:state.Remote @('-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
            'tag', '--force', '--annotate', 'v0.1.4', $result.Commit, '-m', 'different annotation')
        { Publish-Fixture } | Should -Throw '*Conflicting branch or tag*'
        $script:state.Writes | Should -HaveCount 3
    }

    It 'blocks before creating the tag if the destination identity drifts after the default branch moves' {
        $script:state.DriftAtStage = $true
        { Publish-Fixture } | Should -Throw '*repository identity changed*'
        $script:state.Writes | Should -HaveCount 1
    }

    It 'blocks a conflicting <ref> before further writes' -ForEach @(
        @{ ref = 'refs/tags/v0.1.4' }
    ) {
        $null = Invoke-FixtureGit $script:state.Remote @('update-ref', $ref, $script:request.ExpectedParent)
        { Publish-Fixture } | Should -Throw '*Conflicting branch or tag*'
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
