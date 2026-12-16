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

    It 'stops immediately before push when the required remote branch moves' {
        & git -C $script:root push --quiet origin main
        Set-Content -LiteralPath (Join-Path $script:root 'main.tf') `
            -Value 'terraform { required_version = ">= 1.5.0" }'
        & git -C $script:root commit --quiet -am 'Move main'
        & git -C $script:root push --quiet origin main

        InModuleScope Avm.Authoring -Parameters @{
            Root = $script:root
            Proposal = $script:proposal
            Target = $script:target
        } {
            param($Root, $Proposal, $Target)
            {
                Set-AvmReleaseTagProposalsInternal `
                    -Root $Root -TargetCommit $Target -Proposal @($Proposal) `
                    -RequiredRemoteBranch 'refs/heads/main' -Confirm:$false
            } | Should -Throw '*required remote branch*changed*'
        }
        (& git --git-dir $script:remote rev-parse `
                -q --verify "refs/tags/$($script:proposal.Tag)").Count |
            Should -Be 0
    }

    It 'leaves emergency tags alone, starts the next PR range after them, and verifies approved retries' {
        $modulePath = 'tf/ptn/example-repo'
        $origin = 'https://github.com/Azure/avm.git'
        & git -C $script:root remote set-url origin $origin
        & git -C $script:root config "url.$($script:remote).insteadOf" $origin
        (& git -C $script:root remote get-url origin).Trim() | Should -BeExactly $script:remote
        (& git -C $script:root remote get-url --push origin).Trim() | Should -BeExactly $script:remote
        & git -C $script:root tag 'v0.1.3' $script:target
        & git -C $script:root tag -a "$modulePath/0.1.3" -m 'Imported from Azure/terraform-azurerm-avm-ptn-example-repo v0.1.3' $script:target
        & git -C $script:root push --quiet origin "refs/tags/$modulePath/0.1.3"
        $module = New-Item -ItemType Directory -Path (Join-Path $script:root $modulePath) -Force
        @{
            '$schema' = 'https://raw.githubusercontent.com/Azure/azure-verified-modules-tools/main/src/Avm.Authoring/Resources/Schemas/v1/avm-module-metadata.schema.json'
            moduleDisplayName = 'Example repository'
            moduleDescription = 'Example repository.'
            canonicalType = 'example/repository'
            owners = @()
            telemetryIdPrefix = '46d3xtrf.ptn.a1b2c3d'
            moduleId = 'avm-ptn-example-repo'
            repository = 'Azure/terraform-azurerm-avm-ptn-example-repo'
        } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $module.FullName 'metadata.json')
        $moduleFile = Join-Path $module.FullName 'main.tf'
        Set-Content -LiteralPath $moduleFile -Value 'terraform {}'
        & git -C $script:root add --all
        & git -C $script:root commit --quiet -m 'Emergency module change'
        $emergency = (& git -C $script:root rev-parse HEAD).Trim()
        Mock Invoke-AvmGitHubApiCollection -ModuleName Avm.Authoring {
            $commit = ($Endpoint -split '/')[-2]
            @{
                number = if ($commit -eq $emergency) { 41 } else { 42 }
                title = 'fix: fixture change'
                body = ''
                labels = @(@{ name = 'patch' })
                merged_at = '2026-12-03T00:00:00Z'
                merge_commit_sha = $commit
            }
        }
        $planArgs = @{ Root = $script:root; ModulePath = $modulePath; TargetCommit = $emergency; SkipModuleVersionCheck = $true }
        $approved = Initialize-AvmTerraformReleaseMatrix @planArgs
        $approved.Version | Should -BeExactly '0.1.4'
        (& git -C $script:root cat-file -t 'v0.1.3').Trim() | Should -BeExactly 'commit'
        & git -C $script:root tag -a $approved.Tag -m 'Human-written emergency notes'
        & git -C $script:root push --quiet origin main "refs/tags/$($approved.Tag)"
        $manualObject = (& git --git-dir $script:remote rev-parse "refs/tags/$($approved.Tag)").Trim()

        @(Initialize-AvmTerraformReleaseMatrix @planArgs) | Should -HaveCount 0
        { Set-AvmTerraformReleaseTags @planArgs -ExpectedTag $approved.Tag `
                -ExpectedProposalId $approved.ProposalId -Confirm:$false } | Should -Throw '*annotation differs*'
        (& git --git-dir $script:remote rev-parse "refs/tags/$($approved.Tag)").Trim() | Should -BeExactly $manualObject

        Set-Content -LiteralPath $moduleFile -Value 'terraform { required_version = ">= 1.5.0" }'
        & git -C $script:root commit --quiet -am 'Later module change'
        & git -C $script:root push --quiet origin main
        $planArgs.TargetCommit = (& git -C $script:root rev-parse HEAD).Trim()
        $next = Initialize-AvmTerraformReleaseMatrix @planArgs
        $next.Version | Should -BeExactly '0.1.5'
        $next.PullRequests | Should -Be @(42)
        $publishArgs = @{ ExpectedTag = $next.Tag; ExpectedProposalId = $next.ProposalId; Confirm = $false }
        (Set-AvmTerraformReleaseTags @planArgs @publishArgs).Created | Should -BeTrue
        (Set-AvmTerraformReleaseTags @planArgs @publishArgs).Reused | Should -BeTrue

        & git -C $script:root tag "$modulePath/0.1.6"
        & git -C $script:root push --quiet origin "refs/tags/$modulePath/0.1.6"
        { Initialize-AvmTerraformReleaseMatrix @planArgs } | Should -Throw '*Import tags must be annotated in the monorepo*'
    }

}
