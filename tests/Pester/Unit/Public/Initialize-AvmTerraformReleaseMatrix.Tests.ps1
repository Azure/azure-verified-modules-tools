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
  "repository": "Azure/terraform-azurerm-avm-ptn-example-repo",
  "registryAddress": "Azure/avm-ptn-example-repo/azurerm"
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
            Mode = 'publishing-only'
            ModuleId = 'avm-ptn-example-repo'
            ModulePath = 'tf/ptn/example-repo'
            Repository = 'Azure/terraform-azurerm-avm-ptn-example-repo'
            RegistryAddress = 'Azure/avm-ptn-example-repo/azurerm'
            Environment = 'tf-avm-ptn-example-repo'
            ReleaseEnvironment = 'tf-avm-ptn-example-repo-release'
        }
    }

    function Get-TestTerraformReleasePullRequest {
        param(
            [string] $Bump = 'patch',
            [long] $Number = 42,
            [string] $Title = 'fix(example): correct behavior',
            [object[]] $AdditionalNotes = @()
        )

        [pscustomobject]@{
            Number = $Number
            Title = $Title
            Bump = $Bump
            MergeCommit = 'd' * 40
            MergedAt = [datetimeoffset]'2026-12-03T00:00:00Z'
            AdditionalNotes = $AdditionalNotes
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
                    -Title 'feat(example): add mode' -AdditionalNotes @(
                        [pscustomobject]@{
                            Path = 'tf/ptn/example-repo/.release-notes/03122026120000.md'
                            Content = 'Additional upgrade guidance.'
                        }
                    )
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

    It 'does not treat a legacy record as publishing permission' {
        $fixture = New-TerraformReleaseFixture
        InModuleScope Avm.Authoring -Parameters @{
            F = $fixture
            P = (Get-TestTerraformPublishingModule)
            Request = (Get-TestTerraformReleasePullRequest)
        } {
            param($F, $P, $Request)
            $P.Mode = 'legacy'
            Mock Get-AvmReleaseRemoteTags { @{} }
            Mock Get-AvmTerraformReleasePullRequest { @($Request) }
            { Initialize-AvmTerraformReleaseMatrix -Root $F.Root `
                    -TargetCommit $F.Target -OnboardingModule @($P) `
                    -SkipModuleVersionCheck } |
                Should -Throw '*exactly one trusted publishing-only*'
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
    It 'requires a conventional title and one release label' -TestCases @(
        @{ Title = 'not conventional'; Labels = @('patch'); Error = '*conventional-commit title*' }
        @{ Title = 'fix(example): correct'; Labels = @(); Error = '*exactly one*' }
        @{ Title = 'fix(example): correct'; Labels = @('patch', 'minor'); Error = '*exactly one*' }
        @{ Title = 'fix(example): correct'; Labels = @('no-release'); Error = '*cannot use no-release*' }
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
        It 'maps squash commits to PRs and reads only added module release notes' {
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
                    if ($Arguments[0] -eq 'show') {
                        return [pscustomobject]@{
                            ExitCode = 0
                            StdOut = "Upgrade guidance.`n"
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
                            }
                        )
                    }
                    if ($Endpoint -like '*/pulls/42/files') {
                        return @(
                            @{
                                status = 'added'
                                filename = 'tf/ptn/example-repo/.release-notes/03122026120000.md'
                            }
                            @{
                                status = 'modified'
                                filename = 'tf/ptn/example-repo/.release-notes/03122026120100.md'
                            }
                            @{
                                status = 'added'
                                filename = 'tf/ptn/other/.release-notes/03122026120200.md'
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
                $requests[0].AdditionalNotes | Should -HaveCount 1
                $requests[0].AdditionalNotes[0].Content |
                    Should -BeExactly 'Upgrade guidance.'
            }
        }

        It 'rejects malformed module release-note names' {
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
                            }
                        )
                    }
                    return @(
                        @{
                            status = 'added'
                            filename = 'tf/ptn/example-repo/.release-notes/latest.md'
                        }
                    )
                }

                { Get-AvmTerraformReleasePullRequest `
                        -Root $TestDrive -ModulePath 'tf/ptn/example-repo' `
                        -TargetCommit ('e' * 40) } |
                    Should -Throw '*invalid release note*'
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
