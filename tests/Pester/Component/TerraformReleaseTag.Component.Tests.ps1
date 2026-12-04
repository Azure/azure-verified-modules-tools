#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $script:repoRoot = (Resolve-Path (
            Join-Path $PSScriptRoot '..' '..' '..')).Path
    Import-Module (Join-Path $script:repoRoot 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') `
        -Force
    $script:previousToken = $env:GITHUB_TOKEN
}

AfterAll {
    if ($null -eq $script:previousToken) {
        Remove-Item Env:GITHUB_TOKEN -ErrorAction SilentlyContinue
    }
    else {
        $env:GITHUB_TOKEN = $script:previousToken
    }
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Component: Terraform release tag identity' -Tag Component {
    BeforeEach {
        $script:remote = Join-Path $TestDrive (
            'remote-' + [guid]::NewGuid().ToString('N') + '.git')
        $script:root = Join-Path $TestDrive (
            'source-' + [guid]::NewGuid().ToString('N'))
        & git init --quiet --bare $script:remote
        & git init --quiet -b main $script:root
        & git -C $script:root config user.name 'azure-verified-modules[bot]'
        & git -C $script:root config user.email `
            '187664033+azure-verified-modules[bot]@users.noreply.github.com'
        & git -C $script:root remote add origin $script:remote
        Set-Content -LiteralPath (Join-Path $script:root 'main.tf') `
            -Value 'terraform {}' -Encoding utf8NoBOM
        & git -C $script:root add --all
        & git -C $script:root commit --quiet -m 'fixture'
        $script:target = (& git -C $script:root rev-parse HEAD).Trim()
        $env:GITHUB_TOKEN = 'fixture-not-a-real-token'
        $script:annotation = @"
# Release

- Keep **Markdown**
- Preserve trailing spaces  
"@
        $script:proposal = [pscustomobject]@{
            Module = 'tf/ptn/example-repo'
            Tag = 'tf/ptn/example-repo/0.1.0'
            Commit = $script:target
            Annotation = $script:annotation
            TaggerName = 'azure-verified-modules[bot]'
            TaggerEmail = '187664033+azure-verified-modules[bot]@users.noreply.github.com'
            Reused = $false
            Created = $false
        }
    }

    It 'creates and revalidates exact annotated tag bytes and identity' {
        InModuleScope Avm.Authoring -Parameters @{
            Root = $script:root
            Proposal = $script:proposal
            Target = $script:target
        } {
            param($Root, $Proposal, $Target)
            $result = @(Set-AvmReleaseTagProposalsInternal `
                    -Root $Root -TargetCommit $Target `
                    -Proposal @($Proposal) -Confirm:$false)[0]
            $result.Created | Should -BeTrue
        }

        (& git -C $script:root cat-file -t $script:proposal.Tag).Trim() |
            Should -BeExactly 'tag'
        $raw = ((& git -C $script:root cat-file tag $script:proposal.Tag) -join "`n")
        $raw | Should -Match 'tagger azure-verified-modules\[bot\] <187664033\+azure-verified-modules\[bot\]@users\.noreply\.github\.com>'
        ($raw -split "`r?`n`r?`n", 2)[1] |
            Should -BeExactly $script:annotation
        InModuleScope Avm.Authoring -Parameters @{
            Body = ($raw -split "`r?`n`r?`n", 2)[1]
            Expected = $script:annotation
        } {
            param($Body, $Expected)
            { Assert-AvmReleaseBodyInternal -Body $Body `
                    -Expected $Expected } | Should -Not -Throw
            { Assert-AvmReleaseBodyInternal -Body "$Body changed" `
                    -Expected $Expected } | Should -Throw '*approved tag annotation*'
        }

        $reused = $script:proposal | Select-Object *
        $reused.Reused = $true
        $reused.Annotation = "# Different`n"
        InModuleScope Avm.Authoring -Parameters @{
            Root = $script:root
            Proposal = $reused
            Target = $script:target
        } {
            param($Root, $Proposal, $Target)
            { Set-AvmReleaseTagProposalsInternal `
                    -Root $Root -TargetCommit $Target `
                    -Proposal @($Proposal) -Confirm:$false } |
                Should -Throw '*annotation*'
        }
    }

    It 'revalidates remote annotation after an ambiguous push outcome' {
        & git -C $script:root `
            -c 'user.name=azure-verified-modules[bot]' `
            -c 'user.email=187664033+azure-verified-modules[bot]@users.noreply.github.com' `
            tag --annotate --cleanup=verbatim `
            --message '# Wrong' $script:proposal.Tag $script:target
        & git -C $script:root push --quiet origin `
            "refs/tags/$($script:proposal.Tag):refs/tags/$($script:proposal.Tag)"
        & git -C $script:root tag --delete $script:proposal.Tag | Out-Null
        & git -C $script:root `
            -c 'user.name=azure-verified-modules[bot]' `
            -c 'user.email=187664033+azure-verified-modules[bot]@users.noreply.github.com' `
            tag --annotate --cleanup=verbatim `
            --message $script:annotation $script:proposal.Tag $script:target
        Mock Invoke-AvmProcess -ModuleName Avm.Authoring -ParameterFilter {
            $ArgumentList -contains 'push'
        } {
            [pscustomobject]@{
                ExitCode = 1
                StdOut = ''
                StdErr = 'fixture ambiguous push'
            }
        }

        InModuleScope Avm.Authoring -Parameters @{
            Root = $script:root
            Proposal = $script:proposal
            Target = $script:target
        } {
            param($Root, $Proposal, $Target)
            { Set-AvmReleaseTagProposalsInternal `
                    -Root $Root -TargetCommit $Target `
                    -Proposal @($Proposal) -Confirm:$false } |
                Should -Throw '*annotation differs*'
        }
    }

    It 'repairs exactly one Release from a pushed tag after main advances and PR notes change' {
        $module = New-Item -ItemType Directory -Path (Join-Path $script:root 'tf' 'ptn' 'example-repo') -Force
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
'@ | Set-Content -LiteralPath (Join-Path $module.FullName 'metadata.json')
        & git -C $script:root add --all
        & git -C $script:root commit --quiet -m 'Add module'
        $taggedCommit = (& git -C $script:root rev-parse HEAD).Trim()
        InModuleScope Avm.Authoring -Parameters @{
            Root = $script:root
            Remote = $script:remote
            Target = $taggedCommit
            Tag = $script:proposal.Tag
        } {
            param($Root, $Remote, $Target, $Tag)
            $proposal = [pscustomobject]@{
                ModuleId = 'avm-ptn-example-repo'
                ModulePath = 'tf/ptn/example-repo'
                Repository = 'Azure/terraform-azurerm-avm-ptn-example-repo'
                Tag = $Tag
                Bump = 'minor'
                PullRequests = @([long]42)
                Notes = "## Pull requests`n- #42 feat: original [minor]`n`n### Original notes"
                TargetCommit = $Target
                Reused = $false
                Created = $false
            }
            Add-AvmTerraformReleaseProvenance -Proposal $proposal
            $result = Set-AvmReleaseTagProposalsInternal -Root $Root `
                -TargetCommit $Target -Proposal @($proposal) -Confirm:$false
            $result.Created | Should -BeTrue
            $tagSha = (& git "--git-dir=$Remote" rev-parse "refs/tags/$Tag").Trim()
            $message = ((& git "--git-dir=$Remote" cat-file tag $tagSha) -join "`n").Split("`n`n", 2)[1]
            $api = @{ Failed = $false; Release = $null; PullBody = $proposal.Notes }
            Mock Invoke-AvmGitHubApiCollection { throw "Must not replan from PR: $($api.PullBody)" }
            Mock Invoke-AvmGitHubApi {
                if ($Endpoint -like '*/git/ref/tags/*') {
                    return @{ ref = "refs/tags/$Tag"; object = @{ type = 'tag'; sha = $tagSha } }
                }
                if ($Endpoint -like '*/git/tags/*') {
                    return @{
                        sha = $tagSha; tag = $Tag; message = $message
                        object = @{ type = 'commit'; sha = $Target }
                        tagger = @{ name = $proposal.TaggerName; email = $proposal.TaggerEmail }
                    }
                }
                if ($Method -ceq 'POST') {
                    if (-not $api.Failed) {
                        $api.Failed = $true
                        throw 'Injected Release failure'
                    }
                    $api.Release = $Body
                    return $api.Release
                }
                return $api.Release
            }
            { Set-AvmTerraformSourceReleaseInternal -Tag $Tag -Body $proposal.Annotation } |
                Should -Throw '*Injected Release failure*'
            & git -C $Root commit --quiet --allow-empty -m 'Advance main'
            (& git -C $Root rev-parse HEAD).Trim() | Should -Not -Be $Target
            & git -C $Root checkout --quiet --detach $Target
            & git -C $Root remote set-url origin 'https://github.com/Azure/avm.git'
            $api.PullBody = 'Edited PR notes'
            $localRefs = & git -C $Root show-ref
            $remoteRefs = & git "--git-dir=$Remote" show-ref
            Mock Invoke-AvmProcess -ParameterFilter { $ArgumentList[0] -notin @('config', 'rev-parse') } {
                throw 'Repair must not modify or fetch Git refs.'
            }
            $repair = Get-AvmTerraformReleaseRepairPlan -Root $Root -TargetCommit $Target -Tag $Tag
            $repair.ProposalId | Should -BeExactly $proposal.ProposalId
            foreach ($attempt in 1, 2) {
                Repair-AvmTerraformSourceRelease -Root $Root -TargetCommit $Target `
                    -Tag $Tag -ExpectedProposalId $repair.ProposalId
            }
            $api.Release.tag_name | Should -BeExactly $Tag
            $api.Release.body | Should -BeExactly $proposal.Annotation
            Should -Invoke Invoke-AvmGitHubApi -Exactly 2 -ParameterFilter { $Method -ceq 'POST' }
            Should -Invoke Invoke-AvmGitHubApiCollection -Exactly 0
            (& git -C $Root show-ref) | Should -Be $localRefs
            (& git "--git-dir=$Remote" show-ref) | Should -Be $remoteRefs
        }
    }

    It 'rejects an existing source Release body that differs from its verified tag' {
        Mock Invoke-AvmGitHubApi -ModuleName Avm.Authoring {
            param($Method)
            if ($Method -ceq 'POST') { throw 'A differing Release must not be overwritten.' }
            [pscustomobject]@{ body = '# Different' }
        }

        InModuleScope Avm.Authoring -Parameters @{
            Tag = $script:proposal.Tag
            Body = $script:annotation
        } {
            param($Tag, $Body)
            { Set-AvmTerraformSourceReleaseInternal -Tag $Tag -Body $Body } |
                Should -Throw '*approved tag annotation*'
        }
    }
}
