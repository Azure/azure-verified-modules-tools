BeforeAll {
    $root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    $scriptPath = Join-Path $root 'repository-management' 'data-sync' 'scripts' 'Publish-AvmDataSync.ps1'
    $null = Import-Module (Join-Path $root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force
    $script:savedAppSlug = $env:AVM_APP_SLUG
    $script:savedGitHubToken = $env:GH_TOKEN
    function Invoke-Publication {
        param(
            [string] $ModuleName = 'regions',
            [string] $ArtifactPath
        )
        & $scriptPath -ModuleName $ModuleName -ArtifactPath $ArtifactPath
    }
}

Describe 'AVM data-sync publication' {
    BeforeEach {
        $env:AVM_APP_SLUG = 'azure-verified-modules'
        $env:GH_TOKEN = 'synthetic-token'
        $script:artifactPath = Join-Path $TestDrive 'generated.json'
        Set-Content -LiteralPath $script:artifactPath -Value '{"generated":true}' -NoNewline
        $global:modulePresent = $true
        $global:openPullRequests = @()
        $global:changedPaths = @('tf/utl/regions/modules/cached-data/locations.tf.json')
        $global:avmArguments = @()
        Mock avm {
            $global:avmArguments = @($args)
            [pscustomobject]@{ Status = 'pass' }
        }
        Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
            param($FilePath, $ArgumentList, $WorkingDirectory)
            $command = [IO.Path]::GetFileNameWithoutExtension($FilePath)
            if ($command -ceq 'gh') {
                if ($ArgumentList -contains 'api') {
                    return [pscustomobject]@{ ExitCode = 0; StdOut = 'main'; StdErr = '' }
                }
                if ($ArgumentList -contains 'list') {
                    return [pscustomobject]@{
                        ExitCode = 0
                        StdOut = (ConvertTo-Json -InputObject @($global:openPullRequests) -Compress)
                        StdErr = ''
                    }
                }
                if ($ArgumentList -contains 'create') {
                    return [pscustomobject]@{
                        ExitCode = 0
                        StdOut = 'https://github.com/Azure/avm/pull/123'
                        StdErr = ''
                    }
                }
                throw "Unexpected gh arguments: $($ArgumentList -join ' ')"
            }
            if ($command -ceq 'git') {
                if ($ArgumentList -contains 'clone') {
                    $checkout = $ArgumentList[-1]
                    $null = New-Item -ItemType Directory -Path $checkout -Force
                    if ($global:modulePresent) {
                        $cache = Join-Path $checkout 'tf' 'utl' 'regions' 'modules' `
                            'cached-data' 'locations.tf.json'
                        $null = New-Item -ItemType Directory -Path (Split-Path $cache) -Force
                        Set-Content -LiteralPath $cache -Value '{"existing":true}' -NoNewline
                    }
                }
                elseif ($ArgumentList -contains 'diff' -and
                    $ArgumentList -contains '--name-only') {
                    $paths = if ($ArgumentList -contains '--cached') {
                        @('tf/utl/regions/modules/cached-data/locations.tf.json')
                    }
                    else {
                        @($global:changedPaths)
                    }
                    return [pscustomobject]@{
                        ExitCode = 0
                        StdOut = ($paths -join "`0") + "`0"
                        StdErr = ''
                    }
                }
                return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            throw "Unexpected process: $command"
        }
    }

    AfterAll {
        $environment = @{
            AVM_APP_SLUG = $script:savedAppSlug
            GH_TOKEN = $script:savedGitHubToken
        }
        foreach ($entry in $environment.GetEnumerator()) {
            $value = if ($null -eq $entry.Value) { [NullString]::Value } else { $entry.Value }
            [Environment]::SetEnvironmentVariable($entry.Key, $value, 'Process')
        }
        Remove-Variable -Name modulePresent, openPullRequests, changedPaths, avmArguments `
            -Scope Global -ErrorAction SilentlyContinue
    }

    It 'rejects the wrong app before contacting GitHub' {
        $env:AVM_APP_SLUG = 'not-the-avm-app'
        { Invoke-Publication -ArtifactPath $script:artifactPath } |
            Should -Throw '*not azure-verified-modules*'
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Times 0
    }

    It 'does nothing after a successful notice when the module is absent' {
        $global:modulePresent = $false
        $result = Invoke-Publication -ArtifactPath $script:artifactPath
        $result.Status | Should -BeExactly 'ModuleAbsent'
        Should -Invoke avm -Times 0
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Times 0 `
            -ParameterFilter { $ArgumentList -contains 'list' }
    }

    It 'leaves an open pull request from a retargeted stable branch unchanged' {
        $global:openPullRequests = @([pscustomobject]@{
            number = 42
            url = 'https://github.com/Azure/avm/pull/42'
            baseRefName = 'release'
        })
        $result = Invoke-Publication -ArtifactPath $script:artifactPath
        $result.Status | Should -BeExactly 'ExistingPullRequest'
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Times 1 -ParameterFilter {
            $ArgumentList -contains 'list' -and $ArgumentList -notcontains '--base'
        }
        Should -Invoke avm -Times 0
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Times 0 `
            -ParameterFilter { $ArgumentList -contains 'push' }
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Times 0 `
            -ParameterFilter { $ArgumentList -contains 'create' }
    }

    It 'rejects an artifact that changes a path outside the expected cache' {
        $global:changedPaths = @('tf/utl/regions/README.md')
        { Invoke-Publication -ArtifactPath $script:artifactPath } |
            Should -Throw '*Artifact application changed an unexpected path*'
        Should -Invoke avm -Times 0
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Times 0 `
            -ParameterFilter { $ArgumentList -contains 'push' }
    }

    It 'runs module pre-commit and creates a stable, labeled pull request' {
        $result = Invoke-Publication -ArtifactPath $script:artifactPath
        $result.Status | Should -BeExactly 'Created'
        $result.PullRequestUrl | Should -BeExactly 'https://github.com/Azure/avm/pull/123'
        Should -Invoke avm -Times 1 -Exactly
        $global:avmArguments | Should -Be @('pre-commit', '-Path', 'tf/utl/regions')
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Times 1 -ParameterFilter {
            $ArgumentList -contains 'list' -and
            $ArgumentList -contains 'avm-bot/data-sync/regions'
        }
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Times 1 -ParameterFilter {
            $ArgumentList -contains 'push' -and
            $ArgumentList -contains 'HEAD:refs/heads/avm-bot/data-sync/regions'
        }
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Times 1 -ParameterFilter {
            $ArgumentList -contains 'create' -and
            $ArgumentList -contains 'feat(tf/utl/regions): update data from Azure' -and
            $ArgumentList -contains 'patch' -and
            $ArgumentList -contains 'PR: Run Required E2E Tests'
        }
    }

    It 'fails when pre-commit changes an unexpected path' {
        Mock avm {
            $global:changedPaths = @('tf/utl/regions/examples/example/main.tf')
            [pscustomobject]@{ Status = 'pass' }
        }
        { Invoke-Publication -ArtifactPath $script:artifactPath } |
            Should -Throw '*Pre-commit changed an unexpected path*'
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Times 0 `
            -ParameterFilter { $ArgumentList -contains 'push' }
    }

    It 'does not publish when pre-commit reports a failure' {
        Mock avm { [pscustomobject]@{ Status = 'fail' } }
        { Invoke-Publication -ArtifactPath $script:artifactPath } |
            Should -Throw "*pre-commit failed*status 'fail'*"
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Times 0 `
            -ParameterFilter { $ArgumentList -contains 'push' }
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Times 0 `
            -ParameterFilter { $ArgumentList -contains 'create' }
    }
}
