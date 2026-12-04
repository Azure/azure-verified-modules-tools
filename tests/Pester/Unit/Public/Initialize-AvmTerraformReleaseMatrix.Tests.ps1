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

    function Get-TestTerraformPublishingModule {
        [pscustomobject]@{
            ModuleId = 'avm-ptn-example-repo'
            ModulePath = 'tf/ptn/example-repo'
            Repository = 'Azure/terraform-azurerm-avm-ptn-example-repo'
            Environment = 'tf-avm-ptn-example-repo'
            ReleaseEnvironment = 'tf-avm-ptn-example-repo-release'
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
    It 'derives the highest bump, canonical tag, and PR-based notes' {
        $fixture = New-TerraformReleaseFixture
        $plan = InModuleScope Avm.Authoring -Parameters @{
            F = $fixture
            P = (Get-TestTerraformPublishingModule)
            Requests = @(
                Get-TestTerraformReleasePullRequest -Number 42 -Bump patch
                Get-TestTerraformReleasePullRequest -Number 43 -Bump minor `
                    -Title 'feat(example): add mode' `
                    -AdditionalNote 'Additional upgrade guidance.'
            )
        } {
            param($F, $P, $Requests)
            Mock Get-AvmReleaseRemoteTags {
                @{ 'tf/ptn/example-repo/0.1.0' = $F.Base }
            }
            Mock Get-AvmTerraformReleasePullRequest { $Requests }
            Initialize-AvmTerraformReleaseMatrix -Root $F.Root `
                -TargetCommit $F.Target -OnboardingModule @($P) `
                -SkipModuleVersionCheck
        }

        $plan | Should -HaveCount 1
        $plan[0].Version | Should -BeExactly '0.2.0'
        $plan[0].Tag | Should -BeExactly 'tf/ptn/example-repo/0.2.0'
        $plan[0].Bump | Should -BeExactly 'minor'
        $plan[0].PullRequests | Should -Be @(42, 43)
        $plan[0].Notes | Should -Match '#42 fix\(example\): correct behavior \[patch\]'
        $plan[0].Notes | Should -Match '#43 feat\(example\): add mode \[minor\]'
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
            P = (Get-TestTerraformPublishingModule)
            Request = (Get-TestTerraformReleasePullRequest -Bump major)
        } {
            param($F, $P, $Request)
            Mock Get-AvmReleaseRemoteTags {
                @{ 'tf/ptn/example-repo/0.3.4' = $F.Base }
            }
            Mock Get-AvmTerraformReleasePullRequest { @($Request) }
            Initialize-AvmTerraformReleaseMatrix -Root $F.Root `
                -TargetCommit $F.Target -OnboardingModule @($P) `
                -SkipModuleVersionCheck
        }

        $plan[0].Version | Should -BeExactly '0.4.0'
    }

    It 'bumps major after version 1.0.0' {
        $fixture = New-TerraformReleaseFixture
        $plan = InModuleScope Avm.Authoring -Parameters @{
            F = $fixture
            P = (Get-TestTerraformPublishingModule)
            Request = (Get-TestTerraformReleasePullRequest -Bump major)
        } {
            param($F, $P, $Request)
            Mock Get-AvmReleaseRemoteTags {
                @{ 'tf/ptn/example-repo/1.2.3' = $F.Base }
            }
            Mock Get-AvmTerraformReleasePullRequest { @($Request) }
            Initialize-AvmTerraformReleaseMatrix -Root $F.Root `
                -TargetCommit $F.Target -OnboardingModule @($P) `
                -SkipModuleVersionCheck
        }

        $plan[0].Version | Should -BeExactly '2.0.0'
    }

    It 'rejects a zero-padded source tag instead of normalizing it' {
        $fixture = New-TerraformReleaseFixture
        InModuleScope Avm.Authoring -Parameters @{
            F = $fixture
            P = (Get-TestTerraformPublishingModule)
            Request = (Get-TestTerraformReleasePullRequest)
        } {
            param($F, $P, $Request)
            Mock Get-AvmReleaseRemoteTags {
                @{ 'tf/ptn/example-repo/0.01.0' = $F.Base }
            }
            Mock Get-AvmTerraformReleasePullRequest { @($Request) }
            {
                Initialize-AvmTerraformReleaseMatrix -Root $F.Root `
                    -TargetCommit $F.Target -OnboardingModule @($P) `
                    -SkipModuleVersionCheck
            } | Should -Throw '*stable SemVer*'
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
            P = (Get-TestTerraformPublishingModule)
            Request = (Get-TestTerraformReleasePullRequest)
        } {
            param($F, $P, $Request)
            Mock Get-AvmReleaseRemoteTags {
                @{ 'tf/ptn/example-repo/0.1.0' = $F.Base }
            }
            Mock Get-AvmTerraformReleasePullRequest { @($Request) }
            $result = @(Initialize-AvmTerraformReleaseMatrix -Root $F.Root `
                    -TargetCommit $F.Target -OnboardingModule @($P) `
                    -SkipModuleVersionCheck)
            Should -Invoke Get-AvmTerraformReleasePullRequest -Exactly 0
            $result
        }

        $plan | Should -HaveCount 0
    }

    It 'requires exactly one trusted publishing-only match for a proposal' {
        $fixture = New-TerraformReleaseFixture
        InModuleScope Avm.Authoring -Parameters @{
            F = $fixture
            Request = (Get-TestTerraformReleasePullRequest)
        } {
            param($F, $Request)
            Mock Get-AvmReleaseRemoteTags { @{} }
            Mock Get-AvmTerraformReleasePullRequest { @($Request) }
            { Initialize-AvmTerraformReleaseMatrix -Root $F.Root `
                    -TargetCommit $F.Target -SkipModuleVersionCheck } |
                Should -Throw '*exactly one trusted publishing-only*'
        }
    }

    It 'does not treat conflicting protected metadata mapping as publishing permission' {
        $fixture = New-TerraformReleaseFixture
        InModuleScope Avm.Authoring -Parameters @{
            F = $fixture
            P = (Get-TestTerraformPublishingModule)
            Request = (Get-TestTerraformReleasePullRequest)
        } {
            param($F, $P, $Request)
            $P.Repository = 'Azure/terraform-azurerm-avm-ptn-other'
            Mock Get-AvmReleaseRemoteTags { @{} }
            Mock Get-AvmTerraformReleasePullRequest { @($Request) }
            { Initialize-AvmTerraformReleaseMatrix -Root $F.Root `
                    -TargetCommit $F.Target -OnboardingModule @($P) `
                    -SkipModuleVersionCheck } |
                Should -Throw '*does not match module ID*'
        }
    }

    It 'reuses a canonical tag already pointing at the target' {
        $fixture = New-TerraformReleaseFixture
        $plan = InModuleScope Avm.Authoring -Parameters @{
            F = $fixture
            P = (Get-TestTerraformPublishingModule)
            Request = (Get-TestTerraformReleasePullRequest)
        } {
            param($F, $P, $Request)
            Mock Get-AvmReleaseRemoteTags {
                @{
                    'tf/ptn/example-repo/0.1.0' = $F.Base
                    'tf/ptn/example-repo/0.1.1' = $F.Target
                }
            }
            Mock Get-AvmTerraformReleasePullRequest { @($Request) }
            @(Initialize-AvmTerraformReleaseMatrix -Root $F.Root `
                    -TargetCommit $F.Target -OnboardingModule @($P) `
                    -SkipModuleVersionCheck)
        }

        $plan[0].Tag | Should -BeExactly 'tf/ptn/example-repo/0.1.1'
        $plan[0].Reused | Should -BeTrue
    }

    It 'can replan an existing tag after unrelated main work advances' {
        $fixture = New-TerraformReleaseFixture
        Set-Content -LiteralPath (Join-Path $fixture.Root 'NOTICE.md') `
            -Value 'unrelated' -Encoding utf8NoBOM
        & git -C $fixture.Root add --all
        & git -C $fixture.Root commit --quiet -m 'Advance unrelated main'
        & git -C $fixture.Root checkout --quiet --detach $fixture.Target

        $plan = InModuleScope Avm.Authoring -Parameters @{
            F = $fixture
            P = (Get-TestTerraformPublishingModule)
            Request = (Get-TestTerraformReleasePullRequest)
        } {
            param($F, $P, $Request)
            Mock Get-AvmReleaseRemoteTags {
                @{
                    'tf/ptn/example-repo/0.1.0' = $F.Base
                    'tf/ptn/example-repo/0.1.1' = $F.Target
                }
            }
            Mock Get-AvmTerraformReleasePullRequest { @($Request) }
            @(Initialize-AvmTerraformReleaseMatrix -Root $F.Root `
                    -TargetCommit $F.Target -OnboardingModule @($P) `
                    -SkipModuleVersionCheck)
        }

        $plan | Should -HaveCount 1
        $plan[0].Tag | Should -BeExactly 'tf/ptn/example-repo/0.1.1'
        $plan[0].Reused | Should -BeTrue
    }

    It 'rejects a changed approved proposal before tag creation' {
        $fixture = New-TerraformReleaseFixture
        InModuleScope Avm.Authoring -Parameters @{
            F = $fixture
            P = (Get-TestTerraformPublishingModule)
            Request = (Get-TestTerraformReleasePullRequest)
        } {
            param($F, $P, $Request)
            Mock Get-AvmReleaseRemoteTags { @{} }
            Mock Get-AvmTerraformReleasePullRequest { @($Request) }
            Mock Set-AvmReleaseTagProposalsInternal
            { Set-AvmTerraformReleaseTags -Root $F.Root `
                    -ModulePath 'tf/ptn/example-repo' `
                    -ExpectedTag 'tf/ptn/example-repo/0.0.1' `
                    -ExpectedProposalId ('0' * 64) `
                    -TargetCommit $F.Target -OnboardingModule @($P) `
                    -SkipModuleVersionCheck -WhatIf } |
                Should -Throw '*approved Terraform release proposal changed*'
            Should -Invoke Set-AvmReleaseTagProposalsInternal -Exactly 0
        }
    }
}

Describe 'Terraform release pull request validation' {
    It 'extracts a case-insensitive final additional-note section' {
        InModuleScope Avm.Authoring {
            Read-AvmTerraformReleaseAdditionalNote -Body @'
# Summary

Change.

# additional release notes

First line.
<!-- placeholder -->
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

        It 'rejects malformed additional release-note headings' {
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

                { Get-AvmTerraformReleasePullRequest `
                        -Root $TestDrive -ModulePath 'tf/ptn/example-repo' `
                        -TargetCommit ('e' * 40) } |
                        Should -Throw '*heading is malformed*'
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
