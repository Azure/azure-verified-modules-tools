. (Join-Path $PSScriptRoot 'RetryHelpers.ps1')
. (Join-Path $PSScriptRoot 'RepoTree.ps1')

function Assert-RepositorySyncActor {
    param([AllowNull()] [object] $Actor, [AllowNull()] [object] $ExpectedActor)

    if ($ExpectedActor -and (-not $Actor -or $Actor.login -cne $ExpectedActor.login -or
        $Actor.id -ne $ExpectedActor.id -or $Actor.type -cne $ExpectedActor.type)) {
        throw [System.InvalidOperationException]::new('The repository synchronization candidate is not owned by the expected app bot.')
    }
}

function Get-RepositorySyncConfiguredBotActor {
    Set-StrictMode -Version 3.0

    $login = [string]$env:AVM_APP_BOT_LOGIN
    if ([string]::IsNullOrWhiteSpace($login)) {
        throw [System.InvalidOperationException]::new('AVM_APP_BOT_LOGIN must be configured with the AVM app bot login.')
    }
    $login = $login.Trim()
    if ($login -cmatch '[\x00-\x1F\x7F]') {
        throw [System.InvalidOperationException]::new('AVM_APP_BOT_LOGIN must not contain control characters.')
    }

    $idText = [string]$env:AVM_APP_BOT_USER_ID
    $id = 0L
    if ([string]::IsNullOrWhiteSpace($idText) -or -not [long]::TryParse($idText.Trim(), [ref]$id) -or $id -le 0) {
        throw [System.InvalidOperationException]::new('AVM_APP_BOT_USER_ID must be configured with the positive numeric AVM app bot user database ID.')
    }

    [pscustomobject]@{ login = $login; id = $id; type = 'Bot' }
}

function Assert-RepositorySyncFileScope {
    param([AllowEmptyCollection()] [string[]] $Paths, [string[]] $AllowedPaths, [string[]] $ExpectedPaths)

    $actual = [System.Collections.Generic.HashSet[string]]::new([string[]]$Paths, [System.StringComparer]::Ordinal)
    if ($AllowedPaths.Count -gt 0) {
        $allowed = [System.Collections.Generic.HashSet[string]]::new([string[]]$AllowedPaths, [System.StringComparer]::Ordinal)
        if (-not $allowed.IsSupersetOf($actual)) {
            throw [System.InvalidOperationException]::new('Repository synchronization contains changes outside its allowed file scope.')
        }
    }
    if ($null -ne $ExpectedPaths -and -not $actual.SetEquals([string[]]$ExpectedPaths)) {
        throw [System.InvalidOperationException]::new('The remote changed-file scope differs from the prepared repository changes.')
    }
}

function Assert-RepositorySyncPullRequest {
    param([hashtable] $Context, [object] $PullRequest, [switch] $Merged)

    Set-StrictMode -Version 3.0
    Assert-RepositorySyncActor -Actor $PullRequest.user -ExpectedActor $Context.ExpectedActor
    $allowAutoMerge = $Context.ContainsKey('AllowAutoMerge') -and $Context.AllowAutoMerge
    $requireAutoMerge = $Context.ContainsKey('RequireAutoMerge') -and $Context.RequireAutoMerge
    if ($PullRequest.auto_merge -and -not $allowAutoMerge) {
        throw [System.InvalidOperationException]::new('The candidate already has auto-merge enabled; review that configuration before synchronizing.')
    }
    if ($requireAutoMerge) {
        if (-not $PullRequest.auto_merge -or $PullRequest.auto_merge.merge_method -cne 'squash') {
            throw [System.InvalidOperationException]::new(
                'The synchronization pull request did not enable the expected squash auto-merge.')
        }
        Assert-RepositorySyncActor -Actor $PullRequest.auto_merge.enabled_by -ExpectedActor $Context.ExpectedActor
    }
    $state = if ($Merged) { 'closed' } else { 'open' }
    if ($PullRequest.state -cne $state -or [bool]$PullRequest.merged -ne $Merged.IsPresent -or $PullRequest.draft -or
        $PullRequest.base.ref -cne $Context.DefaultBranch -or $PullRequest.base.repo.default_branch -cne $Context.DefaultBranch -or
        $PullRequest.base.repo.id -ne $Context.Repository.id -or
        $PullRequest.base.repo.full_name -cne $Context.Repository.full_name -or
        $PullRequest.head.ref -cne $Context.Branch -or $PullRequest.head.repo.id -ne $Context.Repository.id -or
        $PullRequest.head.repo.full_name -cne $Context.Repository.full_name -or $PullRequest.head.repo.fork -or
        $PullRequest.head.sha -cne $Context.HeadSha -or
        $PullRequest.html_url -cne "https://github.com/$($Context.Repository.full_name)/pull/$($PullRequest.number)") {
        throw [System.InvalidOperationException]::new('The synchronization pull request has an unexpected repository, author, branch, head, or state.')
    }
}

function Get-RepositorySyncComparison {
    param([hashtable] $Context, [string] $HeadSha)

    Set-StrictMode -Version 3.0
    $page = 1
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $first = $null
    do {
        $value = Invoke-RepositoryGitHubApi -Endpoint "repos/$($Context.Repository.full_name)/compare/$($Context.BaseSha)...$($HeadSha)?per_page=100&page=$page"
        if ($null -eq $first) { $first = $value }
        if ($value.base_commit.sha -cne $Context.BaseSha -or $value.total_commits -ne $first.total_commits) {
            throw [System.IO.InvalidDataException]::new('GitHub returned inconsistent comparison data.')
        }
        foreach ($commit in @($value.commits)) {
            if ($commit.sha -cnotmatch '^[0-9a-f]{40}$' -or -not $seen.Add($commit.sha)) {
                throw [System.IO.InvalidDataException]::new('GitHub returned duplicate comparison commits.')
            }
            Assert-RepositorySyncActor -Actor $commit.author -ExpectedActor $Context.ExpectedActor
            Assert-RepositorySyncActor -Actor $commit.committer -ExpectedActor $Context.ExpectedActor
        }
        $page++
    } while (@($value.commits).Count -eq 100 -and $seen.Count -lt $first.total_commits)
    if ($seen.Count -ne $first.total_commits) {
        throw [System.IO.InvalidDataException]::new('GitHub returned incomplete comparison history.')
    }
    $paths = @($first.files | ForEach-Object { $_.filename; if ($_.PSObject.Properties['previous_filename']) { $_.previous_filename } })
    Assert-RepositorySyncFileScope -Paths $paths -AllowedPaths $Context.AllowedPaths
    return $first
}

function Assert-RepositorySyncCandidate {
    param([hashtable] $Context)

    Set-StrictMode -Version 3.0
    $repo = $Context.Repository.full_name
    $pull = Invoke-RepositoryGitHubApi -Endpoint "repos/$repo/pulls/$($Context.PullRequest.number)"
    Assert-RepositorySyncPullRequest -Context $Context -PullRequest $pull
    $files = [System.Collections.Generic.List[object]]::new()
    $page = 1
    do {
        $batch = @(Invoke-RepositoryGitHubApi -Endpoint "repos/$repo/pulls/$($pull.number)/files?per_page=100&page=$page")
        $files.AddRange([object[]]$batch)
        $page++
    } while ($batch.Count -eq 100)
    if ($files.Count -ne $pull.changed_files) {
        throw [System.IO.InvalidDataException]::new('GitHub returned incomplete pull request file data.')
    }
    $paths = @($files | ForEach-Object { $_.filename; if ($_.PSObject.Properties['previous_filename']) { $_.previous_filename } })
    Assert-RepositorySyncFileScope -Paths $paths -AllowedPaths $Context.AllowedPaths -ExpectedPaths $Context.ChangedPaths
    $comparison = Get-RepositorySyncComparison -Context $Context -HeadSha $Context.HeadSha
    $commit = Invoke-RepositoryGitHubApi -Endpoint "repos/$repo/commits/$($Context.HeadSha)"
    Assert-RepositorySyncActor -Actor $commit.author -ExpectedActor $Context.ExpectedActor
    Assert-RepositorySyncActor -Actor $commit.committer -ExpectedActor $Context.ExpectedActor
    if ($commit.sha -cne $Context.HeadSha -or $commit.commit.tree.sha -cne $Context.TreeSha -or
        $comparison.merge_base_commit.sha -cne $Context.BaseSha -or $pull.base.sha -cne $Context.BaseSha) {
        throw [System.InvalidOperationException]::new('The candidate no longer matches the prepared base, head, or tree.')
    }
    $Context.PullRequest = $pull
    $Context.Phase = 'Candidate'
    if ($Context.ValidateChange) { & $Context.ValidateChange $Context }
    $latest = Invoke-RepositoryGitHubApi -Endpoint "repos/$repo/pulls/$($pull.number)"
    Assert-RepositorySyncPullRequest -Context $Context -PullRequest $latest
    if ((Get-RepositoryBranchHead -Repository $repo -Branch $Context.DefaultBranch) -cne $Context.BaseSha -or
        (Get-RepositoryBranchHead -Repository $repo -Branch $Context.Branch) -cne $Context.HeadSha) {
        throw [System.InvalidOperationException]::new('The synchronization base or head moved during validation.')
    }
}

function Invoke-RepositoryFileSync {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [ValidatePattern('^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$')] [string] $Repository,
        [Parameter(Mandatory)] [string] $DefaultBranch,
        [switch] $PlanOnly,
        [switch] $ReviewOnly,
        [switch] $AutoMerge,
        [switch] $DirectCommit,
        [switch] $PlanHasChanges,
        [string] $CandidateOutputDirectory,
        [scriptblock] $Prepare,
        [hashtable] $GeneratedFiles = @{},
        [string[]] $AllowedPaths = @(),
        [switch] $FullCheckout,
        [string] $StableBranch,
        [switch] $KeepBranch,
        [switch] $VerifyCandidate,
        [object] $ExpectedActor,
        [scriptblock] $ValidateChange,
        [string] $ExpectedBaseSha,
        [long] $ExpectedRepositoryId,
        [hashtable] $State = @{},
        [string] $Title = 'chore: run avm pre-commit [skip ci]',
        [string] $CommitMessage,
        [string] $Body = @"
Automated ``avm pre-commit`` run from [azure-verified-modules-tools](https://github.com/Azure/azure-verified-modules-tools).

This PR is opened and merged by the AVM bot. ``[skip ci]`` is set on the commit so downstream workflows are not retriggered.
"@
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'
    $modulePublication = $Repository -match '^[^/]+/terraform-(?:azure|azapi|azurerm)-avm-' -and
        -not $PlanOnly -and -not $CandidateOutputDirectory -and -not $DirectCommit
    if ($modulePublication) {
        if (-not $State.ContainsKey('Candidate') -or -not $State.ContainsKey('ValidationReceiptDirectory') -or
            -not (Get-Command Assert-RepositorySyncValidationReceipt -CommandType Function -ErrorAction SilentlyContinue)) {
            throw [System.InvalidOperationException]::new('Module-file publication requires a validated candidate and receipt.')
        }
        Assert-RepositorySyncValidationReceipt -Candidate $State.Candidate -Directory $State.ValidationReceiptDirectory
        if ($State.Candidate.repository -cne $Repository -or $State.Candidate.phase -cne 'prepared' -or
            -not $State.Candidate.hasChanges -or $State.Candidate.planOnly -or
            $ExpectedBaseSha -cne $State.Candidate.baseSha) {
            throw [System.InvalidOperationException]::new('Module-file publication does not match the validated candidate.')
        }
    }
    $result = @{ HasChanges = $false; Status = 'NoChange'; PullRequestUrl = $null; HeadSha = $null }
    if (-not $PSCmdlet.ShouldProcess($Repository, 'Prepare repository synchronization changes')) {
        $result.HasChanges = $PlanHasChanges.IsPresent
        $result.Status = 'Preview'
        return $result
    }
    if ($CandidateOutputDirectory -and ($StableBranch -or $VerifyCandidate -or $ReviewOnly)) {
        throw [System.ArgumentException]::new('Local candidate staging cannot use stable branches, candidate verification, or review-only publication.')
    }
    if ($DirectCommit -and (
        $CandidateOutputDirectory -or $StableBranch -or $ReviewOnly -or $VerifyCandidate -or
        $AutoMerge -or $ExpectedActor -or $ValidateChange -or $AllowedPaths.Count -eq 0 -or
        $ExpectedRepositoryId -le 0 -or -not $ExpectedBaseSha
    )) {
        throw [System.ArgumentException]::new(
            'Direct repository synchronization requires the expected repository ID, base SHA, and allowed paths, and cannot use candidate or pull-request publication options.')
    }
    if ($DirectCommit -and [string]::IsNullOrWhiteSpace($env:GH_TOKEN)) {
        throw [System.InvalidOperationException]::new(
            'Direct repository synchronization requires an explicit app installation token.')
    }
    if ($CandidateOutputDirectory) {
        $oldPatch = Join-Path $CandidateOutputDirectory 'candidate.patch'
        if (Test-Path -LiteralPath $oldPatch) {
            Remove-Item -LiteralPath $oldPatch -Force -ErrorAction Stop
        }
    }
    if ($ExpectedBaseSha -and $ExpectedBaseSha -cnotmatch '^[0-9a-f]{40}$') {
        throw [System.ArgumentException]::new('The expected synchronization base must be a 40-character Git SHA.')
    }
    if ($StableBranch -and -not $ExpectedActor) {
        throw [System.ArgumentException]::new('Stable synchronization branches require an expected app actor.')
    }
    if (($StableBranch -or $ExpectedActor -or $ValidateChange) -and -not $VerifyCandidate) {
        throw [System.ArgumentException]::new('Stable branches, expected actors, and validation hooks require candidate verification.')
    }
    if ($AutoMerge -and ($ReviewOnly -or $CandidateOutputDirectory)) {
        throw [System.ArgumentException]::new(
            'Auto-merge requires pull-request publication and cannot use review-only or candidate-output staging.')
    }
    if ($AutoMerge -and -not $VerifyCandidate) {
        throw [System.ArgumentException]::new('Auto-merge requires verified candidate publication.')
    }
    if ($ExpectedActor) {
        if ([string]::IsNullOrWhiteSpace($env:GH_TOKEN)) {
            throw [System.InvalidOperationException]::new('Repository synchronization requires an explicit app installation token.')
        }
        $installation = Invoke-RepositoryGitHubApi -Endpoint 'installation/repositories?per_page=100'
        $viewer = Invoke-RepositoryGitHub -AsJson -ReadOnly -Arguments @('api', 'graphql', '--raw-field', 'query={ viewer { login databaseId } }')
        if ($installation.total_count -ne 1 -or @($installation.repositories).Count -ne 1 -or
            $installation.repositories[0].full_name -cne $Repository -or
            $viewer.data.viewer.login -cne $ExpectedActor.login -or $viewer.data.viewer.databaseId -ne $ExpectedActor.id) {
            throw [System.InvalidOperationException]::new('The authenticated app or its target-only token scope is unexpected.')
        }
    }
    $repo = [pscustomobject]@{ full_name = $Repository }
    if ($VerifyCandidate -or $DirectCommit) {
        $repo = Invoke-RepositoryGitHubApi -Endpoint "repos/$Repository"
        if ($repo.full_name -cne $Repository -or $repo.default_branch -cne $DefaultBranch -or $repo.fork -or $repo.archived -or $repo.disabled) {
            throw [System.InvalidOperationException]::new('The synchronization target or default branch is unexpected.')
        }
        if ($DirectCommit -and $repo.id -ne $ExpectedRepositoryId) {
            throw [System.InvalidOperationException]::new(
                "The synchronization target repository ID changed from $ExpectedRepositoryId to $($repo.id).")
        }
        if ($ExpectedActor -and $repo.id -ne $installation.repositories[0].id) {
            throw [System.InvalidOperationException]::new('The synchronization target repository ID does not match the app installation.')
        }
    }
    $parent = Join-Path ([System.IO.Path]::GetTempPath()) ("avm-pre-commit-" + [guid]::NewGuid().ToString('n'))
    $root = Join-Path $parent 'repository'
    $null = New-Item -ItemType Directory -Path $parent
    try {
        $clone = @('clone', '--quiet', '--depth', '1', '--branch', $DefaultBranch)
        $sparseCheckout = $AllowedPaths.Count -gt 0 -and -not $FullCheckout
        if ($sparseCheckout) { $clone += @('--filter=blob:none', '--no-checkout') }
        $null = Invoke-RepositoryGit -Arguments ($clone + @("https://github.com/$Repository.git", $root)) -WorkingDirectory $parent -MaxRetries 5 -ReadOnly
        if ($DirectCommit) {
            $null = Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('read-tree', 'HEAD')
        }
        elseif ($sparseCheckout) {
            $null = Invoke-RepositoryGit -WorkingDirectory $root -Arguments (@('sparse-checkout', 'set', '--no-cone', '--') + $AllowedPaths)
            $null = Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('checkout', '--quiet', $DefaultBranch)
        }
        $null = Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('config', '--local', 'credential.helper', '!gh auth git-credential')
        $null = Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('config', '--local', 'core.hooksPath', (Join-Path $parent 'disabled-hooks'))
        $baseSha = Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('rev-parse', 'HEAD')
        if ($baseSha -cnotmatch '^[0-9a-f]{40}$') { throw [System.IO.InvalidDataException]::new('Invalid synchronization base SHA.') }
        if ($ExpectedBaseSha -and $baseSha -cne $ExpectedBaseSha) {
            throw [System.InvalidOperationException]::new('The target branch moved since candidate validation; run repository sync again.')
        }
        $context = @{
            Repository = $repo; Root = $root; BaseSha = $baseSha; DefaultBranch = $DefaultBranch
            AllowedPaths = $AllowedPaths; ExpectedActor = $ExpectedActor; ValidateChange = $ValidateChange
            State = $State; PlanOnly = $PlanOnly.IsPresent; Phase = 'Base'
            AllowAutoMerge = $AutoMerge.IsPresent; RequireAutoMerge = $false
        }
        if ($ValidateChange) { & $ValidateChange $context }
        Push-Location $root
        try {
            if ($Prepare) { & $Prepare $context }
            if ($DirectCommit) {
                $rootEntries = (Invoke-RepositoryGit -WorkingDirectory $root -Arguments @(
                        'ls-tree', '--name-only', '-z', $baseSha
                    )).Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)
            }
            foreach ($path in $GeneratedFiles.Keys) {
                if ($path -cmatch '(^/|\\|(^|/)\.\.?(/|$)|(^|/)\.git(/|$)|[\r\n])') {
                    throw [System.ArgumentException]::new('Generated files must use repository-relative paths without traversal.')
                }
                Assert-RepositorySyncFileScope -Paths @($path) -AllowedPaths $AllowedPaths
                $entry = Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('ls-tree', $baseSha, '--', $path)
                if ($DirectCommit) {
                    if ($path.Contains('/')) {
                        throw [System.IO.InvalidDataException]::new("Policy synchronization requires a root path: '$path'.")
                    }
                    if ($path -iin $rootEntries -and $path -cnotin $rootEntries) {
                        throw [System.IO.InvalidDataException]::new(
                            "Policy synchronization cannot replace a differently cased path '$path' at $baseSha.")
                    }
                    if ($entry -and $entry -cnotmatch '^100(?:644|755) blob [0-9a-f]{40}\t') {
                        throw [System.IO.InvalidDataException]::new(
                            "Policy synchronization cannot replace a non-regular path '$path' at $baseSha.")
                    }
                    $projection = Join-Path $parent 'policy-projection'
                    [System.IO.File]::WriteAllText($projection, [string]$GeneratedFiles[$path], [System.Text.UTF8Encoding]::new($false))
                    $blob = Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('hash-object', '-w', '--no-filters', $projection)
                    $mode = if ($entry) { $entry.Substring(0, 6) } else { '100644' }
                    $null = Invoke-RepositoryGit -WorkingDirectory $root -Arguments @(
                        'update-index', '--add', '--cacheinfo', "$mode,$blob,$path"
                    )
                    continue
                }
                elseif ($entry -cnotmatch '^100(?:644|755) blob [0-9a-f]{40}\t') {
                    throw [System.IO.InvalidDataException]::new('Generated-file synchronization requires an existing regular target file.')
                }
                $destination = Join-Path $root $path.Replace('/', [System.IO.Path]::DirectorySeparatorChar)
                [System.IO.File]::WriteAllText($destination, [string]$GeneratedFiles[$path], [System.Text.UTF8Encoding]::new($false))
            }
            $status = if ($DirectCommit) {
                Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('diff', '--cached', '--name-status')
            }
            else {
                Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('status', '--porcelain')
            }
            $result.HasChanges = -not [string]::IsNullOrWhiteSpace($status)
            if (-not $result.HasChanges) {
                if ($CandidateOutputDirectory) {
                    $null = New-Item -ItemType Directory -Path $CandidateOutputDirectory -Force
                    $candidate = [ordered]@{
                        schemaVersion = 1
                        repository    = $Repository
                        phase         = 'prepared'
                        defaultBranch = $DefaultBranch
                        baseSha       = $baseSha
                        hasChanges    = $false
                        planOnly      = $PlanOnly.IsPresent
                    }
                    [System.IO.File]::WriteAllText(
                        (Join-Path $CandidateOutputDirectory 'candidate.json'),
                        (ConvertTo-Json -InputObject $candidate -Depth 5) + "`n",
                        [System.Text.UTF8Encoding]::new($false))
                }
                return $result
            }
            Write-Host $status
            if ($PlanOnly -and -not $CandidateOutputDirectory) { $result.Status = 'Planned'; return $result }
            if (-not $DirectCommit) {
                $null = Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('add', '--all')
            }
            $paths = Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('diff', '--cached', '--no-renames', '--name-only', '-z')
            $context.ChangedPaths = @($paths.Split([char]0, [System.StringSplitOptions]::RemoveEmptyEntries))
            Assert-RepositorySyncFileScope -Paths $context.ChangedPaths -AllowedPaths $AllowedPaths
            $context.TreeSha = Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('write-tree')
            if ($modulePublication) {
                if ($context.TreeSha -cne $State.Candidate.treeSha) {
                    throw [System.IO.InvalidDataException]::new('The publication tree differs from the validated candidate.')
                }
                Assert-RepositorySyncFileScope -Paths $context.ChangedPaths -AllowedPaths @() -ExpectedPaths $State.Candidate.changedPaths
            }
            $branch = if ($StableBranch) { $StableBranch } else { 'avm-bot/pre-commit-' + (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmss') }
            $context.Branch = $branch
            $commitActor = if ($ExpectedActor) { $ExpectedActor } else { Get-RepositorySyncConfiguredBotActor }
            $author = $commitActor.login
            $email = "$($commitActor.id)+$($commitActor.login)@users.noreply.github.com"
            $identity = @('-c', "user.name=$author", '-c', "user.email=$email")
            $message = if ($CommitMessage) { $CommitMessage } else { $Title }
            if ($DirectCommit) {
                $null = Invoke-RepositoryGit -WorkingDirectory $root -Arguments ($identity + @(
                    'commit', '--quiet', '-m', $message
                ))
                $headSha = Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('rev-parse', 'HEAD')
                if ($headSha -cnotmatch '^[0-9a-f]{40}$' -or
                    (Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('rev-parse', 'HEAD^{tree}')) -cne $context.TreeSha -or
                    (Get-RepositoryBranchHead -Repository $Repository -Branch $DefaultBranch) -cne $baseSha) {
                    throw [System.InvalidOperationException]::new(
                        'The direct synchronization base or prepared commit changed before publication.')
                }
                $pushError = $null
                try {
                    $null = Invoke-RepositoryGit -WorkingDirectory $root -Arguments @(
                        'push', '--quiet', 'origin', "HEAD:refs/heads/$DefaultBranch"
                    )
                }
                catch {
                    $pushError = $_
                }
                $mainSha = Get-RepositoryBranchHead -Repository $Repository -Branch $DefaultBranch
                if ($mainSha -cne $headSha) {
                    if ($pushError) { throw $pushError }
                    throw [System.InvalidOperationException]::new(
                        'The direct synchronization commit is not the target branch head.')
                }
                $commit = Invoke-RepositoryGitHubApi -Endpoint "repos/$Repository/commits/$headSha"
                Assert-RepositorySyncActor -Actor $commit.author -ExpectedActor $commitActor
                Assert-RepositorySyncActor -Actor $commit.committer -ExpectedActor $commitActor
                if ($commit.sha -cne $headSha -or $commit.commit.tree.sha -cne $context.TreeSha -or
                    @($commit.parents).Count -ne 1 -or $commit.parents[0].sha -cne $baseSha) {
                    throw [System.InvalidOperationException]::new(
                        'The direct synchronization commit has an unexpected tree, actor, or parent.')
                }
                $result.Status = 'DirectCommit'
                $result.HeadSha = $headSha
                return $result
            }
            if ($CandidateOutputDirectory) {
                $null = Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('checkout', '--quiet', '-b', $branch)
                $null = Invoke-RepositoryGit -WorkingDirectory $root -Arguments ($identity + @('commit', '--quiet', '-m', $message))
                $headSha = Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('rev-parse', 'HEAD')
                if ($headSha -cnotmatch '^[0-9a-f]{40}$' -or
                    (Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('rev-parse', 'HEAD^{tree}')) -cne $context.TreeSha -or
                    -not [string]::IsNullOrWhiteSpace((Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('status', '--porcelain')))) {
                    throw [System.InvalidOperationException]::new('The locally staged candidate is not a clean commit with the prepared file tree.')
                }
                $null = New-Item -ItemType Directory -Path $CandidateOutputDirectory -Force
                $archivePath = Join-Path $CandidateOutputDirectory 'candidate.tar'
                $null = Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('archive', '--format=tar', "--output=$archivePath", 'HEAD')
                $candidate = [ordered]@{
                    schemaVersion = 1
                    repository    = $Repository
                    phase         = 'prepared'
                    defaultBranch = $DefaultBranch
                    baseSha       = $baseSha
                    hasChanges    = $true
                    planOnly      = $PlanOnly.IsPresent
                    headSha       = $headSha
                    treeSha       = $context.TreeSha
                    changedPaths  = $context.ChangedPaths
                }
                [System.IO.File]::WriteAllText(
                    (Join-Path $CandidateOutputDirectory 'candidate.json'),
                    (ConvertTo-Json -InputObject $candidate -Depth 5) + "`n",
                    [System.Text.UTF8Encoding]::new($false))
                $result.Status = if ($PlanOnly) { 'Planned' } else { 'Staged' }
                $result.HeadSha = $headSha
                return $result
            }
            $oldHead = $null
            $open = @()
            if ($StableBranch) {
                $oldHead = Get-RepositoryBranchHead -Repository $Repository -Branch $branch
                $owner = $Repository.Split('/')[0]
                $headFilter = [uri]::EscapeDataString("${owner}:$branch")
                $open = @(Invoke-RepositoryGitHubApi -Endpoint "repos/$Repository/pulls?state=open&head=$headFilter&per_page=100")
            }
            if ($open.Count -gt 1 -or ($open.Count -eq 1 -and -not $oldHead)) {
                throw [System.InvalidOperationException]::new('The candidate branch or open pull request state is ambiguous.')
            }
            $context.HeadSha = $oldHead
            $context.PullRequest = $null
            if ($open.Count -eq 1) {
                $context.PullRequest = Invoke-RepositoryGitHubApi -Endpoint "repos/$Repository/pulls/$($open[0].number)"
                Assert-RepositorySyncPullRequest -Context $context -PullRequest $context.PullRequest
            }
            $reuseHead = $false
            if ($oldHead) {
                $tip = Invoke-RepositoryGitHubApi -Endpoint "repos/$Repository/commits/$oldHead"
                Assert-RepositorySyncActor -Actor $tip.author -ExpectedActor $ExpectedActor
                Assert-RepositorySyncActor -Actor $tip.committer -ExpectedActor $ExpectedActor
                $comparison = Get-RepositorySyncComparison -Context $context -HeadSha $oldHead
                $context.Phase = 'Existing'
                if ($ValidateChange) { & $ValidateChange $context }
                $reuseHead = $tip.commit.tree.sha -ceq $context.TreeSha -and $comparison.merge_base_commit.sha -ceq $baseSha
            }
            if (-not $reuseHead) {
                $null = Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('checkout', '--quiet', '-b', $branch)
                if ($oldHead) {
                    $null = Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('fetch', '--quiet', '--no-tags', 'origin', "refs/heads/$branch")
                    $headSha = Invoke-RepositoryGit -WorkingDirectory $root -Arguments ($identity + @('commit-tree', $context.TreeSha, '-p', $baseSha, '-p', $oldHead, '-m', $message))
                    $null = Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('update-ref', "refs/heads/$branch", $headSha, $baseSha)
                } else {
                    $null = Invoke-RepositoryGit -WorkingDirectory $root -Arguments ($identity + @('commit', '--quiet', '-m', $message))
                    $headSha = Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('rev-parse', 'HEAD')
                }
                if ($headSha -cnotmatch '^[0-9a-f]{40}$' -or
                    (($VerifyCandidate -or $ExpectedBaseSha) -and (
                        (Get-RepositoryBranchHead -Repository $Repository -Branch $DefaultBranch) -cne $baseSha -or
                        ($VerifyCandidate -and (Get-RepositoryBranchHead -Repository $Repository -Branch $branch) -cne $oldHead)))) {
                    throw [System.InvalidOperationException]::new('The synchronization base or candidate moved before publishing.')
                }
                $null = Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('push', '--quiet', '--set-upstream', 'origin', $branch)
                $context.HeadSha = $headSha
            }
            if (-not $context.PullRequest) {
                $bodyFile = Join-Path $parent 'pr-body.md'
                [System.IO.File]::WriteAllText($bodyFile, $Body.Replace("`r`n", "`n"), [System.Text.UTF8Encoding]::new($false))
                $create = @(
                    'pr', 'create', "--repo=$Repository", "--base=$DefaultBranch", "--head=$branch",
                    '--title', $Title, '--body-file', $bodyFile
                )
                if ($VerifyCandidate) { $create += '--no-maintainer-edit' }
                $prUrl = Invoke-RepositoryGitHub -Arguments $create
                if ($prUrl -cnotmatch "^https://github.com/$([regex]::Escape($Repository))/pull/[0-9]+$") {
                    throw [System.IO.InvalidDataException]::new('GitHub did not return the expected candidate URL.')
                }
                $number = [int]($prUrl.Split('/')[-1])
                $context.PullRequest = [pscustomobject]@{ html_url = $prUrl; number = $number }
                if ($VerifyCandidate) {
                    $context.PullRequest = Invoke-RepositoryGitHubApi -Endpoint "repos/$Repository/pulls/$number"
                }
            }
            $result.PullRequestUrl = $context.PullRequest.html_url
            $result.HeadSha = $context.HeadSha
            if ($VerifyCandidate) { Assert-RepositorySyncCandidate -Context $context }
            if ($ReviewOnly) { $result.Status = 'ReviewRequired'; return $result }
            if ($VerifyCandidate -and -not $repo.allow_squash_merge) { throw [System.InvalidOperationException]::new('Squash merging is unavailable on the synchronization target.') }
            if ($VerifyCandidate -and $AutoMerge -and -not $repo.allow_auto_merge) {
                throw [System.InvalidOperationException]::new('Auto-merge is unavailable on the synchronization target.')
            }
            if ($ExpectedBaseSha -and
                (Get-RepositoryBranchHead -Repository $Repository -Branch $DefaultBranch) -cne $baseSha) {
                throw [System.InvalidOperationException]::new('The target branch moved before the validated candidate could be merged.')
            }
            if ($AutoMerge -and $context.PullRequest.auto_merge) {
                $context.RequireAutoMerge = $true
                Assert-RepositorySyncPullRequest -Context $context -PullRequest $context.PullRequest
                $result.Status = 'AutoMergeQueued'
                return $result
            }
            $merge = @(
                'pr', 'merge', $result.PullRequestUrl, "--repo=$Repository", '--squash',
                '--match-head-commit', $context.HeadSha, '--subject', $Title, '--body='
            )
            if ($AutoMerge) { $merge += '--auto' } else { $merge += '--admin' }
            if (-not $KeepBranch) { $merge += '--delete-branch' }
            $retries = if ($ExpectedActor) { 0 } else { 5 }
            $null = Invoke-RepositoryGitHub -Arguments $merge -MaxRetries $retries
            if ($AutoMerge) {
                $autoMergeResult = Invoke-RepositoryGitHubApi -Endpoint "repos/$Repository/pulls/$($context.PullRequest.number)"
                if (-not $autoMergeResult.merged) {
                    $context.RequireAutoMerge = $true
                    Assert-RepositorySyncPullRequest -Context $context -PullRequest $autoMergeResult
                    $result.Status = 'AutoMergeQueued'
                    return $result
                }
            }
            if ($VerifyCandidate) {
                $merged = if ($AutoMerge) {
                    $autoMergeResult
                }
                else {
                    Invoke-RepositoryGitHubApi -Endpoint "repos/$Repository/pulls/$($context.PullRequest.number)"
                }
                Assert-RepositorySyncPullRequest -Context $context -PullRequest $merged -Merged
                Assert-RepositorySyncActor -Actor $merged.merged_by -ExpectedActor $ExpectedActor
                $commit = Invoke-RepositoryGitHubApi -Endpoint "repos/$Repository/commits/$($merged.merge_commit_sha)"
                if (@($commit.parents).Count -ne 1 -or $commit.parents[0].sha -cne $baseSha -or $commit.commit.tree.sha -cne $context.TreeSha) {
                    throw [System.InvalidOperationException]::new('The merged base or tree differs from the verified synchronization candidate.')
                }
                $mainSha = Get-RepositoryBranchHead -Repository $Repository -Branch $DefaultBranch
                $ancestry = Invoke-RepositoryGitHubApi -Endpoint "repos/$Repository/compare/$($merged.merge_commit_sha)...$mainSha"
                if ($ancestry.merge_base_commit.sha -cne $merged.merge_commit_sha -or $ancestry.status -notin @('ahead', 'identical')) {
                    throw [System.InvalidOperationException]::new('The verified synchronization merge is not on the target branch.')
                }
                $context.HeadSha = $mainSha
                $context.Phase = 'Merged'
                if ($ValidateChange) { & $ValidateChange $context }
            }
            $result.Status = 'Merged'
            return $result
        } finally { Pop-Location }
    } finally {
        if (Test-Path -LiteralPath $parent) {
            try {
                Remove-Item -LiteralPath $parent -Recurse -Force -ErrorAction Stop
            } catch {
                Write-Warning "Failed to clean up $parent : $($_.Exception.Message)"
            }
        }
    }
}
