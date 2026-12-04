BeforeAll {
    # The build harness runs under strict mode; match it so a standalone run of
    # this file cannot pass while the gate fails.
    Set-StrictMode -Version Latest

    $script:repoRoot = (Resolve-Path (
        Join-Path $PSScriptRoot ".." ".." ".." ".."
    )).Path
    . (Join-Path $script:repoRoot (
            "repository-management/repository-sync/scripts/lib/RetryHelpers.ps1"
        ))
    . (Join-Path $script:repoRoot (
            "repository-management/repository-sync/scripts/lib/TeamsAndUsers.ps1"
        ))

    $script:esc = [char]27

    # Reproduced from a scheduled repository sync that failed without retrying.
    # Terraform colourises stderr even when it is redirected to a file, which
    # splits the `Error: ` prefix from the summary, and it hard-wraps the detail
    # behind a box-drawing gutter.
    function New-ProviderInstallFailure {
        $e = $script:esc
        @(
            "$e[31m╷$e[0m"
            "$e[31m│$e[0m $e[0m$e[1m$e[31mError: $e[0m$e[0m$e[1mFailed to install provider$e[0m"
            "$e[31m│$e[0m $e[0m"
            "$e[31m│$e[0m $e[0mError while installing integrations/github v6.13.0: could not query"
            "$e[31m│$e[0m provider registry for registry.terraform.io/integrations/github: failed to"
            "$e[31m│$e[0m retrieve cryptographic signature for provider: the request failed after 2"
            "$e[31m│$e[0m attempts, please try again later: 502 Bad Gateway returned from github.com"
            "$e[31m╵$e[0m"
        )
    }

    function New-ConfigurationFailure {
        $e = $script:esc
        @(
            "$e[31m╷$e[0m"
            "$e[31m│$e[0m $e[0m$e[1m$e[31mError: $e[0m$e[0m$e[1mUnsupported argument$e[0m"
            "$e[31m│$e[0m $e[0mAn argument named `"nope`" is not expected here."
            "$e[31m╵$e[0m"
        )
    }

    function global:Start-Process {
        param(
            [string]$FilePath,
            [string[]]$ArgumentList,
            [string]$RedirectStandardOutput,
            [string]$RedirectStandardError,
            [switch]$PassThru,
            [switch]$NoNewWindow,
            [switch]$Wait
        )

        $global:retryHelpersAttempts++
        $index = [Math]::Min(
            $global:retryHelpersAttempts - 1,
            $global:retryHelpersResponses.Count - 1
        )
        $response = $global:retryHelpersResponses[$index]

        Set-Content -Path $RedirectStandardOutput -Value $response.Output
        Set-Content -Path $RedirectStandardError -Value $response.Error

        [pscustomobject]@{ ExitCode = $response.ExitCode }
    }

    function Invoke-TerraformUnderTest {
        param(
            [Parameter(Mandatory)]
            [array]$Responses
        )

        $global:retryHelpersAttempts = 0
        $global:retryHelpersResponses = @($Responses)

        Invoke-TerraformWithRetry `
            -commands @(@{ Arguments = @("init") }) `
            -workingDirectory "./terraform" `
            -outputLog (Join-Path $TestDrive "output.log") `
            -errorLog (Join-Path $TestDrive "error.log") `
            -maxRetries 3 `
            -retryDelayIncremental 0 `
            -stateStorageAccountName "sa" `
            -stateContainerName "tfstate" `
            -stateBlobName "repo.tfstate"
    }
}

AfterAll {
    Remove-Item Function:\global:Start-Process -Force -ErrorAction SilentlyContinue
    Remove-Variable retryHelpersAttempts -Scope Global -ErrorAction SilentlyContinue
    Remove-Variable retryHelpersResponses -Scope Global -ErrorAction SilentlyContinue
}

Describe "Remove-AnsiEscapeCode" {
    It "strips colour codes without touching the message" {
        $cleaned = @(Remove-AnsiEscapeCode -text @(
                "$($script:esc)[0m$($script:esc)[1m$($script:esc)[31mError: $($script:esc)[0mFailed$($script:esc)[0m"
            ))

        $cleaned[0] | Should -Be "Error: Failed"
    }

    It "returns an empty array for no input" {
        Remove-AnsiEscapeCode -text @() | Should -HaveCount 0
    }
}

Describe "ConvertTo-FlatErrorText" {
    It "rejoins detail that Terraform wrapped across gutter lines" {
        $flattened = ConvertTo-FlatErrorText -text @(
            "│ provider registry for registry.terraform.io: failed to"
            "│ retrieve cryptographic signature for provider: the request failed"
        )

        $flattened | Should -BeLike "*failed to retrieve cryptographic signature for provider*"
    }
}

Describe "Test-CommandResultsSucceeded" {
    It "reports failure when a later command in a sequence fails" {
        $result = Test-CommandResultsSucceeded -results @(
            [pscustomobject]@{ success = $true }
            [pscustomobject]@{ success = $false }
        )

        $result | Should -BeFalse
    }

    It "reports success when every command in a sequence succeeds" {
        $result = Test-CommandResultsSucceeded -results @(
            [pscustomobject]@{ success = $true }
            [pscustomobject]@{ success = $true }
        )

        $result | Should -BeTrue
    }
}

Describe "Get-ErrorOutputMatch" {
    BeforeEach {
        $script:errorOutput = Remove-AnsiEscapeCode -text (New-ProviderInstallFailure)
        $script:flattened = ConvertTo-FlatErrorText -text $script:errorOutput
    }

    It "matches a pattern that colour codes split apart" {
        Get-ErrorOutputMatch `
            -errorOutput $script:errorOutput `
            -flattenedError $script:flattened `
            -pattern "Error: Failed to install provider" | Should -Not -BeNullOrEmpty
    }

    It "matches a pattern that spans a line wrap" {
        Get-ErrorOutputMatch `
            -errorOutput $script:errorOutput `
            -flattenedError $script:flattened `
            -pattern "failed to retrieve cryptographic signature for provider" |
            Should -Not -BeNullOrEmpty
    }

    It "returns the offending line when a single line matches" {
        Get-ErrorOutputMatch `
            -errorOutput $script:errorOutput `
            -flattenedError $script:flattened `
            -pattern "502 Bad Gateway" | Should -BeLike "*502 Bad Gateway returned from github.com"
    }

    It "returns null when the pattern is absent" {
        Get-ErrorOutputMatch `
            -errorOutput $script:errorOutput `
            -flattenedError $script:flattened `
            -pattern "Error acquiring the state lock" | Should -BeNullOrEmpty
    }
}

Describe "Invoke-TerraformWithRetry transient failures" {
    It "retries a colourised provider install failure and succeeds" {
        $result = Invoke-TerraformUnderTest -Responses @(
            @{ ExitCode = 1; Output = ""; Error = (New-ProviderInstallFailure) }
            @{ ExitCode = 0; Output = ""; Error = "" }
        )

        $result.success | Should -BeTrue
        $global:retryHelpersAttempts | Should -Be 2
    }

    It "does not retry a genuine configuration error" {
        $result = Invoke-TerraformUnderTest -Responses @(
            @{ ExitCode = 1; Output = ""; Error = (New-ConfigurationFailure) }
        )

        $result.success | Should -BeFalse
        $global:retryHelpersAttempts | Should -Be 1
    }
}

Describe "Invoke-GitHubCliWithRetry transient failures" {
    It "retries an intermittent x509 failure" {
        $global:retryHelpersAttempts = 0
        $global:retryHelpersResponses = @(
            @{
                ExitCode = 1
                Output   = ""
                Error    = "tls: failed to verify certificate: x509: certificate is not valid for any names"
            }

            @{ ExitCode = 0; Output = '{"ok":true}'; Error = "" }
        )

        $result = Invoke-GitHubCliWithRetry `
            -commands @(@{
                    Arguments = @("api", "repos/Azure/example")
                    OutputLog = (Join-Path $TestDrive "gh-output.log")
                }) `
            -errorLog (Join-Path $TestDrive "gh-error.log") `
            -maxRetries 1 `
            -retryDelayIncremental 0 `
            -returnOutputParsedFromJson

        $result.success | Should -BeTrue
        $result.output.ok | Should -BeTrue
        $global:retryHelpersAttempts | Should -Be 2
    }

    It "does not retry a deterministic GitHub CLI failure" {
        $global:retryHelpersAttempts = 0
        $global:retryHelpersResponses = @(
            @{ ExitCode = 1; Output = ""; Error = "HTTP 404: Not Found" }
        )

        $result = Invoke-GitHubCliWithRetry `
            -commands @(@{
                    Arguments = @("api", "repos/Azure/example")
                    OutputLog = (Join-Path $TestDrive "gh-output.log")
                }) `
            -errorLog (Join-Path $TestDrive "gh-error.log") `
            -maxRetries 1 `
            -retryDelayIncremental 0

        $result.success | Should -BeFalse
        $result.exitCode | Should -Be 1
        $result.error | Should -Match "HTTP 404"
        $global:retryHelpersAttempts | Should -Be 1
    }
}

Describe 'GitHub read-only discovery retries' {
    BeforeEach {
        Push-Location $TestDrive
        $global:retryHelpersAttempts = 0
        Mock Start-Sleep {}
        Mock Invoke-RepositorySyncProcess {
            $global:retryHelpersAttempts++
            $index = [Math]::Min(
                $global:retryHelpersAttempts - 1,
                $global:retryHelpersResponses.Count - 1
            )
            $response = $global:retryHelpersResponses[$index]
            [pscustomobject]@{
                ExitCode = $response.ExitCode
                StdOut = $response.Output
                StdErr = $response.Error
            }
        }
    }

    AfterEach {
        Pop-Location
    }

    It 'retries team discovery after <Failure> and preserves its result' -TestCases @(
        @{ Failure = 'gh: Internal Server Error (HTTP 500)' }
        @{ Failure = 'gh: Server Error (HTTP 502)' }
        @{ Failure = 'gh: Service Unavailable (HTTP 503)' }
        @{ Failure = 'gh: Gateway Timeout (HTTP 504)' }
        @{ Failure = 'unexpected end of JSON input' }
    ) {
        param($Failure)

        $global:retryHelpersResponses = @(
            @{ ExitCode = 1; Output = ''; Error = $Failure }
            @{ ExitCode = 0; Output = '{"slug":"azure-verified-modules-module-readers"}'; Error = '' }
        )
        $teamDescription = 'AVM module readers'
        $team = @{
            name = 'azure-verified-modules-module-readers'
            repositoryPermission = 'triage'
            membersAreTeamMaintainers = $false
        }

        $result = Resolve-GitHubTeams -orgName Azure -orgAndRepoName 'Azure/example' -teams @($team) -issueLog @()

        $global:retryHelpersAttempts | Should -Be 2
        $result.GithubTeams.Count | Should -Be 1
        $result.GithubTeams[$team.name].slug | Should -BeExactly $team.name
        $result.GithubTeams[$team.name].repository_access_permission | Should -BeExactly 'triage'
        $result.IssueLog | Should -HaveCount 0
        Should -Invoke Start-Sleep -Exactly 1 -ParameterFilter { $Seconds -eq 10 }
    }

    It 'fails after the existing retry budget is exhausted (literal: <Literal>)' -TestCases @(
        @{ Literal = $false }
        @{ Literal = $true }
    ) {
        param($Literal)

        $global:retryHelpersResponses = @(
            @{ ExitCode = 1; Output = ''; Error = 'gh: Server Error (HTTP 502)' }
        )

        $result = Invoke-GitHubCliWithRetry -commands @(@{
                Arguments = @('api', 'orgs/Azure/teams/azure-verified-modules-module-readers')
            }) -retryOn (Get-GitHubTransientRetryPatterns -ReadOnly) -maxRetries 2 `
            -retryDelayIncremental 3 -literalArguments:$Literal

        $result.success | Should -BeFalse
        $global:retryHelpersAttempts | Should -Be 3
        Should -Invoke Start-Sleep -Exactly 2
        Should -Invoke Start-Sleep -Exactly 1 -ParameterFilter { $Seconds -eq 3 }
        Should -Invoke Start-Sleep -Exactly 1 -ParameterFilter { $Seconds -eq 6 }
    }

    It 'does not retry a deterministic read failure: <Failure>' -TestCases @(
        @{ Failure = 'gh: Not Found (HTTP 404)' }
        @{ Failure = 'gh: Bad credentials (HTTP 401)' }
        @{ Failure = 'gh: Forbidden (HTTP 403)' }
    ) {
        param($Failure)

        $global:retryHelpersResponses = @(
            @{ ExitCode = 1; Output = ''; Error = $Failure }
        )

        $result = Invoke-GitHubCliWithRetry -commands @(@{
                Arguments = @('api', 'orgs/Azure/teams/azure-verified-modules-module-readers')
            }) -retryOn (Get-GitHubTransientRetryPatterns -ReadOnly) -maxRetries 2 -retryDelayIncremental 0

        $result.success | Should -BeFalse
        $result.exitCode | Should -Be 1
        $result.error.Trim() | Should -BeExactly $Failure
        $global:retryHelpersAttempts | Should -Be 1
        Should -Invoke Start-Sleep -Exactly 0
    }

    It 'does not replay an ambiguous write after HTTP <Status>' -TestCases @(
        @{ Status = 500 }
        @{ Status = 502 }
        @{ Status = 503 }
        @{ Status = 504 }
    ) {
        param($Status)

        $global:retryHelpersResponses = @(
            @{ ExitCode = 1; Output = ''; Error = "gh: Server Error (HTTP $Status)" }
            @{ ExitCode = 0; Output = ''; Error = '' }
        )

        $result = Invoke-GitHubCliWithRetry -commands @(@{
                Arguments = @('api', 'repos/Azure/example/issues', '--method', 'POST', '-f', 'title=example')
            }) -maxRetries 2 -retryDelayIncremental 0

        $result.success | Should -BeFalse
        $global:retryHelpersAttempts | Should -Be 1
        Should -Invoke Start-Sleep -Exactly 0
    }

    It 'does not replay a successful write when a later command returns HTTP 502' {
        $global:retryHelpersResponses = @(
            @{ ExitCode = 0; Output = ''; Error = '' }
            @{ ExitCode = 1; Output = ''; Error = 'gh: Server Error (HTTP 502)' }
            @{ ExitCode = 0; Output = ''; Error = '' }
        )

        $result = @(Invoke-GitHubCliWithRetry -commands @(
                @{ Arguments = @('api', 'repos/Azure/example/issues', '--method', 'POST', '-f', 'title=example') }
                @{ Arguments = @('api', 'repos/Azure/example') }
            ) -maxRetries 2 -retryDelayIncremental 0)

        Test-CommandResultsSucceeded -results $result | Should -BeFalse
        $global:retryHelpersAttempts | Should -Be 2
        Should -Invoke Start-Sleep -Exactly 0
    }
}

Describe 'Invoke-RepositoryGitHub retry policy' {
    BeforeEach {
        Mock Invoke-GitHubCliWithRetry { @{ success = $true; output = @() } }
    }

    It 'enables transient response retries only for read-only operations' {
        Invoke-RepositoryGitHub -Arguments @('issue', 'list') -AsJson -ReadOnly | Out-Null
        Should -Invoke Invoke-GitHubCliWithRetry -Times 1 -ParameterFilter {
            $retryOn -contains 'HTTP 504' -and $retryOn -contains 'unexpected end of JSON input'
        }
    }

    It 'keeps the default retry policy for operations without a read-only marker' {
        Invoke-RepositoryGitHub -Arguments @('issue', 'edit') | Out-Null
        Should -Invoke Invoke-GitHubCliWithRetry -Times 1 -ParameterFilter {
            $retryOn -notcontains 'HTTP 504' -and $retryOn -notcontains 'unexpected end of JSON input'
        }
    }

    It 'enables transient response retries for the GitHub API read helper' {
        Invoke-RepositoryGitHubApi -Endpoint 'repos/Azure/example' | Out-Null
        Should -Invoke Invoke-GitHubCliWithRetry -Times 1 -ParameterFilter {
            $retryOn -contains 'HTTP 502' -and $commands[0].Arguments -contains 'repos/Azure/example'
        }
    }

    It 'enables transient response retries only for read-only Git operations' {
        Mock Invoke-CommandWithRetry { @{ success = $true; output = '' } }

        Invoke-RepositoryGit -Arguments @('fetch', 'origin', 'main') -MaxRetries 2 -ReadOnly | Out-Null
        Should -Invoke Invoke-CommandWithRetry -Times 1 -ParameterFilter {
            $retryOn -contains 'HTTP 502' -and $maxRetries -eq 2
        }

        Invoke-RepositoryGit -Arguments @('push', 'origin', 'main') -MaxRetries 2 | Out-Null
        Should -Invoke Invoke-CommandWithRetry -Times 1 -ParameterFilter {
            $retryOn -notcontains 'HTTP 502' -and $maxRetries -eq 2
        }
    }
}

Describe 'Repository Terraform monorepo migration marker' {
    It 'returns false when the marker is absent' {
        Mock Invoke-RepositoryGitHubApi {
            @{ total_count = 0; variables = @() }
        }

        Get-RepositoryTerraformMonorepoMigrationState `
            -Repository 'Azure/example' | Should -BeFalse
    }

    It 'requires the publishing-only marker value' {
        Mock Invoke-RepositoryGitHubApi {
            @{
                total_count = 1
                variables = @(
                    @{
                        name = 'AVM_TERRAFORM_MONOREPO_MIGRATION'
                        value = 'publishing-only'
                    }
                )
            }
        }

        Get-RepositoryTerraformMonorepoMigrationState `
            -Repository 'Azure/example' | Should -BeTrue
    }

    It 'rejects invalid marker state' {
        Mock Invoke-RepositoryGitHubApi {
            @{
                total_count = 1
                variables = @(
                    @{
                        name = 'AVM_TERRAFORM_MONOREPO_MIGRATION'
                        value = 'legacy'
                    }
                )
            }
        }

        { Get-RepositoryTerraformMonorepoMigrationState `
                -Repository 'Azure/example' } |
            Should -Throw '*invalid Terraform monorepo migration state*'
    }
}

Describe 'Existing retry transport literal-argv mode' {
    BeforeEach {
        Mock Invoke-RepositorySyncProcess { [pscustomobject]@{ ExitCode = 0; StdOut = '{"ok":true}'; StdErr = '' } }
    }

    It 'passes quotes and spaces literally through the existing GitHub wrapper' {
        $result = Invoke-GitHubCliWithRetry -commands @(@{ Arguments = @('api', '--raw-field', 'literal "quotes" and $(data)') }) `
            -literalArguments -returnOutputParsedFromJson
        $result.output.ok | Should -BeTrue
        Should -Invoke Invoke-RepositorySyncProcess -Exactly 1 -ParameterFilter {
            $Command -ceq 'gh' -and $Arguments.Count -eq 3 -and $Arguments[2] -ceq 'literal "quotes" and $(data)'
        }
    }

    It 'uses the same retry classification for literal commands' {
        $script:literalAttempts = 0
        Mock Invoke-RepositorySyncProcess {
            $script:literalAttempts++
            if ($script:literalAttempts -eq 1) { return [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'connection reset' } }
            [pscustomobject]@{ ExitCode = 0; StdOut = '{"ok":true}'; StdErr = '' }
        }
        $result = Invoke-GitHubCliWithRetry -commands @(@{ Arguments = @('api', 'repos/Azure/example') }) `
            -literalArguments -maxRetries 1 -retryDelayIncremental 0 -returnOutputParsedFromJson
        $result.output.ok | Should -BeTrue
        Should -Invoke Invoke-RepositorySyncProcess -Exactly 2
    }

    It 'preserves trailing bytes when returning untrimmed output' {
        Mock Invoke-RepositorySyncProcess {
            [pscustomobject]@{ ExitCode = 0; StdOut = "raw content`n"; StdErr = '' }
        }

        $result = Invoke-GitHubCliWithRetry -commands @(@{ Arguments = @('api', 'repos/Azure/example') }) `
            -literalArguments -returnOutputUntrimmed

        $result.output | Should -BeExactly "raw content`n"
    }

    It 'retries Git server failures only for marked read operations' {
        $script:gitReadAttempts = 0
        Mock Invoke-RepositorySyncProcess {
            $script:gitReadAttempts++
            if ($script:gitReadAttempts -eq 1) {
                return [pscustomobject]@{
                    ExitCode = 1
                    StdOut = ''
                    StdErr = 'fatal: unable to access URL: The requested URL returned error: 502'
                }
            }
            [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }

        Invoke-RepositoryGit -Arguments @('fetch', 'origin', 'main') -MaxRetries 1 -ReadOnly | Out-Null

        $script:gitReadAttempts | Should -Be 2
    }

    It 'preserves explicit empty JSON lists without accepting null or empty API responses' {
        Mock Invoke-RepositorySyncProcess { [pscustomobject]@{ ExitCode = 0; StdOut = '[]'; StdErr = '' } }
        $result = Invoke-GitHubCliWithRetry -commands @(@{ Arguments = @('api', 'repos/Azure/example/pulls') }) `
            -literalArguments -returnOutputParsedFromJson
        $result.output | Should -HaveCount 0
        Mock Invoke-RepositorySyncProcess { [pscustomobject]@{ ExitCode = 0; StdOut = 'null'; StdErr = '' } }
        { Invoke-GitHubCliWithRetry -commands @(@{ Arguments = @('api', 'repos/Azure/example') }) `
            -literalArguments -returnOutputParsedFromJson } | Should -Throw '*null JSON*'
    }

    It 'retains five transient clone retries while Git mutations remain single-attempt by default' {
        Mock Invoke-CommandWithRetry { @{ success = $true; output = '' } }
        $null = Invoke-RepositoryGit -Arguments @('clone', 'https://github.com/Azure/example.git', 'clone') -MaxRetries 5
        $null = Invoke-RepositoryGit -Arguments @('push', 'origin', 'feature')
        Should -Invoke Invoke-CommandWithRetry -Exactly 1 -ParameterFilter {
            $parentCommand -ceq 'git' -and $maxRetries -eq 5 -and $retryDelayIncremental -eq 5 -and
            $retryOn -contains 'connection reset' -and $commands[0].Arguments -contains 'clone'
        }
        Should -Invoke Invoke-CommandWithRetry -Exactly 1 -ParameterFilter {
            $parentCommand -ceq 'git' -and $maxRetries -eq 0 -and $commands[0].Arguments -contains 'push'
        }
    }

    It 'retries a transient clone failure exactly five times before a sixth successful attempt' {
        $script:cloneAttempts = 0
        Mock Start-Sleep {}
        Mock Invoke-RepositorySyncProcess {
            $script:cloneAttempts++
            if ($script:cloneAttempts -le 5) {
                return [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'connection reset' }
            }
            [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }
        $null = Invoke-RepositoryGit -Arguments @('clone', 'https://github.com/Azure/example.git', 'clone') -MaxRetries 5
        Should -Invoke Invoke-RepositorySyncProcess -Exactly 6
        Should -Invoke Start-Sleep -Exactly 5
        foreach ($delay in @(5, 10, 15, 20, 25)) {
            Should -Invoke Start-Sleep -Exactly 1 -ParameterFilter { $Seconds -eq $delay }
        }
    }
}

Describe 'Legacy state-lock handling' {
    It 'does not reconnect unverified legacy retries to lock release' {
        Mock Clear-TerraformStateLock { throw 'Legacy recovery must not run.' }
        $result = Invoke-TerraformUnderTest -Responses @(
            @{ ExitCode = 1; Output = ''; Error = @('Error: Error acquiring the state lock') }
        )
        $result.success | Should -BeFalse
        $global:retryHelpersAttempts | Should -Be 1
        Should -Invoke Clear-TerraformStateLock -Exactly 0
    }
}
