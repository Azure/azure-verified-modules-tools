BeforeAll {
    $script:repoRoot = (Resolve-Path (
            Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    Import-Module (Join-Path $script:repoRoot 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') `
        -Force

    function New-TerraformReleaseFixture {
        $root = Join-Path $TestDrive (
            'terraform-release-' + [guid]::NewGuid().ToString('N'))
        $module = Join-Path $root 'tf' 'ptn' 'example-repo'
        $null = New-Item -ItemType Directory -Path $module -Force
        & git -C $root init --quiet -b main
        & git -C $root config user.name 'AVM Release Tests'
        & git -C $root config user.email 'avm-release-tests@example.invalid'
        & git -C $root remote add origin 'https://github.com/Azure/avm.git'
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
'@ | Set-Content -LiteralPath (Join-Path $module 'metadata.json') `
            -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $module 'main.tf') `
            -Value 'terraform {}' -Encoding utf8NoBOM
        & git -C $root add --all
        & git -C $root commit --quiet -m 'Initial module'
        $base = (& git -C $root rev-parse HEAD).Trim()
        Set-Content -LiteralPath (Join-Path $module 'main.tf') `
            -Value 'terraform { required_version = ">= 1.5.0" }' `
            -Encoding utf8NoBOM
        & git -C $root add --all
        & git -C $root commit --quiet -m 'Request release'
        $target = (& git -C $root rev-parse HEAD).Trim()
        [pscustomobject]@{
            Root = $root
            Module = $module
            Base = $base
            Target = $target
        }
    }

    function Get-TestTerraformReleasePullRequest {
        param(
            [string] $Bump = 'patch',
            [long] $Number = 42,
            [string] $Title = 'fix(example): correct behavior',
            [AllowEmptyString()] [string] $AdditionalNote = ''
        )

        [pscustomobject]@{
            Number = $Number
            Title = $Title
            Bump = $Bump
            MergeCommit = 'd' * 40
            MergedAt = [datetimeoffset]'2026-12-03T00:00:00Z'
            AdditionalNote = $AdditionalNote
        }
    }
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Terraform monorepo release planning' {
    BeforeEach {
        Mock Assert-AvmTerraformReleaseTagCandidate -ModuleName Avm.Authoring {}
    }

    It 'derives release identity, bump, and notes for <Marker> without onboarding configuration' -ForEach @(
        @{ Marker = 'Breaking change:' }
        @{ Marker = '**Breaking changes:**' }
        @{ Marker = '### bReAking changes ###' }
    ) {
        $fixture = New-TerraformReleaseFixture
        $plan = InModuleScope Avm.Authoring -Parameters @{
            F = $fixture
            Requests = @(
                Get-TestTerraformReleasePullRequest -Number 42 -Bump patch
                Get-TestTerraformReleasePullRequest -Number 43 -Bump minor `
                    -Title 'feat(example): add mode' `
                    -AdditionalNote "$Marker`n`nAdditional upgrade guidance."
            )
        } {
            param($F, $Requests)
            Mock Get-AvmReleaseRemoteTags {
                @{ 'tf/ptn/example-repo/0.1.0' = @{ Commit = $F.Base } }
            }
            Mock Get-AvmTerraformReleasePullRequest { $Requests }
            Initialize-AvmTerraformReleaseMatrix -Root $F.Root `
                -TargetCommit $F.Target `
                -SkipModuleVersionCheck
        }

        $plan | Should -HaveCount 1
        $plan[0].Version | Should -BeExactly '0.2.0'
        $plan[0].BaseVersion | Should -BeExactly '0.1.0'
        $plan[0].Tag | Should -BeExactly 'tf/ptn/example-repo/0.2.0'
        $plan[0].Bump | Should -BeExactly 'minor'
        $plan[0].PullRequests | Should -Be @(42, 43)
        $plan[0].PullRequestLabels.Number | Should -Be @(42, 43)
        $plan[0].PullRequestLabels.Label | Should -Be @('patch', 'minor')
        $plan[0].Notes | Should -Match '#42 fix\(example\): correct behavior \[patch\]'
        $plan[0].Notes | Should -Match '#43 feat\(example\): add mode \[minor\]'
        $plan[0].Notes | Should -Match '### Breaking changes\n- #43 feat\(example\): add mode'
        $plan[0].Notes | Should -Match 'Additional upgrade guidance\.'
        $plan[0].Annotation | Should -Match 'Pull requests: #42, #43'
        $plan[0].ProposalId | Should -Match '^[0-9a-f]{64}$'
        $plan[0].RegistryAddress |
            Should -BeExactly 'Azure/avm-ptn-example-repo/azurerm'
    }

    It 'maps major to minor for a 0.x module' {
        $fixture = New-TerraformReleaseFixture
        $plan = InModuleScope Avm.Authoring -Parameters @{
            F = $fixture
            Request = (Get-TestTerraformReleasePullRequest -Bump major)
        } {
            param($F, $Request)
            Mock Get-AvmReleaseRemoteTags {
                @{ 'tf/ptn/example-repo/0.3.4' = @{ Commit = $F.Base } }
            }
            Mock Get-AvmTerraformReleasePullRequest { @($Request) }
            Initialize-AvmTerraformReleaseMatrix -Root $F.Root `
                -TargetCommit $F.Target `
                -SkipModuleVersionCheck
        }

        $plan[0].Version | Should -BeExactly '0.4.0'
        $plan[0].Notes | Should -Match '### Breaking changes\n- #42 fix\(example\): correct behavior'
    }

    It 'rejects an explicit module path that is not declared in metadata' {
        $fixture = New-TerraformReleaseFixture
        {
            Initialize-AvmTerraformReleaseMatrix -Root $fixture.Root `
                -ModulePath 'tf/ptn/not-declared' `
                -TargetCommit $fixture.Target -SkipModuleVersionCheck
        } | Should -Throw "*Terraform release module 'tf/ptn/not-declared' does not match metadata*"
    }

    It 'rejects a v1 module before reading pull requests or writing tags' {
        $fixture = New-TerraformReleaseFixture
        InModuleScope Avm.Authoring -Parameters @{
            F = $fixture
        } {
            param($F)
            Mock Get-AvmReleaseRemoteTags {
                @{ 'tf/ptn/example-repo/1.2.3' = @{ Commit = $F.Base } }
            }
            Mock Get-AvmTerraformReleasePullRequest { throw 'Unexpected PR lookup' }
            {
                Initialize-AvmTerraformReleaseMatrix -Root $F.Root `
                    -ModulePath 'tf/ptn/example-repo' `
                    -TargetCommit $F.Target -SkipModuleVersionCheck
            } | Should -Throw '*tf/ptn/example-repo/1.2.3*automated releases are limited to 0.x*'
            Get-AvmTerraformNextVersion -BaseVersion ([version]'1.2.3') -Bump major |
                Should -Be ([version]'1.3.0')
            Mock Set-AvmReleaseTagProposalsInternal { throw 'Unexpected tag write' }
            {
                Set-AvmTerraformReleaseTags -Root $F.Root -ModulePath 'tf/ptn/example-repo' `
                    -TargetCommit $F.Target -ExpectedTag 'tf/ptn/example-repo/1.3.0' `
                    -ExpectedProposalId ('a' * 64) -SkipModuleVersionCheck -Confirm:$false
            } | Should -Throw '*tf/ptn/example-repo/1.2.3*automated releases are limited to 0.x*'
            Should -Invoke Set-AvmReleaseTagProposalsInternal -Exactly 0
        }
    }

    It 'keeps healthy fleet releases when another module has <Case>' -ForEach @(
        @{ Case = 'a same-target v1 tag first'; Names = @('advanced', 'example-repo'); BadTag = $false }
        @{ Case = 'a same-target v1 tag last'; Names = @('example-repo', 'advanced'); BadTag = $false }
        @{ Case = 'an out-of-range tag'; Names = @('advanced', 'example-repo'); BadTag = $true }
    ) {
        $fixture = New-TerraformReleaseFixture
        InModuleScope Avm.Authoring -Parameters @{ Names = $Names; F = $fixture; BadTag = $BadTag } {
            param($Names, $F, $BadTag)
            Mock Get-AvmTerraformMonorepoIndex {
                foreach ($name in $Names) {
                    @{
                        ModuleId = "avm-ptn-$name"
                        ModulePath = "tf/ptn/$name"
                        Repository = "Azure/terraform-azurerm-avm-ptn-$name"
                        RegistryAddress = "Azure/avm-ptn-$name/azurerm"
                    }
                }
            }
            Mock Get-AvmReleaseRemoteTags {
                if ($Pattern -ceq 'tf/ptn/advanced/*') {
                    $version = if ($BadTag) { '2147483648.0.0' } else { '1.0.0' }
                    @{ 'tf/ptn/advanced/0.9.0' = @{ Commit = $F.Base }; "tf/ptn/advanced/$version" = @{ Commit = $F.Target } }
                }
                else {
                    @{ 'tf/ptn/example-repo/0.1.3' = @{ Commit = $F.Base } }
                }
            }
            Mock Test-AvmTerraformReleaseTreeChanged { $true }
            Mock Get-AvmTerraformReleasePullRequest {
                @{ Number = 42; Title = 'fix: test'; Bump = 'patch'; AdditionalNote = '' }
            }
            $plan = @(Initialize-AvmTerraformReleaseMatrix -Root $F.Root -TargetCommit $F.Target `
                    -SkipModuleVersionCheck -WarningVariable skipped)
            $plan.Tag | Should -BeExactly 'tf/ptn/example-repo/0.1.4'
            if ($BadTag) {
                [string]$skipped[0] | Should -Match 'Skipping Terraform release.*advanced.*supported version range'
                {
                    Initialize-AvmTerraformReleaseMatrix -Root $F.Root -TargetCommit $F.Target `
                        -ModulePath 'tf/ptn/advanced' -SkipModuleVersionCheck
                } | Should -Throw '*exceeds the supported version range*'
            }
            else {
                Initialize-AvmTerraformReleaseMatrix -Root $F.Root -TargetCommit $F.Target `
                    -ModulePath 'tf/ptn/advanced' -SkipModuleVersionCheck | Should -BeNullOrEmpty
            }
        }
    }

    It 'warns about a zero-padded source tag without using it as a baseline' {
        $fixture = New-TerraformReleaseFixture
        InModuleScope Avm.Authoring -Parameters @{
            F = $fixture
            Request = (Get-TestTerraformReleasePullRequest)
        } {
            param($F, $Request)
            Mock Get-AvmReleaseRemoteTags {
                @{ 'tf/ptn/example-repo/0.1.3' = @{ Commit = $F.Base }; 'tf/ptn/example-repo/0.09.0' = @{ Commit = $F.Target } }
            }
            Mock Get-AvmTerraformReleasePullRequest { @($Request) }
            $plan = Initialize-AvmTerraformReleaseMatrix -Root $F.Root `
                -TargetCommit $F.Target -SkipModuleVersionCheck -WarningVariable rejected
            $plan.Tag | Should -BeExactly 'tf/ptn/example-repo/0.1.4'
            [string]$rejected[0] | Should -Match '0\.09\.0.*stable SemVer'
        }
    }

    It 'does not use a newer version that points behind the previous release' {
        $fixture = New-TerraformReleaseFixture
        InModuleScope Avm.Authoring -Parameters @{ F = $fixture } {
            param($F)
            Mock Get-AvmReleaseRemoteTags {
                @{ 'tf/ptn/example-repo/0.1.3' = @{ Commit = $F.Target }; 'tf/ptn/example-repo/0.1.4' = @{ Commit = $F.Base } }
            }
            Mock Get-AvmTerraformReleasePullRequest { throw 'Unexpected PR lookup' }
            {
                Initialize-AvmTerraformReleaseMatrix -Root $F.Root `
                    -ModulePath 'tf/ptn/example-repo' -TargetCommit $F.Target -SkipModuleVersionCheck
            } | Should -Throw '*0.1.3*not an ancestor*0.1.4*'
        }
    }

    It 'uses an unchanged-tree historical tag and counts only the import merge as a PR' {
        $fixture = New-TerraformReleaseFixture
        & git -C $fixture.Root switch --quiet -c imported
        & git -C $fixture.Root commit --quiet --allow-empty -m 'No module change'
        $unchanged = (& git -C $fixture.Root rev-parse HEAD).Trim()
        Add-Content -LiteralPath (Join-Path $fixture.Module 'main.tf') -Value '# Unreleased imported change'
        & git -C $fixture.Root add --all
        & git -C $fixture.Root commit --quiet -m 'Unreleased imported change'
        & git -C $fixture.Root switch --quiet main
        & git -C $fixture.Root merge --quiet --no-ff -m 'Import legacy module' imported
        $merge = (& git -C $fixture.Root rev-parse HEAD).Trim()
        & git -C $fixture.Root commit --quiet --allow-empty -m 'Unrelated main commit'
        $head = (& git -C $fixture.Root rev-parse HEAD).Trim()
        InModuleScope Avm.Authoring -Parameters @{ F = $fixture; Unchanged = $unchanged; Head = $head; Merge = $merge } {
            param($F, $Unchanged, $Head, $Merge)
            Mock Get-AvmReleaseRemoteTags {
                @{
                    'tf/ptn/example-repo/0.1.3' = @{ Commit = $F.Target }
                    'tf/ptn/example-repo/0.1.4' = @{ Commit = $Unchanged; ObjectId = 'b' * 40 }
                }
            }
            Mock Invoke-AvmGitHubApiCollection { throw "Unexpected PR lookup: $Endpoint" }
            Mock Invoke-AvmGitHubApiCollection -ParameterFilter { $Endpoint -ceq "repos/Azure/avm/commits/$Merge/pulls" } {
                @{ number = 42; title = 'chore: import module'; merged_at = '2026-12-03T00:00:00Z'
                    merge_commit_sha = $Merge; labels = @(@{ name = 'patch' }); body = '' }
            }
            $plan = Initialize-AvmTerraformReleaseMatrix -Root $F.Root -ModulePath 'tf/ptn/example-repo' `
                -TargetCommit $Head -SkipModuleVersionCheck
            $plan.Version | Should -BeExactly '0.1.5'
            $plan.PullRequests | Should -Be @(42)
            Should -Invoke Invoke-AvmGitHubApiCollection -Exactly 1
        }
    }

    It 'returns no proposal when no pull request touched the module' {
        $fixture = New-TerraformReleaseFixture
        $plan = InModuleScope Avm.Authoring -Parameters @{ F = $fixture } {
            param($F)
            Mock Get-AvmReleaseRemoteTags { @{} }
            Mock Get-AvmTerraformReleasePullRequest { @() }
            @(Initialize-AvmTerraformReleaseMatrix -Root $F.Root `
                    -TargetCommit $F.Target -SkipModuleVersionCheck)
        }

        $plan | Should -HaveCount 0
    }

    It 'returns no proposal when the module net tree is unchanged from its last tag' {
        $fixture = New-TerraformReleaseFixture
        Set-Content -LiteralPath (Join-Path $fixture.Module 'main.tf') `
            -Value 'terraform {}' -Encoding utf8NoBOM
        & git -C $fixture.Root add --all
        & git -C $fixture.Root commit --quiet -m 'Revert module change'
        $fixture.Target = (& git -C $fixture.Root rev-parse HEAD).Trim()

        $plan = InModuleScope Avm.Authoring -Parameters @{
            F = $fixture
            Request = (Get-TestTerraformReleasePullRequest)
        } {
            param($F, $Request)
            Mock Get-AvmReleaseRemoteTags {
                @{ 'tf/ptn/example-repo/0.1.0' = @{ Commit = $F.Base } }
            }
            Mock Get-AvmTerraformReleasePullRequest { @($Request) }
            $result = @(Initialize-AvmTerraformReleaseMatrix -Root $F.Root `
                    -TargetCommit $F.Target `
                    -SkipModuleVersionCheck)
            Should -Invoke Get-AvmTerraformReleasePullRequest -Exactly 0
            $result
        }

        $plan | Should -HaveCount 0
    }

    It 'ignores a metadata-only merge while releasing a code merge in the same window' {
        $fixture = New-TerraformReleaseFixture
        $childRoot = Join-Path $fixture.Module 'modules' 'helper'
        New-Item -ItemType Directory -Path $childRoot -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $childRoot 'metadata.json') `
            -Value '{"owners":["metadata-owner"]}' -Encoding utf8NoBOM
        & git -C $fixture.Root add --all
        & git -C $fixture.Root commit --quiet -m 'Add child metadata'
        $baseline = (& git -C $fixture.Root rev-parse HEAD).Trim()
        & git -C $fixture.Root switch --quiet -c metadata-window $baseline
        $metadataPath = Join-Path $childRoot 'metadata.json'
        $metadata = Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json -AsHashtable
        $metadata.owners += 'second-owner'
        $metadata | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $metadataPath -Encoding utf8NoBOM
        & git -C $fixture.Root add --all
        & git -C $fixture.Root commit --quiet -m 'Metadata only'
        & git -C $fixture.Root switch --quiet -c release-window $baseline
        & git -C $fixture.Root merge --quiet --no-ff metadata-window -m 'Merge metadata only'
        $metadataMerge = (& git -C $fixture.Root rev-parse HEAD).Trim()
        & git -C $fixture.Root switch --quiet -c code-window
        Remove-Item -LiteralPath $childRoot -Recurse -Force
        Add-Content -LiteralPath (Join-Path $fixture.Module 'main.tf') `
            -Value '# releasable code' -Encoding utf8NoBOM
        & git -C $fixture.Root add --all
        & git -C $fixture.Root commit --quiet -m 'Code change'
        & git -C $fixture.Root switch --quiet release-window
        & git -C $fixture.Root merge --quiet --no-ff code-window -m 'Merge code'
        $codeMerge = (& git -C $fixture.Root rev-parse HEAD).Trim()

        InModuleScope Avm.Authoring -Parameters @{
            F = $fixture
            Base = $baseline
            MetadataMerge = $metadataMerge
            CodeMerge = $codeMerge
        } {
            param($F, $Base, $MetadataMerge, $CodeMerge)
            Mock Get-AvmReleaseRemoteTags {
                @{ 'tf/ptn/example-repo/0.1.0' = @{ Commit = $Base } }
            }
            Mock Invoke-AvmGitHubApiCollection {
                if ($Endpoint -cnotlike "*/commits/$CodeMerge/pulls") {
                    throw "Unexpected PR lookup for metadata-only commit: $Endpoint"
                }
                @{
                    number = 42
                    title = 'fix(example): correct behavior'
                    merged_at = '2026-12-03T00:00:00Z'
                    merge_commit_sha = $CodeMerge
                    labels = @(@{ name = 'patch' })
                    body = ''
                }
            }
            $plan = @(Initialize-AvmTerraformReleaseMatrix -Root $F.Root `
                    -ModulePath 'tf/ptn/example-repo' -TargetCommit $CodeMerge `
                    -SkipModuleVersionCheck)
            $plan | Should -HaveCount 1
            $plan[0].PullRequests | Should -Be @(42)
            $plan[0].Bump | Should -BeExactly 'patch'
            Should -Invoke Invoke-AvmGitHubApiCollection -Exactly 1
            $MetadataMerge | Should -Not -BeNullOrEmpty
        }
    }

    It 'rejects edited PR notes after proposal approval before tag creation' {
        $fixture = New-TerraformReleaseFixture
        InModuleScope Avm.Authoring -Parameters @{
            F = $fixture
            Request = (Get-TestTerraformReleasePullRequest)
        } {
            param($F, $Request)
            Mock Get-AvmReleaseRemoteTags { @{} }
            Mock Get-AvmTerraformReleasePullRequest { @($Request) }
            Mock Set-AvmReleaseTagProposalsInternal
            $proposal = Initialize-AvmTerraformReleaseMatrix -Root $F.Root `
                -TargetCommit $F.Target -SkipModuleVersionCheck
            $Request.AdditionalNote = 'Edited after the approval summary'
            { Set-AvmTerraformReleaseTags -Root $F.Root `
                    -ModulePath 'tf/ptn/example-repo' `
                    -ExpectedTag $proposal.Tag `
                    -ExpectedProposalId $proposal.ProposalId `
                    -TargetCommit $F.Target `
                    -SkipModuleVersionCheck -WhatIf } |
                Should -Throw '*approved Terraform release proposal changed*'
            Should -Invoke Set-AvmReleaseTagProposalsInternal -Exactly 0
        }
    }
}

Describe 'Terraform release pull request validation' {
    It 'ignores prose, commented and fenced headings and stops at the next top-level heading' {
        InModuleScope Avm.Authoring {
            Read-AvmTerraformReleaseAdditionalNote -Body @'
# Summary

See Additional Release Notes below.

<!--
# Additional Release Notes
-->

```markdown
# Additional Release Notes
```

# additional release notes

First line.
<!-- Additional Release Notes placeholder -->

# Links

Not part of the note.
'@ | Should -BeExactly 'First line.'
        }
    }

    It 'treats an HTML-only additional-note placeholder as empty' {
        InModuleScope Avm.Authoring {
            Read-AvmTerraformReleaseAdditionalNote -Body @'
# Additional Release Notes
<!--
Describe the release if needed.
-->
'@ | Should -BeExactly ''
        }
    }

    It 'requires a conventional title and one release label' -TestCases @(
        @{ Title = 'not conventional'; Labels = @('patch'); Error = '*conventional-commit title*' }
        @{ Title = 'fix(example): correct'; Labels = @(); Error = '*exactly one*' }
        @{ Title = 'fix(example): correct'; Labels = @('patch', 'minor'); Error = '*exactly one*' }
        @{ Title = 'fix(example): correct'; Labels = @('no-release'); Error = '*exactly one*' }
    ) {
        param($Title, $Labels, $Error)
        InModuleScope Avm.Authoring -Parameters @{
            Title = $Title
            Labels = $Labels
            Error = $Error
        } {
            param($Title, $Labels, $Error)
            $pull = @{
                number = 42
                title = $Title
                labels = @($Labels | ForEach-Object { @{ name = $_ } })
            }
            { Assert-AvmTerraformReleasePullRequest -PullRequest $pull } |
                Should -Throw $Error
        }
    }

    Describe 'Terraform release pull request discovery' {
        BeforeEach {
            Mock Test-AvmTerraformReleaseCommitMetadataOnly -ModuleName Avm.Authoring { $false }
        }

        It 'maps squash commits to PRs and reads additional notes from the PR body' {
            InModuleScope Avm.Authoring {
                $commit = 'd' * 40
                Mock Invoke-AvmReleaseGit {
                    if ($Arguments[0] -eq 'log') {
                        return [pscustomobject]@{
                            ExitCode = 0
                            StdOut = "$commit`n"
                            StdErr = ''
                        }
                    }
                    throw "Unexpected Git command $($Arguments[0])."
                }
                Mock Invoke-AvmGitHubApiCollection {
                    if ($Endpoint -like '*/commits/*/pulls') {
                        return @(
                            @{
                                number = 42
                                title = 'feat(example): add mode'
                                merged_at = '2026-12-03T00:00:00Z'
                                merge_commit_sha = $commit
                                labels = @(@{ name = 'minor' })
                                body = @'
## Summary

Implementation.

# Additional Release Notes

Upgrade guidance.

# Links

Not part of the note.
'@
                            }
                        )
                    }
                    throw "Unexpected API endpoint $Endpoint."
                }

                $requests = @(Get-AvmTerraformReleasePullRequest `
                        -Root $TestDrive -ModulePath 'tf/ptn/example-repo' `
                        -TargetCommit ('e' * 40) -BaseCommit ('a' * 40))

                $requests | Should -HaveCount 1
                $requests[0].Bump | Should -BeExactly 'minor'
                $requests[0].AdditionalNote |
                    Should -BeExactly 'Upgrade guidance.'
            }
        }

        It 'does not read additional notes from a subheading' {
            InModuleScope Avm.Authoring {
                $commit = 'd' * 40
                Mock Invoke-AvmReleaseGit {
                    [pscustomobject]@{
                        ExitCode = 0
                        StdOut = "$commit`n"
                        StdErr = ''
                    }
                }
                Mock Invoke-AvmGitHubApiCollection {
                    if ($Endpoint -like '*/commits/*/pulls') {
                        return @(
                            @{
                                number = 42
                                title = 'fix(example): correct mode'
                                merged_at = '2026-12-03T00:00:00Z'
                                merge_commit_sha = $commit
                                labels = @(@{ name = 'patch' })
                                body = '## Additional Release Notes'
                            }
                        )
                    }
                    throw "Unexpected API endpoint $Endpoint."
                }

                $request = Get-AvmTerraformReleasePullRequest `
                        -Root $TestDrive -ModulePath 'tf/ptn/example-repo' `
                        -TargetCommit ('e' * 40)
                $request.AdditionalNote | Should -BeExactly ''
            }
        }
    }

    It 'accepts one valid conventional release label' -TestCases @(
        @{ Label = 'patch' }
        @{ Label = 'minor' }
        @{ Label = 'major' }
    ) {
        param($Label)
        InModuleScope Avm.Authoring -Parameters @{ Label = $Label } {
            param($Label)
            Assert-AvmTerraformReleasePullRequest -PullRequest @{
                number = 42
                title = 'fix(example)!: correct'
                labels = @(@{ name = $Label })
            } | Should -BeExactly $Label
        }
    }
}
