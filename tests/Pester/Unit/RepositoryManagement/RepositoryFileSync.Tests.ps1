BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    $script:shared = Join-Path $script:root 'repository-management' 'repository-sync' 'scripts' 'lib'
    $script:originalBotLogin = $env:AVM_APP_BOT_LOGIN
    $script:originalBotUserId = $env:AVM_APP_BOT_USER_ID
    Import-Module (Join-Path $script:root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force
    . (Join-Path $script:shared 'RepositoryFileSync.ps1')
    . (Join-Path $script:shared 'AvmPreCommit.ps1')
    . (Join-Path $script:shared 'ManagedFilesUpgrade.ps1')
    $script:terraformOwnership = @{
        codeOwnersDefaultTeams = @('module-reviewers')
        codeOwnersFileProtectionTeams = @('engineering-reviewers')
    }
    $script:content = "* @Azure/module-reviewers`n.github/CODEOWNERS @Azure/engineering-reviewers`n"
    $script:snapshot = [pscustomobject]@{
        Content = $script:content
        BlobSha = Get-RepositoryGitBlobSha -Bytes ([System.Text.Encoding]::UTF8.GetBytes($script:content))
        SourceSha = 'f' * 40
    }

    function New-SyncTestActor {
        [pscustomobject]@{ login = 'azure-verified-modules[bot]'; id = 187664033; type = 'Bot' }
    }

    function New-SyncTestContext {
        @{
            Repository = [pscustomobject]@{ id = 42; full_name = 'Azure/bicep-registry-modules' }
            DefaultBranch = 'main'
            Branch = 'avm-bot/pre-commit-example'
            BaseSha = 'a' * 40
            HeadSha = 'b' * 40
            ExpectedActor = New-SyncTestActor
            AllowedPaths = @('.github/CODEOWNERS')
            ChangedPaths = @('.github/CODEOWNERS')
            State = @{ Snapshot = $script:snapshot }
            PlanOnly = $true
            Phase = 'Candidate'
        }
    }

    function New-SyncTestPullRequest {
        [pscustomobject]@{
            number = 123
            html_url = 'https://github.com/Azure/bicep-registry-modules/pull/123'
            user = New-SyncTestActor
            auto_merge = $null
            state = 'open'
            merged = $false
            draft = $false
            base = [pscustomobject]@{ ref = 'main'; sha = 'a' * 40; repo = [pscustomobject]@{ id = 42; full_name = 'Azure/bicep-registry-modules'; default_branch = 'main' } }
            head = [pscustomobject]@{ ref = 'avm-bot/pre-commit-example'; sha = 'b' * 40; repo = [pscustomobject]@{ id = 42; full_name = 'Azure/bicep-registry-modules'; fork = $false } }
        }
    }
}

AfterAll {
    $env:AVM_APP_BOT_LOGIN = $script:originalBotLogin
    $env:AVM_APP_BOT_USER_ID = $script:originalBotUserId
}

Describe 'Configured repository-sync bot identity' {
    BeforeEach {
        $env:AVM_APP_BOT_LOGIN = 'configured-bot[bot]'
        $env:AVM_APP_BOT_USER_ID = '12345'
    }

    It 'returns the configured bot actor with a numeric database ID' {
        $actor = Get-RepositorySyncConfiguredBotActor
        $actor.login | Should -Be 'configured-bot[bot]'
        $actor.id | Should -Be 12345
        $actor.type | Should -Be 'Bot'
    }

    It 'rejects missing or invalid configuration before it can be used' -ForEach @(
        @{ Login = ''; Id = '12345'; Message = '*AVM_APP_BOT_LOGIN*' }
        @{ Login = "configured`nbot[bot]"; Id = '12345'; Message = '*AVM_APP_BOT_LOGIN*' }
        @{ Login = 'configured-bot[bot]'; Id = ''; Message = '*AVM_APP_BOT_USER_ID*' }
        @{ Login = 'configured-bot[bot]'; Id = 'abc'; Message = '*AVM_APP_BOT_USER_ID*' }
        @{ Login = 'configured-bot[bot]'; Id = '0'; Message = '*AVM_APP_BOT_USER_ID*' }
    ) {
        $env:AVM_APP_BOT_LOGIN = $Login
        $env:AVM_APP_BOT_USER_ID = $Id
        { Get-RepositorySyncConfiguredBotActor } | Should -Throw $Message
    }
}

Describe 'The Terraform repository-sync entry point uses the shared publication core' {
    BeforeEach {
        Mock Import-Module {}
        Mock Invoke-RepositoryFileSync { @{ HasChanges = $true; Status = 'Planned'; PullRequestUrl = $null; HeadSha = $null } }
        Mock Set-TerraformCodeowners {}
        Mock Invoke-RepositoryGit { throw 'A caller must delegate Git operations to the shared core.' }
        Mock Invoke-RepositoryGitHub { throw 'A caller must delegate publication to the shared core.' }
    }

    It 'routes the Terraform driver through the shared core function' {
        $legacy = Invoke-AvmPreCommitForRepository @script:terraformOwnership -orgAndRepoName 'Azure/terraform-test' -repoId 'avm-res-test' `
            -repositoryConfigDir 'configuration' -defaultBranch main -planOnly $true -issueLog @('existing issue')
        $legacy.IssueLog | Should -Be @('existing issue')
        Should -Invoke Invoke-RepositoryFileSync -Exactly 1 -ParameterFilter {
            $Repository -ceq 'Azure/terraform-test' -and $DefaultBranch -ceq 'main' -and
            $PlanOnly -and -not $ReviewOnly -and -not $KeepBranch -and -not $StableBranch -and -not $VerifyCandidate -and
            $null -ne $Prepare -and $State.RepoId -ceq 'avm-res-test' -and $State.RepositoryConfigDir -ceq 'configuration' -and
            $State.CodeownersContent -cmatch '(?m)^\* @Azure/module-reviewers$' -and
            $State.CodeownersContent -cmatch '(?m)^\.github/CODEOWNERS @Azure/engineering-reviewers$' -and
            $State.CodeownersContent.EndsWith("metadata.json @Azure/azure-verified-modules-engineering-owners @Azure/azure-verified-modules-module-owners`n")
        }
        Should -Invoke Invoke-RepositoryGit -Times 0
        Should -Invoke Invoke-RepositoryGitHub -Times 0
    }

    It 'preserves the adapter return shape for no-change and plan outcomes' -ForEach @(
        @{ CoreStatus = 'NoChange'; Changed = $false; Plan = $false }
        @{ CoreStatus = 'Planned'; Changed = $true; Plan = $true }
    ) {
        $script:coreResult = @{ HasChanges = $Changed; Status = $CoreStatus; PullRequestUrl = 'unused'; HeadSha = 'unused' }
        Mock Invoke-RepositoryFileSync { $script:coreResult }
        $issues = @([pscustomobject]@{ message = 'existing issue' })
        $result = Invoke-AvmPreCommitForRepository @script:terraformOwnership -orgAndRepoName 'Azure/terraform-test' -repoId 'avm-res-test' `
            -repositoryConfigDir 'configuration' -defaultBranch main -planOnly $true -issueLog $issues
        $result | Should -BeOfType [hashtable]
        @($result.Keys | Sort-Object) | Should -Be @('HasChanges', 'IssueLog')
        $result.HasChanges | Should -Be $Changed
        [object]::ReferenceEquals($result.IssueLog, $issues) | Should -BeTrue
    }

    It 'imports the installed module before the shared core can clone in a fresh process' {
        $script:sequence = [System.Collections.Generic.List[string]]::new()
        Mock Import-Module { $script:sequence.Add('import') }
        Mock Invoke-RepositoryFileSync { $script:sequence.Add('clone'); @{ HasChanges = $false } }
        $null = Invoke-AvmPreCommitForRepository @script:terraformOwnership -orgAndRepoName 'Azure/terraform-test' -defaultBranch main -planOnly $true -issueLog @()
        $script:sequence.ToArray() | Should -Be @('import', 'clone')
        Should -Invoke Import-Module -Exactly 1 -ParameterFilter { $Name -ceq 'Avm.Authoring' -and $ErrorAction -eq 'Stop' }
    }

    It 'rejects legacy direct Terraform publication before cloning or diff generation' {
        { Invoke-AvmPreCommitForRepository @script:terraformOwnership -orgAndRepoName 'Azure/terraform-azure-avm-res-test' `
            -defaultBranch main -planOnly $false -issueLog @() } | Should -Throw '*Terraform apply requires candidate staging*'
        Should -Invoke Invoke-RepositoryFileSync -Times 0
        Should -Invoke Invoke-RepositoryGit -Times 0
        Should -Invoke Invoke-RepositoryGitHub -Times 0
    }

    It 'selects the checked-out authoring module only for plan-only previews' {
        $source = Join-Path $script:root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1'
        Mock Remove-AvmMetadataFileConflict { $false }
        Mock Resolve-AvmManagedFilesUpgradeDecision { @{ Upgrade = $false; Reason = 'current pin' } }
        Mock Invoke-AvmPreCommitWithUpgradeRetry { [pscustomobject]@{ Status = 'pass'; Steps = @() } }
        Mock Invoke-RepositoryFileSync {
            param($Prepare, $State, $PlanOnly)
            & $Prepare @{ Root = 'isolated-clone'; Repository = @{ full_name = 'Azure/terraform-test' }; State = $State; PlanOnly = $PlanOnly }
            @{ HasChanges = $false; Status = 'NoChange' }
        }
        $null = Invoke-AvmPreCommitForRepository @script:terraformOwnership -orgAndRepoName 'Azure/terraform-test' `
            -defaultBranch main -planOnly $true -authoringModulePath $source -issueLog @()
        Should -Invoke Import-Module -Exactly 1 -ParameterFilter { $Name -ceq $source }
        Should -Invoke Invoke-AvmPreCommitWithUpgradeRetry -Exactly 1 -ParameterFilter { $modulePath -ceq $source }

        { Invoke-AvmPreCommitForRepository @script:terraformOwnership -orgAndRepoName 'Azure/terraform-test' `
            -defaultBranch main -planOnly $false -authoringModulePath $source -issueLog @() } |
            Should -Throw '*only supported for plan-only*'
    }

    It 'uses the Gallery module only when candidate preparation explicitly selects it' {
        $script:preparedState = $null
        Mock Get-Module { @() }
        Mock Invoke-RepositoryFileSync {
            param($State)
            $script:preparedState = $State
            @{ HasChanges = $false; Status = 'NoChange' }
        }

        $null = Invoke-AvmPreCommitForRepository @script:terraformOwnership -orgAndRepoName 'Azure/terraform-test' `
            -repoId 'avm-res-test' -repositoryConfigDir 'configuration' -defaultBranch main -planOnly $false `
            -candidateOutputDirectory (Join-Path $TestDrive 'candidate') -useGalleryAuthoringModule -issueLog @()

        $script:preparedState.AuthoringModulePath | Should -BeNullOrEmpty
        Should -Invoke Import-Module -Exactly 1 -ParameterFilter {
            $Name -ceq 'Avm.Authoring' -and $Force -and $ErrorAction -eq 'Stop'
        }
        $source = Join-Path $script:root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1'
        {
            Invoke-AvmPreCommitForRepository @script:terraformOwnership -orgAndRepoName 'Azure/terraform-test' `
                -defaultBranch main -planOnly $false -authoringModulePath $source -useGalleryAuthoringModule -issueLog @()
        } | Should -Throw '*Gallery candidate checks cannot use*'
    }

    It 'does not replace the checked-out authoring module with the Gallery release' {
        $source = Join-Path $script:root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1'
        Mock Invoke-AvmPreCommit { [pscustomobject]@{ Status = 'pass' } }
        Mock Update-PSResource { throw 'Gallery must not be upgraded during a branch preview.' }
        $null = Invoke-AvmPreCommitWithUpgradeRetry -repoId 'avm-res-test' `
            -repositoryConfigDir 'configuration' -modulePath $source
        Should -Invoke Import-Module -Exactly 1 -ParameterFilter { $Name -ceq $source -and $Force }
        Should -Invoke Invoke-AvmPreCommit -Exactly 1 -ParameterFilter { $SkipModuleVersionCheck }
        Should -Invoke Update-PSResource -Times 0
    }

    It 'keeps the Gallery version check enabled without a checked-out source' {
        Mock Invoke-AvmPreCommit { [pscustomobject]@{ Status = 'pass' } }
        $null = Invoke-AvmPreCommitWithUpgradeRetry -repoId 'avm-res-test' -repositoryConfigDir 'configuration'
        Should -Invoke Invoke-AvmPreCommit -Exactly 1 -ParameterFilter { -not $SkipModuleVersionCheck }
    }

    It 'keeps the existing Terraform preparation and upgrade behavior in its adapter' {
        Mock Remove-AvmMetadataFileConflict { $false }
        Mock Resolve-AvmManagedFilesUpgradeDecision { @{ Upgrade = $true; Reason = 'forced update' } }
        Mock Invoke-AvmPreCommitWithUpgradeRetry { [pscustomobject]@{ Status = 'pass'; Steps = @() } }
        Mock Invoke-RepositoryFileSync {
            param($Prepare, $State, $PlanOnly)
            & $Prepare @{ Root = 'isolated-clone'; Repository = @{ full_name = 'Azure/terraform-test' }; State = $State; PlanOnly = $PlanOnly }
            @{ HasChanges = $true; Status = 'Planned' }
        }
        $null = Invoke-AvmPreCommitForRepository @script:terraformOwnership -orgAndRepoName 'Azure/terraform-test' -repoId 'avm-res-test' `
            -repositoryConfigDir 'configuration' -defaultBranch main -planOnly $true -forceFileUpdate $true -issueLog @()
        Should -Invoke Resolve-AvmManagedFilesUpgradeDecision -Exactly 1 -ParameterFilter { $forceFileUpdate -and $repoRoot -eq 'isolated-clone' }
        Should -Invoke Invoke-AvmPreCommitWithUpgradeRetry -Exactly 1 -ParameterFilter {
            $repoId -eq 'avm-res-test' -and $repositoryConfigDir -eq 'configuration' -and $upgradeManagedFiles
        }
        Should -Invoke Set-TerraformCodeowners -Exactly 1 -ParameterFilter {
            $RepositoryRoot -ceq 'isolated-clone' -and
            $Content -cmatch '(?m)^\* @Azure/module-reviewers$' -and
            $Content -cmatch '(?m)^\.github/CODEOWNERS @Azure/engineering-reviewers$' -and
            $Content.EndsWith("metadata.json @Azure/azure-verified-modules-engineering-owners @Azure/azure-verified-modules-module-owners`n")
        }
    }

    It 'does not write CODEOWNERS when the authoring gauntlet fails' {
        Mock Remove-AvmMetadataFileConflict { $false }
        Mock Resolve-AvmManagedFilesUpgradeDecision { @{ Upgrade = $false; Reason = 'current pin' } }
        Mock Invoke-AvmPreCommitWithUpgradeRetry { [pscustomobject]@{ Status = 'fail'; Steps = @() } }
        Mock Invoke-RepositoryFileSync {
            param($Prepare, $State, $PlanOnly)
            & $Prepare @{ Root = 'isolated-clone'; Repository = @{ full_name = 'Azure/terraform-test' }; State = $State; PlanOnly = $PlanOnly }
        }
        { Invoke-AvmPreCommitForRepository @script:terraformOwnership -orgAndRepoName 'Azure/terraform-test' `
            -repoId 'avm-res-test' -repositoryConfigDir 'configuration' -defaultBranch main -planOnly $true -issueLog @() } |
            Should -Throw "*avm pre-commit returned status 'fail'*"
        Should -Invoke Set-TerraformCodeowners -Times 0
    }

    It 'requires explicit ownership inputs for legacy repository sync' {
        $command = Get-Command Invoke-AvmPreCommitForRepository
        foreach ($name in @('codeOwnersDefaultTeams', 'codeOwnersFileProtectionTeams')) {
            $parameter = $command.Parameters[$name]
            @($parameter.Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory }) |
                Should -HaveCount 1
        }
    }

    It 'rejects invalid ownership before the shared core can clone or publish' {
        { Invoke-AvmPreCommitForRepository -codeOwnersDefaultTeams @('module-reviewers') `
            -codeOwnersFileProtectionTeams @('bad team') `
            -orgAndRepoName 'Azure/terraform-test' -defaultBranch main -issueLog @() } | Should -Throw '*team slug*'
        Should -Invoke Invoke-RepositoryFileSync -Times 0
    }

    It 'retains the production driver call for Terraform CODEOWNERS' {
        $driver = Get-Content -LiteralPath (Join-Path $script:root 'repository-management' 'repository-sync' 'scripts' 'Invoke-RepositorySync.ps1') -Raw
        $driver | Should -Match 'Invoke-AvmPreCommitForRepository'
        $driver | Should -Match '-codeOwnersDefaultTeams\s+\$settings\.CodeOwnersDefaultTeams'
        $driver | Should -Match '-codeOwnersFileProtectionTeams\s+\$settings\.CodeOwnersFileProtectionTeams'
    }

    It 'loads the standalone shared library without importing the Terraform adapter' {
        $scriptPath = Join-Path $script:shared 'RepositoryFileSync.ps1'
        $loaded = & {
            param($Path)
            . $Path
            (Get-Command Invoke-RepositoryFileSync -CommandType Function).ScriptBlock.File
        } $scriptPath
        $loaded | Should -BeExactly $scriptPath
        $core = Get-Content -LiteralPath $scriptPath -Raw
        $core | Should -Not -Match 'AvmPreCommit\.ps1|function Invoke-AvmPreCommitForRepository|Invoke-AvmPreCommitWithUpgradeRetry'
        $terraform = Get-Content -LiteralPath (Join-Path $script:shared 'AvmPreCommit.ps1') -Raw
        $terraform | Should -Match "Join-Path \`$PSScriptRoot 'RepositoryFileSync.ps1'"
        $terraform | Should -Not -Match 'function Invoke-RepositoryFileSync|function Assert-RepositorySync|function Get-RepositorySyncComparison'
    }
}

Describe 'Invoke-RepositoryFileSync preview (-WhatIf) reporting' {
    It 'reports the caller-signaled planned change while staying a preview' {
        $result = Invoke-RepositoryFileSync -Repository 'Azure/bicep-registry-modules' -DefaultBranch main -PlanHasChanges -WhatIf
        $result.HasChanges | Should -BeTrue
        $result.Status | Should -Be 'Preview'
        $result.PullRequestUrl | Should -BeNullOrEmpty
        $result.HeadSha | Should -BeNullOrEmpty
    }

    It 'reports no changes when the caller signals none, even under -WhatIf' {
        $result = Invoke-RepositoryFileSync -Repository 'Azure/bicep-registry-modules' -DefaultBranch main -WhatIf
        $result.HasChanges | Should -BeFalse
        $result.Status | Should -Be 'Preview'
    }
}

Describe 'Shared candidate identity, scope, and commit history guards' {
    BeforeEach {
        $script:context = New-SyncTestContext
        $script:candidate = New-SyncTestPullRequest
        Mock Invoke-RepositoryGitHubApi { throw 'Unexpected API call.' }
    }

    It 'accepts the exact expected app-owned candidate' {
        { Assert-RepositorySyncPullRequest -Context $script:context -PullRequest $script:candidate } | Should -Not -Throw
    }

    It 'rejects unsafe candidate identities or pre-enabled auto-merge' -ForEach @(
        @{ Area = 'user'; Property = 'login'; Value = 'human' }
        @{ Area = 'user'; Property = 'id'; Value = 1 }
        @{ Area = 'user'; Property = 'type'; Value = 'User' }
        @{ Area = 'base'; Property = 'ref'; Value = 'release' }
        @{ Area = 'baseRepo'; Property = 'id'; Value = 1 }
        @{ Area = 'baseRepo'; Property = 'default_branch'; Value = 'release' }
        @{ Area = 'baseRepo'; Property = 'full_name'; Value = 'Other/repository' }
        @{ Area = 'head'; Property = 'ref'; Value = 'other-branch' }
        @{ Area = 'head'; Property = 'sha'; Value = ('c' * 40) }
        @{ Area = 'headRepo'; Property = 'id'; Value = 1 }
        @{ Area = 'headRepo'; Property = 'full_name'; Value = 'Other/repository' }
        @{ Area = 'headRepo'; Property = 'fork'; Value = $true }
        @{ Area = 'pr'; Property = 'draft'; Value = $true }
        @{ Area = 'pr'; Property = 'state'; Value = 'closed' }
        @{ Area = 'pr'; Property = 'auto_merge'; Value = @{ merge_method = 'squash' } }
    ) {
        $target = switch ($Area) {
            user { $script:candidate.user }
            base { $script:candidate.base }
            baseRepo { $script:candidate.base.repo }
            head { $script:candidate.head }
            headRepo { $script:candidate.head.repo }
            pr { $script:candidate }
        }
        $target.$Property = $Value
        { Assert-RepositorySyncPullRequest -Context $script:context -PullRequest $script:candidate } | Should -Throw
    }

    It 'rejects unlisted or missing prepared file changes' {
        { Assert-RepositorySyncFileScope -Paths @('.github/CODEOWNERS', 'other.ps1') -AllowedPaths @('.github/CODEOWNERS') } | Should -Throw '*outside*'
        { Assert-RepositorySyncFileScope -Paths @() -AllowedPaths @('.github/CODEOWNERS') -ExpectedPaths @('.github/CODEOWNERS') } | Should -Throw '*differs*'
    }

    It 'validates later history pages for human work before reusing a stable branch' {
        Mock Invoke-RepositoryGitHubApi {
            $commits = if ($Endpoint.EndsWith('page=1')) {
                1..100 | ForEach-Object { [pscustomobject]@{ sha = $_.ToString('x40'); author = New-SyncTestActor; committer = New-SyncTestActor } }
            } else {
                [pscustomobject]@{ sha = (101).ToString('x40'); author = [pscustomobject]@{ login = 'human'; id = 1; type = 'User' }; committer = New-SyncTestActor }
            }
            [pscustomobject]@{
                base_commit = @{ sha = $script:context.BaseSha }
                total_commits = 101
                commits = @($commits)
                files = @([pscustomobject]@{ filename = '.github/CODEOWNERS' })
            }
        }
        { Get-RepositorySyncComparison -Context $script:context -HeadSha $script:context.HeadSha } | Should -Throw '*expected app bot*'
        Should -Invoke Invoke-RepositoryGitHubApi -Exactly 2
    }
}

Describe 'Shared immutable repository file reads' {
    BeforeEach {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes("hello`n")
        $script:file = [pscustomobject]@{
            type = 'file'; path = 'index.csv'; encoding = 'base64'
            size = $bytes.Length; content = [Convert]::ToBase64String($bytes)
            sha = Get-RepositoryGitBlobSha -Bytes $bytes
        }
        Mock Invoke-RepositoryGitHubApi { $script:file }
    }

    It 'preserves verified UTF-8 data using the existing blob hash algorithm' {
        $value = Get-RepositoryFileAtCommit -Repository 'Azure/example' -Path 'index.csv' -Sha ('a' * 40)
        $value.Content | Should -BeExactly "hello`n"
        $value.Sha | Should -BeExactly 'ce013625030ba8dba906f756967f9e9ca394464a'
    }

    It 'rejects wrong paths, nonfiles, partial metadata, and corrupted content' -ForEach @(
        @{ Property = 'type'; Value = 'symlink' }
        @{ Property = 'path'; Value = 'different.csv' }
        @{ Property = 'encoding'; Value = 'none' }
        @{ Property = 'size'; Value = 99 }
        @{ Property = 'sha'; Value = ('0' * 40) }
        @{ Property = 'content'; Value = 'invalid !' }
    ) {
        $script:file.$Property = $Value
        { Get-RepositoryFileAtCommit -Repository 'Azure/example' -Path 'index.csv' -Sha ('a' * 40) } | Should -Throw
    }
}

Describe 'Bulk repository file reads at a pinned commit' {
    BeforeEach {
        $script:gitCalls = [System.Collections.Generic.List[object]]::new()
        $script:root = $null
        Mock Invoke-RepositoryGit {
            $script:gitCalls.Add($Arguments)
            if ($Arguments[0] -ceq 'clone') {
                $script:root = $Arguments[-1]
                $null = New-Item -ItemType Directory -Path $script:root -Force
            }
            if ($Arguments[0] -ceq 'checkout') {
                $resFile = Join-Path $script:root (Join-Path 'avm' (Join-Path 'res' (Join-Path 'test' (Join-Path 'module' 'metadata.json'))))
                $ptnFile = Join-Path $script:root (Join-Path 'avm' (Join-Path 'ptn' (Join-Path 'test' (Join-Path 'module' 'metadata.json'))))
                $null = New-Item -ItemType Directory -Path (Split-Path -Parent $resFile) -Force
                [System.IO.File]::WriteAllText($resFile, 'content-a')
                $null = New-Item -ItemType Directory -Path (Split-Path -Parent $ptnFile) -Force
                [System.IO.File]::WriteAllText($ptnFile, 'content-b')
            }
            ''
        }
    }

    It 'clones once with a blob-filtered sparse checkout pinned to the exact commit sha' {
        $sha = 'a' * 40
        $files = Get-RepositoryFilesAtCommit -Repository 'Azure/example' -Sha $sha `
            -Paths @('avm/res/test/module/metadata.json', 'avm/ptn/test/module/metadata.json')
        @($script:gitCalls | Where-Object { $_[0] -eq 'clone' }).Count | Should -Be 1
        $clone = @($script:gitCalls | Where-Object { $_[0] -eq 'clone' })[0]
        $clone | Should -Contain '--filter=blob:none'
        $clone | Should -Contain '--no-checkout'
        $fetch = @($script:gitCalls | Where-Object { $_[0] -eq 'fetch' })[0]
        $fetch | Should -Contain $sha
        $sparse = @($script:gitCalls | Where-Object { $_[0] -eq 'sparse-checkout' })[0]
        $sparse | Should -Contain 'avm/res/test/module/metadata.json'
        $sparse | Should -Contain 'avm/ptn/test/module/metadata.json'
        $files['avm/res/test/module/metadata.json'].Content | Should -BeExactly 'content-a'
        $files['avm/res/test/module/metadata.json'].Sha |
            Should -BeExactly (Get-RepositoryGitBlobSha -Bytes ([System.Text.Encoding]::UTF8.GetBytes('content-a')))
        $files['avm/ptn/test/module/metadata.json'].Content | Should -BeExactly 'content-b'
    }

    It 'rejects path traversal before any git command runs' {
        { Get-RepositoryFilesAtCommit -Repository 'Azure/example' -Sha ('a' * 40) -Paths @('../secret') } | Should -Throw
        $script:gitCalls.Count | Should -Be 0
    }

    It 'fails when the sparse checkout does not produce an expected file' {
        Mock Invoke-RepositoryGit { '' }
        { Get-RepositoryFilesAtCommit -Repository 'Azure/example' -Sha ('a' * 40) -Paths @('avm/res/test/module/metadata.json') } |
            Should -Throw
    }
}
