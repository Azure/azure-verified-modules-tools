#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $script:repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    Import-Module (Join-Path $script:repoRoot 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force
    . (Join-Path $PSScriptRoot '..' '..' '..' 'scripts' 'bicep-workflows' 'Release.ps1')
    . (Join-Path $PSScriptRoot '..' '..' '..' 'scripts' 'bicep-workflows' 'Invoke-AvmBicepReleaseAudit.ps1')
    $script:savedEnvironment = @{}
    foreach ($name in @('GITHUB_REPOSITORY', 'GITHUB_REF', 'GITHUB_TOKEN')) {
        $script:savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
    }
    $script:modulePath = 'avm/res/mock/widget'
    $script:target = 'a' * 40
    $script:base = 'b' * 40
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
    foreach ($name in $script:savedEnvironment.Keys) {
        $value = $script:savedEnvironment[$name]
        [Environment]::SetEnvironmentVariable($name, $(if ($null -eq $value) { [NullString]::Value } else { $value }))
    }
}

Describe 'Component: Bicep workflow release-tag safeguards' -Tag Component {
    BeforeEach {
        $script:root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $folder = Join-Path $script:root $script:modulePath
        $null = New-Item -ItemType Directory -Path $folder -Force
        [IO.File]::WriteAllText((Join-Path $folder 'main.json'), '{}')
        [IO.File]::WriteAllText((Join-Path $folder 'version.json'), '{"version":"1.2"}')
        $env:GITHUB_REPOSITORY = 'Azure/bicep-registry-modules'
        $env:GITHUB_REF = 'refs/heads/main'
        $env:GITHUB_TOKEN = 'fixture-not-a-real-token'
        $script:remote = 'https://github.com/Azure/bicep-registry-modules'
        $script:head = $script:target
        $script:previousVersion = '{"version":"1.2"}'
        $script:diff = "$script:modulePath/main.json"
        $script:remoteTags = ''
        $script:pushExitCode = 0
        $script:concurrentTarget = ''
        Mock Invoke-AvmReleaseGit -ModuleName Avm.Authoring {
            $code = 0
            $output = switch ($Arguments[0]) {
                'rev-parse' {
                    if ($Arguments[1] -eq '-q') { $code = 1; '' } else { $script:head }
                }

                'remote' { $script:remote }
                'status' { '' }
                'cat-file' { '' }
                'diff' { $script:diff }
                'show' { $script:previousVersion }
                'ls-remote' { $script:remoteTags }
                'check-ref-format' { '' }
                default { throw "Unexpected Git read: $($Arguments[0])" }
            }
            [pscustomobject]@{ ExitCode = $code; StdOut = [string]$output; StdErr = '' }
        }
        Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
            if ($ArgumentList -notcontains 'tag' -and $ArgumentList -notcontains 'push') {
                throw "Unexpected Git mutation: $($ArgumentList -join ' ')"
            }
            if ($ArgumentList[0] -eq 'push') {
                if ($script:concurrentTarget) {
                    $script:remoteTags = "$script:concurrentTarget`trefs/tags/$script:modulePath/1.2.0"
                }
                [pscustomobject]@{ ExitCode = $script:pushExitCode; StdOut = ''; StdErr = 'fixture push outcome' }
            }
            else { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
        }
    }

    It 'previews proposed tags without creating or pushing them' {
        $result = @(Set-AvmWorkflowReleaseTags -Root $script:root -ModulePath $script:modulePath -TargetCommit $script:target -BaseCommit $script:base -WhatIf)
        $result.Count | Should -Be 1
        $result[0].Tag | Should -BeExactly "$script:modulePath/1.2.0"
        $result[0].Created | Should -BeFalse
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
    }

    It 'preserves explicit preview and confirmation preferences at tag mutation' {
        Mock Set-AvmReleaseTagProposalsInternal -ModuleName Avm.Authoring
        $null = Set-AvmWorkflowReleaseTags -Root $script:root `
            -ModulePath $script:modulePath -TargetCommit $script:target `
            -BaseCommit $script:base -WhatIf -Confirm:$false
        Should -Invoke Set-AvmReleaseTagProposalsInternal -ModuleName Avm.Authoring `
            -Exactly 1 -ParameterFilter { $WhatIf -and -not $Confirm }
    }

    It 'does not publish metadata-only edits' {
        $script:diff = "$script:modulePath/metadata.json"
        @(Set-AvmWorkflowReleaseTags -Root $script:root -ModulePath $script:modulePath -TargetCommit $script:target -BaseCommit $script:base -Confirm:$false).Count |
            Should -Be 0
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
    }

    It 'peels annotated tags and reuses an exact already-published target' {
        $script:remoteTags = "$('c' * 40)`trefs/tags/$script:modulePath/1.2.4`n$script:target`trefs/tags/$script:modulePath/1.2.4^{}"
        $result = Set-AvmWorkflowReleaseTags -Root $script:root -ModulePath $script:modulePath -TargetCommit $script:target -BaseCommit $script:base -Confirm:$false
        $result.Tag | Should -BeExactly "$script:modulePath/1.2.4"
        $result.Reused | Should -BeTrue
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
    }

    It 'increments an existing patch and pushes only the selected tag ref' {
        $script:remoteTags = "$script:base`trefs/tags/$script:modulePath/1.2.4"
        $result = Set-AvmWorkflowReleaseTags -Root $script:root -ModulePath $script:modulePath -TargetCommit $script:target -BaseCommit $script:base -Confirm:$false
        $result.Tag | Should -BeExactly "$script:modulePath/1.2.5"
        $result.Created | Should -BeTrue
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
            $ArgumentList[0] -eq 'push' -and $ArgumentList[2] -ceq "refs/tags/$script:modulePath/1.2.5:refs/tags/$script:modulePath/1.2.5" -and
            $ArgumentList -notcontains '--force' -and $EnvVars.GIT_CONFIG_COUNT -eq '1'
        }
    }

    It 'preserves release annotations on annotated tags' {
        Mock Assert-AvmReleaseTagInternal -ModuleName Avm.Authoring
        InModuleScope Avm.Authoring -Parameters @{ F = $script:root } {
            param($F)
            Set-AvmReleaseTagProposalsInternal -Root $F `
                -TargetCommit ('a' * 40) -Proposal @([pscustomobject]@{
                    Module = 'tf/ptn/example-repo'
                    Tag = 'tf/ptn/example-repo/0.1.0'
                    Commit = 'a' * 40
                    Annotation = 'Bump: patch'
                    TaggerName = 'azure-verified-modules[bot]'
                    TaggerEmail = '187664033+azure-verified-modules[bot]@users.noreply.github.com'
                    Reused = $false
                    Created = $false
                }) -Confirm:$false
        }
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 `
            -ParameterFilter {
                $ArgumentList -contains 'tag' -and
                $ArgumentList -contains '--annotate' -and
                $ArgumentList -contains 'Bump: patch'
            }
    }

    It 'resets patch on a major/minor change and refuses an occupied target tag' {
        $script:previousVersion = '{"version":"0.9"}'
        $script:remoteTags = "$script:base`trefs/tags/$script:modulePath/1.2.0"
        { Set-AvmWorkflowReleaseTags -Root $script:root -ModulePath $script:modulePath -TargetCommit $script:target -BaseCommit $script:base -Confirm:$false } |
            Should -Throw '*different commit*'
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
    }

    It 'reconciles a failed push once without replaying mutations' {
        $script:pushExitCode = 1
        $script:concurrentTarget = $script:target
        $result = Set-AvmWorkflowReleaseTags -Root $script:root -ModulePath $script:modulePath -TargetCommit $script:target -BaseCommit $script:base -Confirm:$false
        $result.Created | Should -BeTrue
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter { $ArgumentList[0] -eq 'push' }
        Should -Invoke Invoke-AvmReleaseGit -ModuleName Avm.Authoring -Exactly 2 -ParameterFilter { $Arguments[0] -eq 'ls-remote' }
    }

    It 'retains a failed push when the remote does not confirm the same target' {
        $script:pushExitCode = 1
        $script:concurrentTarget = $script:base
        { Set-AvmWorkflowReleaseTags -Root $script:root -ModulePath $script:modulePath -TargetCommit $script:target -BaseCommit $script:base -Confirm:$false } |
            Should -Throw '*no mutation was retried*'
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter { $ArgumentList[0] -eq 'push' }
    }

    It 'reconciles a timed-out push without replaying it' {
        Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
            $script:remoteTags = "$script:target`trefs/tags/$script:modulePath/1.2.0"
            throw [TimeoutException]::new('fixture push timeout')
        } -ParameterFilter { $ArgumentList[0] -eq 'push' }
        $result = Set-AvmWorkflowReleaseTags -Root $script:root -ModulePath $script:modulePath -TargetCommit $script:target -BaseCommit $script:base -Confirm:$false
        $result.Created | Should -BeTrue
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter { $ArgumentList[0] -eq 'push' }
    }

    It 'does not promote a missing-base preview fallback into publication' {
        { Set-AvmWorkflowReleaseTags -Root $script:root -ModulePath $script:modulePath -TargetCommit $script:target -IncludeAllVersionedModules -Confirm:$false } |
            Should -Throw '*preview-only*'
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
    }

    It 'rejects modified module inputs and a conflicting local tag' {
        Mock Invoke-AvmReleaseGit -ModuleName Avm.Authoring {
            [pscustomobject]@{ ExitCode = 0; StdOut = ' M main.json'; StdErr = '' }
        } -ParameterFilter { $Arguments[0] -eq 'status' }
        { Set-AvmWorkflowReleaseTags -Root $script:root -ModulePath $script:modulePath -TargetCommit $script:target -BaseCommit $script:base -Confirm:$false } |
            Should -Throw '*unchanged from the target*'
        Mock Invoke-AvmReleaseGit -ModuleName Avm.Authoring {
            [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        } -ParameterFilter { $Arguments[0] -eq 'status' }
        Mock Invoke-AvmReleaseGit -ModuleName Avm.Authoring {
            [pscustomobject]@{ ExitCode = 0; StdOut = $script:base; StdErr = '' }
        } -ParameterFilter { $Arguments[0] -eq 'rev-parse' -and $Arguments[1] -eq '-q' }
        { Set-AvmWorkflowReleaseTags -Root $script:root -ModulePath $script:modulePath -TargetCommit $script:target -BaseCommit $script:base -Confirm:$false } |
            Should -Throw '*Local tag*different commit*'
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
    }

    It 'uses the target parent for ordinary per-module publication' {
        Mock Invoke-AvmReleaseGit -ModuleName Avm.Authoring {
            [pscustomobject]@{ ExitCode = 0; StdOut = $script:base; StdErr = '' }
        } -ParameterFilter { $Arguments[0] -eq 'rev-parse' -and $Arguments[1] -eq '--verify' }
        $null = Set-AvmWorkflowReleaseTags -Root $script:root -ModulePath $script:modulePath -TargetCommit $script:target -WhatIf
        Should -Invoke Invoke-AvmReleaseGit -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
            $Arguments[0] -eq 'diff' -and $Arguments -ccontains $script:base -and $Arguments -ccontains $script:target
        }
    }

    It 'requires the upstream main context, expected remote and exact inspected target' {
        $parameters = @{ Root = $script:root; ModulePath = $script:modulePath; TargetCommit = $script:target; BaseCommit = $script:base; WhatIf = $true }
        $env:GITHUB_REF = 'refs/heads/feature'
        { Set-AvmWorkflowReleaseTags @parameters } | Should -Throw '*main branch*'
        $env:GITHUB_REF = 'refs/heads/main'
        $script:remote = 'https://example.invalid/repository'
        { Set-AvmWorkflowReleaseTags @parameters } | Should -Throw '*upstream registry HTTPS*'
        $script:remote = 'https://github.com/Azure/bicep-registry-modules'
        $script:head = $script:base
        { Set-AvmWorkflowReleaseTags @parameters } | Should -Throw '*exact target commit*'
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
    }

    It 'rejects option-shaped commit inputs before invoking Git' {
        { Set-AvmWorkflowReleaseTags -Root $script:root -ModulePath $script:modulePath -TargetCommit '--help' -WhatIf } |
            Should -Throw '*full SHA-1*'
        Should -Invoke Invoke-AvmReleaseGit -ModuleName Avm.Authoring -Exactly 0
    }

    It 'orders changed versioned children before the parent' {
        $child = Join-Path $script:root $script:modulePath 'child'
        $null = New-Item -ItemType Directory -Path $child
        [IO.File]::WriteAllText((Join-Path $child 'main.json'), '{}')
        [IO.File]::WriteAllText((Join-Path $child 'version.json'), '{"version":"1.2"}')
        $script:diff = "$script:modulePath/main.json`n$script:modulePath/child/main.json"
        $result = @(Set-AvmWorkflowReleaseTags -Root $script:root -ModulePath $script:modulePath -TargetCommit $script:target -BaseCommit $script:base -WhatIf)
        $result.Module | Should -Be @("$script:modulePath/child", $script:modulePath)
    }
}

Describe 'Component: Bicep pending release discovery' -Tag Component {
    BeforeAll {
        $script:repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
        Import-Module (Join-Path $script:repoRoot 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force

        function Invoke-AvmReleaseFixtureGit {
            param([string[]] $Arguments)
            $result = Invoke-AvmWorkflowGitRead -Root $script:releaseRoot -Arguments (
                @('-c', 'user.name=WorkflowFixture', '-c', 'user.email=fixture@example.invalid',
                    '-c', 'commit.gpgsign=false') + $Arguments)
            return $result.StdOut.Trim()
        }

        function New-AvmReleaseFixtureCommit {
            param([string] $Message)
            $null = Invoke-AvmReleaseFixtureGit -Arguments @('add', '--all')
            $null = Invoke-AvmReleaseFixtureGit -Arguments @('commit', '--quiet', '-m', $Message)
            return Invoke-AvmReleaseFixtureGit -Arguments @('rev-parse', 'HEAD')
        }

        function Set-AvmReleaseFixtureFile {
            param([string] $Path, [string] $Value)
            $file = Join-Path $script:releaseRoot $Path
            $null = New-Item -ItemType Directory -Path (Split-Path -Path $file -Parent) -Force
            [IO.File]::WriteAllText($file, $Value)
        }

        function Set-AvmReleaseFixtureChangelog {
            param([string] $ModulePath, [string] $Version)
            Set-AvmReleaseFixtureFile -Path "$ModulePath/CHANGELOG.md" -Value (
                "# Changelog`n`n## $Version`n`n### Changes`n`n- Fixture changes.`n`n### Breaking Changes`n`n- None.`n")
        }
    }

    AfterAll {
        Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
        foreach ($folder in $script:releaseFixtures) {
            Get-ChildItem -LiteralPath (Join-Path $folder '.git') -File -Recurse -Force |
                ForEach-Object { $_.IsReadOnly = $false }
        }
    }

    BeforeEach {
        if (-not (Get-Variable -Name releaseFixtures -Scope Script -ErrorAction SilentlyContinue)) {
            $script:releaseFixtures = [Collections.Generic.List[string]]::new()
        }
        $script:releaseRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:releaseRoot
        $script:releaseFixtures.Add($script:releaseRoot)
        $env:GITHUB_REPOSITORY = 'Azure/bicep-registry-modules'
        $env:GITHUB_REF = 'refs/heads/main'
        $env:GITHUB_TOKEN = ''
        $script:releaseTags = @{}
        $script:allowReleaseWrites = $false
        $script:releaseWrites = [Collections.Generic.List[string]]::new()
        Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
            $records = foreach ($entry in $script:releaseTags.GetEnumerator()) {
                "$($entry.Value)`trefs/tags/$($entry.Key)"
            }
            [pscustomobject]@{ ExitCode = 0; StdOut = $records -join "`n"; StdErr = '' }
        } -ParameterFilter { $ArgumentList[0] -eq 'ls-remote' }
        Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
            if ($script:allowReleaseWrites -and [IO.Path]::GetFileNameWithoutExtension($FilePath) -ceq 'git' -and
                $ArgumentList[0] -in @('push', 'tag')) {
                $script:releaseWrites.Add($ArgumentList -join ' ')
                if ($ArgumentList[0] -eq 'tag') {
                    Push-Location $WorkingDirectory
                    try {
                        $null = & $FilePath @ArgumentList
                        if ($LASTEXITCODE -ne 0) {
                            throw "Fixture Git tag failed with exit code $LASTEXITCODE."
                        }
                    }
                    finally {
                        Pop-Location
                    }
                }
                return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            throw 'Release discovery must not mutate Git or execute protected tools.'
        } -ParameterFilter {
            $ArgumentList[0] -in @('push', 'tag', 'fetch')
        }
        $null = Invoke-AvmReleaseFixtureGit -Arguments @('init', '--quiet', '--initial-branch=main')
        $null = Invoke-AvmReleaseFixtureGit -Arguments @('config', 'core.autocrlf', 'false')
        $null = Invoke-AvmReleaseFixtureGit -Arguments @('remote', 'add', 'origin', 'https://github.com/Azure/bicep-registry-modules')
        $null = Invoke-AvmReleaseFixtureGit -Arguments @('commit', '--quiet', '--allow-empty', '-m', 'empty baseline')
        foreach ($path in @($script:modulePath, "$script:modulePath/child")) {
            Set-AvmReleaseFixtureFile -Path "$path/main.bicep" -Value "metadata name = 'fixture'"
            Set-AvmReleaseFixtureFile -Path "$path/main.json" -Value '{"resources":[]}'
            Set-AvmReleaseFixtureFile -Path "$path/version.json" -Value '{"version":"1.2"}'
        }
        $script:initialReleaseCommit = New-AvmReleaseFixtureCommit -Message initial
        $script:releaseTags["$script:modulePath/1.2.2"] = $script:initialReleaseCommit
        $script:releaseTags["$script:modulePath/child/1.2.4"] = $script:initialReleaseCommit
        $script:releaseTarget = $script:initialReleaseCommit
    }

    It 'does not select older pending changes for an unrelated manual target' {
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/main.json" -Value '{"resources":[{}]}'
        $null = New-AvmReleaseFixtureCommit -Message 'unreleased compiled change'
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/README.md" -Value 'Later documentation.'
        $script:releaseTarget = New-AvmReleaseFixtureCommit -Message 'later unrelated change'
        $matrix = Initialize-AvmWorkflowReleaseMatrix -Root $script:releaseRoot -EventName workflow_dispatch -TargetCommit $script:releaseTarget
        $matrix.include | Should -HaveCount 0
        $tags = @(Set-AvmWorkflowReleaseTags -Root $script:releaseRoot -ModulePath $script:modulePath `
                -TargetCommit $script:releaseTarget -PendingRelease -WhatIf)
        $tags.Tag | Should -Be @("$script:modulePath/1.2.3")
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0 -ParameterFilter { $ArgumentList[0] -in @('push', 'tag') }
    }

    It 'does not contact remote tags when the selected range has no publishable changes' {
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/README.md" -Value 'Documentation only.'
        $script:releaseTarget = New-AvmReleaseFixtureCommit -Message 'documentation'
        Mock Invoke-AvmProcess -ModuleName Avm.Authoring { throw 'Unexpected remote lookup.' } -ParameterFilter {
            $ArgumentList[0] -eq 'ls-remote'
        }
        (Initialize-AvmWorkflowReleaseMatrix -Root $script:releaseRoot -EventName push `
                -TargetCommit $script:releaseTarget -BaseCommit $script:initialReleaseCommit).include | Should -HaveCount 0
        @(Set-AvmWorkflowReleaseTags -Root $script:releaseRoot -ModulePath $script:modulePath `
                -TargetCommit $script:releaseTarget -BaseCommit $script:initialReleaseCommit -PendingRelease -WhatIf) | Should -HaveCount 0
    }

    It 'retries the historical target against release tags without including later main changes' {
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/main.json" -Value '{"resources":[{"retry":true}]}'
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/child/main.json" -Value '{"resources":[{"released":true}]}'
        $retryTarget = New-AvmReleaseFixtureCommit -Message 'partially failed release'
        $script:releaseTags["$script:modulePath/child/1.2.5"] = $retryTarget
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/main.json" -Value '{"resources":[{"later":true}]}'
        $null = New-AvmReleaseFixtureCommit -Message 'later main change'
        $null = Invoke-AvmReleaseFixtureGit -Arguments @('checkout', '--quiet', '--detach', $retryTarget)

        (Initialize-AvmWorkflowReleaseMatrix -Root $script:releaseRoot -EventName workflow_dispatch `
                -TargetCommit $retryTarget).include.modulePath | Should -Be @($script:modulePath)
        $tags = @(Set-AvmWorkflowReleaseTags -Root $script:releaseRoot -ModulePath $script:modulePath `
                -TargetCommit $retryTarget -PendingRelease -WhatIf)
        $tags.Tag | Should -Be @("$script:modulePath/1.2.3")
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0 -ParameterFilter { $ArgumentList[0] -in @('push', 'tag') }
    }

    It 'does not release unchanged modules or docs, metadata, source and test-only edits (<ChangedFile>)' -ForEach @(
        @{ ChangedFile = '' }
        @{ ChangedFile = 'README.md' }
        @{ ChangedFile = 'metadata.json' }
        @{ ChangedFile = 'main.bicep' }
        @{ ChangedFile = 'tests/unit/main.tests.bicep' }
    ) {
        if ($ChangedFile) {
            Set-AvmReleaseFixtureFile -Path "$script:modulePath/$ChangedFile" -Value 'Not a compiled publication change.'
            $script:releaseTarget = New-AvmReleaseFixtureCommit -Message 'nonpublishable change'
        }
        $matrix = Initialize-AvmWorkflowReleaseMatrix -Root $script:releaseRoot -EventName workflow_dispatch -TargetCommit $script:releaseTarget
        $matrix.include | Should -HaveCount 0
        @(Set-AvmWorkflowReleaseTags -Root $script:releaseRoot -ModulePath $script:modulePath `
                -TargetCommit $script:releaseTarget -PendingRelease -WhatIf) | Should -HaveCount 0
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0 -ParameterFilter { $ArgumentList[0] -in @('push', 'tag') }
    }

    It 'initially releases untagged versioned modules without a parent-commit fallback or force' {
        $script:releaseTags = @{}
        $tags = @(Set-AvmWorkflowReleaseTags -Root $script:releaseRoot -ModulePath $script:modulePath `
                -TargetCommit $script:releaseTarget -PendingRelease -WhatIf)
        $tags.Tag | Should -Be @("$script:modulePath/child/1.2.0", "$script:modulePath/1.2.0")
        $matrix = Initialize-AvmWorkflowReleaseMatrix -Root $script:releaseRoot -EventName workflow_dispatch -TargetCommit $script:releaseTarget
        $matrix.include.modulePath | Should -Be @($script:modulePath)
    }

    It 'keeps child and parent baselines independent when the child was released more recently' {
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/child/main.json" -Value '{"resources":[{}]}'
        $childRelease = New-AvmReleaseFixtureCommit -Message 'already released child change'
        $script:releaseTags["$script:modulePath/child/1.2.5"] = $childRelease
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/main.json" -Value '{"resources":[{}]}'
        $script:releaseTarget = New-AvmReleaseFixtureCommit -Message 'pending parent change'
        $tags = @(Set-AvmWorkflowReleaseTags -Root $script:releaseRoot -ModulePath $script:modulePath `
                -TargetCommit $script:releaseTarget -PendingRelease -WhatIf)
        $tags.Tag | Should -Be @("$script:modulePath/1.2.3")
    }

    It 'rechecks source tags after discovery instead of publishing a stale approved selection' {
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/main.json" -Value '{"resources":[{}]}'
        $script:releaseTarget = New-AvmReleaseFixtureCommit -Message 'pending parent change'
        (Initialize-AvmWorkflowReleaseMatrix -Root $script:releaseRoot -EventName workflow_dispatch `
                -TargetCommit $script:releaseTarget).include | Should -HaveCount 1
        $script:releaseTags["$script:modulePath/1.2.3"] = $script:releaseTarget
        @(Set-AvmWorkflowReleaseTags -Root $script:releaseRoot -ModulePath $script:modulePath `
                -TargetCommit $script:releaseTarget -PendingRelease -WhatIf) | Should -HaveCount 0
    }

    It 'leaves an older pending child outside a later manual release selection' {
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/child/main.json" -Value '{"resources":[{}]}'
        $null = New-AvmReleaseFixtureCommit -Message 'pending child change'
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/main.json" -Value '{"resources":[{}]}'
        $script:releaseTarget = New-AvmReleaseFixtureCommit -Message 'released parent change'
        $script:releaseTags["$script:modulePath/1.2.3"] = $script:releaseTarget
        $tags = @(Set-AvmWorkflowReleaseTags -Root $script:releaseRoot -ModulePath $script:modulePath `
                -TargetCommit $script:releaseTarget -PendingRelease -WhatIf)
        $tags.Tag | Should -Be @("$script:modulePath/child/1.2.5")
        (Initialize-AvmWorkflowReleaseMatrix -Root $script:releaseRoot -EventName workflow_dispatch `
                -TargetCommit $script:releaseTarget).include | Should -HaveCount 0
    }

    It 'orders independently pending children before their parent and resets a changed minor version' {
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/child/main.json" -Value '{"resources":[{}]}'
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/version.json" -Value '{"version":"1.3"}'
        $script:releaseTarget = New-AvmReleaseFixtureCommit -Message 'pending child and minor version'
        $tags = @(Set-AvmWorkflowReleaseTags -Root $script:releaseRoot -ModulePath $script:modulePath `
                -TargetCommit $script:releaseTarget -PendingRelease -WhatIf)
        $tags.Tag | Should -Be @("$script:modulePath/child/1.2.5", "$script:modulePath/1.3.0")
    }

    It 'retains explicit before/after push discovery instead of applying manual pending semantics' {
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/main.json" -Value '{"resources":[{}]}'
        $before = New-AvmReleaseFixtureCommit -Message 'older pending compiled change'
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/README.md" -Value 'Later documentation.'
        $script:releaseTarget = New-AvmReleaseFixtureCommit -Message 'latest docs change'
        (Initialize-AvmWorkflowReleaseMatrix -Root $script:releaseRoot -EventName push `
                -TargetCommit $script:releaseTarget -BaseCommit $before).include | Should -HaveCount 0
        (Initialize-AvmWorkflowReleaseMatrix -Root $script:releaseRoot -EventName push `
                -TargetCommit $script:releaseTarget -BaseCommit $script:initialReleaseCommit).include.modulePath |
            Should -Be @($script:modulePath)
    }

    It 'retries the original multi-commit range without including an older pending descendant' {
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/child/main.json" -Value '{"resources":[{"older":true}]}'
        $before = New-AvmReleaseFixtureCommit -Message 'older pending child'
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/main.json" -Value '{"resources":[{"first":true}]}'
        $null = New-AvmReleaseFixtureCommit -Message 'first push commit'
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/main.json" -Value '{"resources":[{"second":true}]}'
        Set-AvmReleaseFixtureChangelog -ModulePath $script:modulePath -Version '1.2.3'
        $script:releaseTarget = New-AvmReleaseFixtureCommit -Message 'last push commit'
        $matrix = Initialize-AvmWorkflowReleaseMatrix -Root $script:releaseRoot -EventName workflow_dispatch `
            -TargetCommit $script:releaseTarget -BaseCommit $before
        $matrix.baseCommit | Should -BeExactly $before
        $matrix.include.modulePath | Should -Be @($script:modulePath)
        $tags = @(Set-AvmWorkflowReleaseTags -Root $script:releaseRoot -ModulePath $script:modulePath `
                -TargetCommit $script:releaseTarget -BaseCommit $before -PendingRelease -RequireChangelog -WhatIf)
        $tags.Tag | Should -Be @("$script:modulePath/1.2.3")
        $script:releaseTags["$script:modulePath/1.2.3"] = $script:releaseTarget
        (Initialize-AvmWorkflowReleaseMatrix -Root $script:releaseRoot -EventName workflow_dispatch `
                -TargetCommit $script:releaseTarget -BaseCommit $before).include | Should -HaveCount 0
    }

    It 'fails on unavailable or invalid release history rather than returning a no-op (<Failure>)' -ForEach @(
        @{ Failure = 'missing tag commit' }
        @{ Failure = 'nonancestor tag' }
        @{ Failure = 'shallow history' }
        @{ Failure = 'remote failure' }
    ) {
        switch ($Failure) {
            'missing tag commit' { $script:releaseTags["$script:modulePath/1.2.9"] = 'f' * 40 }
            'nonancestor tag' {
                $null = Invoke-AvmReleaseFixtureGit -Arguments @('checkout', '--quiet', '--orphan', 'unrelated')
                $orphan = New-AvmReleaseFixtureCommit -Message unrelated
                $null = Invoke-AvmReleaseFixtureGit -Arguments @('switch', '--quiet', 'main')
                $script:releaseTags["$script:modulePath/1.2.9"] = $orphan
            }
            'shallow history' {
                Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
                    [pscustomobject]@{ ExitCode = 0; StdOut = 'true'; StdErr = '' }
                } -ParameterFilter { $ArgumentList -contains '--is-shallow-repository' }
            }
            'remote failure' {
                Mock Invoke-AvmProcess -ModuleName Avm.Authoring { throw [InvalidOperationException]::new('Unavailable remote tags.') } -ParameterFilter {
                    $ArgumentList[0] -eq 'ls-remote'
                }
            }
        }
        { Initialize-AvmWorkflowReleaseMatrix -Root $script:releaseRoot -EventName workflow_dispatch `
                -TargetCommit $script:releaseTarget } | Should -Throw
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0 -ParameterFilter { $ArgumentList[0] -in @('push', 'tag') }
    }

    It 'rejects missing push history and unsupported or nonupstream contexts without publication' {
        { Initialize-AvmWorkflowReleaseMatrix -Root $script:releaseRoot -EventName push -TargetCommit $script:releaseTarget } |
            Should -Throw '*full base commit identifier*'
        { Initialize-AvmWorkflowReleaseMatrix -Root $script:releaseRoot -EventName pull_request -TargetCommit $script:releaseTarget } |
            Should -Throw
        $env:GITHUB_REF = 'refs/heads/feature'
        { Initialize-AvmWorkflowReleaseMatrix -Root $script:releaseRoot -EventName workflow_dispatch -TargetCommit $script:releaseTarget } |
            Should -Throw '*main branch*'
        $env:GITHUB_REF = 'refs/heads/main'
        $env:GITHUB_REPOSITORY = 'fork/bicep-registry-modules'
        { Initialize-AvmWorkflowReleaseMatrix -Root $script:releaseRoot -EventName workflow_dispatch -TargetCommit $script:releaseTarget } |
            Should -Throw '*main branch*'
    }

    It 'rejects dirty discovery inputs and tags that do not contain their versioned module' {
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/main.json" -Value '{"resources":[{}]}'
        { Initialize-AvmWorkflowReleaseMatrix -Root $script:releaseRoot -EventName workflow_dispatch `
                -TargetCommit $script:releaseTarget } | Should -Throw '*unchanged from the target*'
        $script:releaseTarget = New-AvmReleaseFixtureCommit -Message 'pending compiled change'
        Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
            [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'Missing version at tagged commit.' }
        } -ParameterFilter { $ArgumentList[0] -eq 'cat-file' -and $ArgumentList[-1] -like '*:*/version.json' }
        { Initialize-AvmWorkflowReleaseMatrix -Root $script:releaseRoot -EventName workflow_dispatch `
                -TargetCommit $script:releaseTarget } | Should -Throw '*Missing version*'
    }

    It 'does not allow a pending release to force an unchanged module' {
        { Set-AvmWorkflowReleaseTags -Root $script:releaseRoot -ModulePath $script:modulePath `
                -TargetCommit $script:releaseTarget -PendingRelease -Force -WhatIf } | Should -Throw '*cannot force*'
    }

    It 'releases only the selected change and audits an unrelated pending child' {
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/child/main.json" -Value '{"resources":[{"older":true}]}'
        $before = New-AvmReleaseFixtureCommit -Message 'older pending child'
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/main.json" -Value '{"resources":[{"current":true}]}'
        Set-AvmReleaseFixtureChangelog -ModulePath $script:modulePath -Version '1.2.3'
        $script:releaseTarget = New-AvmReleaseFixtureCommit -Message 'current parent release'

        $matrix = Initialize-AvmWorkflowReleaseMatrix -Root $script:releaseRoot -EventName push `
            -TargetCommit $script:releaseTarget -BaseCommit $before
        $matrix.include.modulePath | Should -Be @($script:modulePath)
        $tags = @(Set-AvmWorkflowReleaseTags -Root $script:releaseRoot -ModulePath $script:modulePath `
                -TargetCommit $script:releaseTarget -BaseCommit $before -PendingRelease -RequireChangelog -WhatIf)
        $tags.Tag | Should -Be @("$script:modulePath/1.2.3")
        $auditOutput = [Collections.Generic.List[string]]::new()
        try {
            Invoke-AvmBicepReleaseAudit -Root $script:releaseRoot -TargetCommit $script:releaseTarget |
                ForEach-Object { $auditOutput.Add($_) }
            throw 'The audit should have failed.'
        }
        catch {
            $_.Exception.Message | Should -Match 'audit found 1 module failure'
        }
        ($auditOutput -join "`n") | Should -Match ([regex]::Escape("CHANGELOG.md for $script:modulePath/child release 1.2.5"))
        ($auditOutput -join "`n") | Should -Match '2 pending; 1 failed'
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0 -ParameterFilter { $ArgumentList[0] -in @('push', 'tag') }
    }

    It 'reports an empty pending audit without mutations' {
        $output = @(Invoke-AvmBicepReleaseAudit -Root $script:releaseRoot -TargetCommit $script:releaseTarget)
        $output[-1] | Should -Match '2 versioned modules; 0 pending; 0 failed'
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0 -ParameterFilter { $ArgumentList[0] -in @('push', 'tag') }
    }

    It 'reports every failing pending module before failing the audit' {
        foreach ($path in @($script:modulePath, "$script:modulePath/child")) {
            Set-AvmReleaseFixtureFile -Path "$path/main.json" -Value '{"resources":[{}]}'
        }
        $script:releaseTarget = New-AvmReleaseFixtureCommit -Message 'missing notes for two modules'
        $output = [Collections.Generic.List[string]]::new()
        try {
            Invoke-AvmBicepReleaseAudit -Root $script:releaseRoot -TargetCommit $script:releaseTarget |
                ForEach-Object { $output.Add($_) }
            throw 'The audit should have failed.'
        }
        catch {
            $_.Exception.Message | Should -Match 'audit found 2 module failure'
        }
        ($output -join "`n") | Should -Match ([regex]::Escape("CHANGELOG.md for $script:modulePath release 1.2.3"))
        ($output -join "`n") | Should -Match ([regex]::Escape("CHANGELOG.md for $script:modulePath/child release 1.2.5"))
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0 -ParameterFilter { $ArgumentList[0] -in @('push', 'tag') }
    }

    It 'tags the exact preflighted version with valid notes in <Mode> mode' -ForEach @(
        @{ Mode = 'pending' }
        @{ Mode = 'explicit' }
    ) {
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/main.json" -Value '{"resources":[{}]}'
        Set-AvmReleaseFixtureChangelog -ModulePath $script:modulePath -Version '1.2.3'
        $script:releaseTarget = New-AvmReleaseFixtureCommit -Message 'compiled change and release notes'
        $script:allowReleaseWrites = $true
        $env:GITHUB_TOKEN = 'fixture-not-a-real-token'
        $parameters = if ($Mode -eq 'pending') { @{ PendingRelease = $true } } else { @{ BaseCommit = $script:initialReleaseCommit } }
        $tags = @(Set-AvmWorkflowReleaseTags -Root $script:releaseRoot -ModulePath $script:modulePath `
                -TargetCommit $script:releaseTarget -RequireChangelog -Confirm:$false @parameters)
        $tags.Tag | Should -Be @("$script:modulePath/1.2.3")
        $tags.Created | Should -BeTrue
        $script:releaseWrites[0] | Should -BeExactly "tag $script:modulePath/1.2.3 $script:releaseTarget"
        $reads = if ($Mode -eq 'pending') { 2 } else { 1 }
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly $reads -ParameterFilter { $ArgumentList[0] -eq 'ls-remote' }
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter { $ArgumentList[0] -eq 'tag' }
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter { $ArgumentList[0] -eq 'push' }
    }

    It 'fails explicitly without tag writes for invalid required release notes: <Failure>' -ForEach @(
        @{ Failure = 'missing' }
        @{ Failure = 'empty file' }
        @{ Failure = 'malformed heading' }
        @{ Failure = 'wrong version' }
        @{ Failure = 'duplicate version' }
        @{ Failure = 'missing Changes' }
        @{ Failure = 'empty Changes' }
        @{ Failure = 'missing Breaking Changes' }
        @{ Failure = 'empty Breaking Changes' }
        @{ Failure = 'duplicate Changes' }
        @{ Failure = 'reversed sections' }
        @{ Failure = 'invalid UTF-8' }
        @{ Failure = 'directory' }
    ) {
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/main.json" -Value '{"resources":[{}]}'
        $file = Join-Path $script:releaseRoot $script:modulePath 'CHANGELOG.md'
        if ($Failure -eq 'directory') {
            $null = New-Item -ItemType Directory -Path $file
        }
        elseif ($Failure -ne 'missing') {
            Set-AvmReleaseFixtureChangelog -ModulePath $script:modulePath -Version '1.2.3'
            $text = [IO.File]::ReadAllText($file)
            $text = switch ($Failure) {
                'empty file' { '' }
                'malformed heading' { $text.Replace('## 1.2.3', '## [1.2.3]') }
                'wrong version' { $text.Replace('## 1.2.3', '## 1.2.2') }
                'duplicate version' { "$text`n## 1.2.3`n`n### Changes`n`n- Duplicate.`n`n### Breaking Changes`n`n- None.`n" }
                'missing Changes' { $text.Replace("### Changes`n`n- Fixture changes.`n`n", '') }
                'empty Changes' { $text.Replace('- Fixture changes.', '') }
                'missing Breaking Changes' { $text.Replace("### Breaking Changes`n`n- None.`n", '') }
                'empty Breaking Changes' { $text.Replace('- None.', '') }
                'duplicate Changes' { "$text`n### Changes`n`n- Duplicate.`n" }
                'reversed sections' {
                    $text.Replace('### Changes', '### Temporary').Replace('### Breaking Changes', '### Changes').
                        Replace('### Temporary', '### Breaking Changes')
                }
                default { $text }
            }
            [IO.File]::WriteAllText($file, $text)
            if ($Failure -eq 'invalid UTF-8') { [IO.File]::WriteAllBytes($file, [byte[]]@(255)) }
        }
        $script:releaseTarget = New-AvmReleaseFixtureCommit -Message "invalid release notes: $Failure"
        $script:allowReleaseWrites = $true
        $env:GITHUB_TOKEN = 'fixture-not-a-real-token'
        { Set-AvmWorkflowReleaseTags -Root $script:releaseRoot -ModulePath $script:modulePath `
                -TargetCommit $script:releaseTarget -PendingRelease -RequireChangelog -Confirm:$false } |
            Should -Throw "*CHANGELOG.md for $script:modulePath release 1.2.3:*"
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0 -ParameterFilter { $ArgumentList[0] -in @('tag', 'push') }
    }

    It 'reports an unreadable changelog with its module and expected version' {
        Set-AvmReleaseFixtureChangelog -ModulePath $script:modulePath -Version '1.2.3'
        $file = Join-Path $script:releaseRoot $script:modulePath 'CHANGELOG.md'
        $lock = [IO.File]::Open($file, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        try {
            { Assert-AvmWorkflowReleaseChangelog -Root $script:releaseRoot -ModulePath $script:modulePath -Version '1.2.3' } |
                Should -Throw "*CHANGELOG.md for $script:modulePath release 1.2.3:*unreadable*"
        }
        finally { $lock.Dispose() }
    }

    It 'requires the actual next version after source tags advance past previously authored notes' {
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/main.json" -Value '{"resources":[{}]}'
        Set-AvmReleaseFixtureChangelog -ModulePath $script:modulePath -Version '1.2.3'
        $script:releaseTarget = New-AvmReleaseFixtureCommit -Message 'notes for an earlier target'
        (Initialize-AvmWorkflowReleaseMatrix -Root $script:releaseRoot -EventName workflow_dispatch `
                -TargetCommit $script:releaseTarget).include | Should -HaveCount 1
        $script:releaseTags["$script:modulePath/1.2.3"] = $script:initialReleaseCommit
        { Set-AvmWorkflowReleaseTags -Root $script:releaseRoot -ModulePath $script:modulePath `
                -TargetCommit $script:releaseTarget -PendingRelease -RequireChangelog -Confirm:$false } |
            Should -Throw "*CHANGELOG.md for $script:modulePath release 1.2.4:*expected-version*"
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0 -ParameterFilter { $ArgumentList[0] -in @('tag', 'push') }
    }

    It 'preflights every parent and child before any writes in <Mode> mode' -ForEach @(
        @{ Mode = 'pending' }
        @{ Mode = 'explicit' }
    ) {
        foreach ($path in @($script:modulePath, "$script:modulePath/child")) {
            Set-AvmReleaseFixtureFile -Path "$path/main.json" -Value '{"resources":[{}]}'
        }
        Set-AvmReleaseFixtureChangelog -ModulePath "$script:modulePath/child" -Version '1.2.5'
        $script:releaseTarget = New-AvmReleaseFixtureCommit -Message 'valid child but missing parent notes'
        $script:allowReleaseWrites = $true
        $env:GITHUB_TOKEN = 'fixture-not-a-real-token'
        $parameters = if ($Mode -eq 'pending') { @{ PendingRelease = $true } } else { @{ BaseCommit = $script:initialReleaseCommit } }
        { Set-AvmWorkflowReleaseTags -Root $script:releaseRoot -ModulePath $script:modulePath `
                -TargetCommit $script:releaseTarget -RequireChangelog -Confirm:$false @parameters } |
            Should -Throw "*CHANGELOG.md for $script:modulePath release 1.2.3:*"
        $script:releaseWrites | Should -HaveCount 0
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0 -ParameterFilter { $ArgumentList[0] -in @('tag', 'push') }
    }

    It 'preserves initial release and child-first execution with valid notes for the whole plan' {
        $script:releaseTags = @{}
        foreach ($path in @($script:modulePath, "$script:modulePath/child")) {
            Set-AvmReleaseFixtureChangelog -ModulePath $path -Version '1.2.0'
        }
        $script:releaseTarget = New-AvmReleaseFixtureCommit -Message 'initial release notes'
        $script:allowReleaseWrites = $true
        $env:GITHUB_TOKEN = 'fixture-not-a-real-token'
        $tags = @(Set-AvmWorkflowReleaseTags -Root $script:releaseRoot -ModulePath $script:modulePath `
                -TargetCommit $script:releaseTarget -PendingRelease -RequireChangelog -Confirm:$false)
        $tags.Tag | Should -Be @("$script:modulePath/child/1.2.0", "$script:modulePath/1.2.0")
        $script:releaseWrites[0] | Should -BeExactly "tag $script:modulePath/child/1.2.0 $script:releaseTarget"
        $script:releaseWrites[2] | Should -BeExactly "tag $script:modulePath/1.2.0 $script:releaseTarget"
    }

    It 'rejects incorrect notes in opted-in explicit-base publication' {
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/main.json" -Value '{"resources":[{}]}'
        Set-AvmReleaseFixtureChangelog -ModulePath $script:modulePath -Version '1.2.2'
        $script:releaseTarget = New-AvmReleaseFixtureCommit -Message 'wrong explicit release notes'
        { Set-AvmWorkflowReleaseTags -Root $script:releaseRoot -ModulePath $script:modulePath `
                -TargetCommit $script:releaseTarget -BaseCommit $script:initialReleaseCommit -RequireChangelog -Confirm:$false } |
            Should -Throw "*CHANGELOG.md for $script:modulePath release 1.2.3:*"
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0 -ParameterFilter { $ArgumentList[0] -in @('tag', 'push') }
    }

    It 'retains same-target tag reuse with a valid required version section' {
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/main.json" -Value '{"resources":[{}]}'
        Set-AvmReleaseFixtureChangelog -ModulePath $script:modulePath -Version '1.2.4'
        $script:releaseTarget = New-AvmReleaseFixtureCommit -Message 'already tagged target notes'
        $script:releaseTags["$script:modulePath/1.2.4"] = $script:releaseTarget
        $tags = @(Set-AvmWorkflowReleaseTags -Root $script:releaseRoot -ModulePath $script:modulePath `
                -TargetCommit $script:releaseTarget -BaseCommit $script:initialReleaseCommit -RequireChangelog -Confirm:$false)
        $tags.Tag | Should -Be @("$script:modulePath/1.2.4")
        $tags.Reused | Should -BeTrue
        $tags.Created | Should -BeFalse
        $script:releaseWrites | Should -HaveCount 0
    }

    It 'does not make changelog-only edits publishable or validate an empty release plan' {
        @(Set-AvmWorkflowReleaseTags -Root $script:releaseRoot -ModulePath $script:modulePath `
                -TargetCommit $script:releaseTarget -PendingRelease -RequireChangelog -Confirm:$false) | Should -HaveCount 0
        Set-AvmReleaseFixtureChangelog -ModulePath $script:modulePath -Version '1.2.3'
        $script:releaseTarget = New-AvmReleaseFixtureCommit -Message 'changelog only'
        @(Set-AvmWorkflowReleaseTags -Root $script:releaseRoot -ModulePath $script:modulePath `
                -TargetCommit $script:releaseTarget -PendingRelease -RequireChangelog -Confirm:$false) | Should -HaveCount 0
        $script:releaseWrites | Should -HaveCount 0
    }

    It 'keeps changelog validation disabled when ExplicitFalse is <ExplicitFalse>' -ForEach @(
        @{ ExplicitFalse = $false }
        @{ ExplicitFalse = $true }
    ) {
        Set-AvmReleaseFixtureFile -Path "$script:modulePath/main.json" -Value '{"resources":[{}]}'
        $script:releaseTarget = New-AvmReleaseFixtureCommit -Message 'legacy release without changelog'
        $script:allowReleaseWrites = $true
        $env:GITHUB_TOKEN = 'fixture-not-a-real-token'
        Mock Assert-AvmReleaseChangelog -ModuleName Avm.Authoring { throw 'Default callers must not validate changelogs.' }
        $parameters = @{}
        if ($ExplicitFalse) { $parameters.RequireChangelog = $false }
        $tags = @(Set-AvmWorkflowReleaseTags -Root $script:releaseRoot -ModulePath $script:modulePath `
                -TargetCommit $script:releaseTarget -PendingRelease -Confirm:$false @parameters)
        $tags.Tag | Should -Be @("$script:modulePath/1.2.3")
        $tags.Created | Should -BeTrue
        Should -Invoke Assert-AvmReleaseChangelog -ModuleName Avm.Authoring -Exactly 0
    }
}
