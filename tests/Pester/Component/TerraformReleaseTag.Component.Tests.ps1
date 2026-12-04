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

    It 'repairs a missing source Release without creating or moving a tag' {
        Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
            throw 'Release repair must not invoke Git.'
        }
        Mock Invoke-AvmGitHubApi -ModuleName Avm.Authoring {
            param($Endpoint, $Method, $AllowNotFound, $Body)
            if ($null -eq $Method -or $Method -ceq 'GET') { return $null }
            [pscustomobject]@{ id = 1; body = [string]$Body.body }
        }

        InModuleScope Avm.Authoring -Parameters @{
            Tag = $script:proposal.Tag
            Body = $script:annotation
        } {
            param($Tag, $Body)
            Set-AvmTerraformSourceReleaseInternal -Tag $Tag -Body $Body
        }

        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
        Should -Invoke Invoke-AvmGitHubApi -ModuleName Avm.Authoring -Exactly 1 `
            -ParameterFilter {
                $Method -ceq 'POST' -and
                $Body.tag_name -ceq $script:proposal.Tag -and
                $Body.body -ceq $script:annotation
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
