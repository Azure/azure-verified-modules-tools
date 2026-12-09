#Requires -Version 7.4

function New-AvmIssueTriageReleaseBudget {
    <#
    .SYNOPSIS
        Create the shared request count and time budget for the release lookup.
    .PARAMETER OutputDirectory
        Directory that receives release-status.json.
    .PARAMETER ReleaseConfiguration
        The configuration's release section with requestLimit, deadlineSeconds, and requestTimeoutSeconds.
    .EXAMPLE
        New-AvmIssueTriageReleaseBudget -OutputDirectory /tmp/gh-aw/agent -ReleaseConfiguration $configuration['release']
    .OUTPUTS
        Hashtable with the budget, the release status path, and the lookup state.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Constructs an in-memory object; no state is changed.')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)] [string] $OutputDirectory,
        [Parameter(Mandatory)] [hashtable] $ReleaseConfiguration
    )

    return @{
        Path            = Join-Path -Path $OutputDirectory -ChildPath 'release-status.json'
        Numbers         = [long[]]@()
        HasRelease      = $null
        LatestTag       = ''
        RequestCount    = 0
        RequestLimit    = [int]$ReleaseConfiguration['requestLimit']
        Deadline        = [Diagnostics.Stopwatch]::StartNew()
        DeadlineSeconds = [int]$ReleaseConfiguration['deadlineSeconds']
        TimeoutSeconds  = [int]$ReleaseConfiguration['requestTimeoutSeconds']
        Exhausted       = $false
    }
}

function Write-AvmIssueTriageUnknownReleaseStatus {
    <#
    .SYNOPSIS
        Write release-status.json with every candidate PR marked unknown for one reason.
    .DESCRIPTION
        An exhausted budget overrides Reason with request_budget_exhausted.
    .PARAMETER State
        Release lookup state from New-AvmIssueTriageReleaseBudget.
    .PARAMETER Reason
        Reason recorded for the file and for every PR.
    .PARAMETER Loaded
        Whether the release listing itself loaded.
    .EXAMPLE
        Write-AvmIssueTriageUnknownReleaseStatus -State $state -Reason 'module_unresolved'
    .OUTPUTS
        None. Writes release-status.json.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)] [hashtable] $State,
        [Parameter(Mandatory)] [string] $Reason,
        [bool] $Loaded = $false
    )

    if (-not $PSCmdlet.ShouldProcess($State.Path, 'Write unknown release status')) { return }
    if ($State.Exhausted) { $Reason = 'request_budget_exhausted' }
    $prs = [Collections.Generic.List[object]]::new()
    foreach ($number in $State.Numbers) {
        $prs.Add([ordered]@{ number = $number; status = 'unknown'; reason = $Reason; release_tag = $null })
    }
    Write-AvmIssueTriageJsonFile -Path $State.Path -InputObject ([ordered]@{
            version             = 1
            loaded              = $Loaded
            has_release         = $State.HasRelease
            latest_tag          = if ($State.LatestTag) { $State.LatestTag } else { $null }
            latest_published_at = $null
            reason              = $Reason
            prs                 = $prs
        })
    Write-Host "Release evidence: $Reason"
}

function Invoke-AvmIssueTriageBudgetedGitHubCli {
    <#
    .SYNOPSIS
        Run one gh API read within the release lookup's request count and time budget.
    .DESCRIPTION
        Throws when the budget is exhausted and marks the state, so callers report unknown
        evidence rather than a negative result.
    .PARAMETER State
        Release lookup state from New-AvmIssueTriageReleaseBudget.
    .PARAMETER ArgumentList
        Arguments passed verbatim to gh.
    .EXAMPLE
        Invoke-AvmIssueTriageBudgetedGitHubCli -State $state -ArgumentList @('api', 'repos/Azure/bicep-registry-modules/pulls/7600')
    .OUTPUTS
        Parsed JSON from Invoke-AvmIssueTriageGitHubCli.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary], [System.Collections.Generic.List[object]], [object[]])]
    param(
        [Parameter(Mandatory)] [hashtable] $State,
        [Parameter(Mandatory)] [string[]] $ArgumentList
    )

    if ($State.RequestCount -ge $State.RequestLimit -or $State.Deadline.Elapsed.TotalSeconds -ge $State.DeadlineSeconds) {
        $State.Exhausted = $true
        throw [TimeoutException]::new('The release lookup request budget is exhausted.')
    }
    $State.RequestCount++
    return , (Invoke-AvmIssueTriageGitHubCli -ArgumentList $ArgumentList -TimeoutSec $State.TimeoutSeconds)
}

function Resolve-AvmIssueTriageCommitSha {
    <#
    .SYNOPSIS
        Resolve a Git reference to its 40-character commit SHA within the release budget.
    .DESCRIPTION
        Throws when GitHub does not return a valid SHA.
    .PARAMETER State
        Release lookup state from New-AvmIssueTriageReleaseBudget.
    .PARAMETER Repository
        Repository that holds the reference, in owner/name form.
    .PARAMETER Reference
        Reference to resolve, such as refs/heads/main.
    .EXAMPLE
        Resolve-AvmIssueTriageCommitSha -State $state -Repository Azure/bicep-registry-modules -Reference 'refs/heads/main'
    .OUTPUTS
        String with the commit SHA.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [hashtable] $State,
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [string] $Reference
    )

    $commit = Invoke-AvmIssueTriageBudgetedGitHubCli -State $State -ArgumentList @(
        'api', "repos/$Repository/commits/$([Uri]::EscapeDataString($Reference))")
    $sha = Get-AvmIssueTriageJsonProperty -InputObject $commit -Path 'sha'
    if ($sha -is [string] -and $sha -cmatch '^[0-9a-f]{40}$') { return $sha }
    throw [IO.InvalidDataException]::new("GitHub returned no commit SHA for $Reference.")
}

function Get-AvmIssueTriageCommitRelation {
    <#
    .SYNOPSIS
        Return the verified ancestry status between two commits: identical, ahead, behind, or diverged.
    .DESCRIPTION
        Uses only the comparison summary. The commit list can be truncated, and commit-message
        references are not proof of membership.
    .PARAMETER State
        Release lookup state from New-AvmIssueTriageReleaseBudget.
    .PARAMETER Repository
        Repository that holds both commits, in owner/name form.
    .PARAMETER Base
        Base commit SHA.
    .PARAMETER Head
        Head commit SHA.
    .EXAMPLE
        Get-AvmIssueTriageCommitRelation -State $state -Repository Azure/bicep-registry-modules -Base $mergeSha -Head $defaultSha
    .OUTPUTS
        String: identical, ahead, behind, or diverged.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [hashtable] $State,
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [string] $Base,
        [Parameter(Mandatory)] [string] $Head
    )

    $comparison = Invoke-AvmIssueTriageBudgetedGitHubCli -State $State -ArgumentList @('api', "repos/$Repository/compare/$Base...$Head`?per_page=1")
    $baseSha = Get-AvmIssueTriageJsonProperty -InputObject $comparison -Path 'base_commit', 'sha'
    $mergeBase = Get-AvmIssueTriageJsonProperty -InputObject $comparison -Path 'merge_base_commit', 'sha'
    $ahead = Get-AvmIssueTriageJsonProperty -InputObject $comparison -Path 'ahead_by'
    $behind = Get-AvmIssueTriageJsonProperty -InputObject $comparison -Path 'behind_by'
    $status = Get-AvmIssueTriageJsonProperty -InputObject $comparison -Path 'status'
    $isCount = { param($Value) $Value -is [long] -and $Value -ge 0 }
    $valid = $baseSha -ceq $Base -and $mergeBase -is [string] -and $mergeBase -cmatch '^[0-9a-f]{40}$' -and (& $isCount $ahead) -and (& $isCount $behind) -and (
        ($status -ceq 'identical' -and $Base -ceq $Head -and $mergeBase -ceq $Base -and $ahead -eq 0 -and $behind -eq 0) -or
        ($status -ceq 'ahead' -and $Base -cne $Head -and $mergeBase -ceq $Base -and $ahead -gt 0 -and $behind -eq 0) -or
        ($status -ceq 'behind' -and $Base -cne $Head -and $mergeBase -ceq $Head -and $ahead -eq 0 -and $behind -gt 0) -or
        ($status -ceq 'diverged' -and $Base -cne $Head -and $mergeBase -cne $Base -and $mergeBase -cne $Head -and $ahead -gt 0 -and $behind -gt 0))
    if (-not $valid) { throw [IO.InvalidDataException]::new("GitHub returned an inconsistent comparison for $Base...$Head.") }
    return $status
}

function Get-AvmIssueTriageModuleReleaseTag {
    <#
    .SYNOPSIS
        List a module's exact `<module>/<x.y.z>` tags, newest version first.
    .DESCRIPTION
        Throws when the listing is empty or malformed, so a failed lookup never reads as no releases.
    .PARAMETER State
        Release lookup state from New-AvmIssueTriageReleaseBudget.
    .PARAMETER Repository
        Repository that holds the tags, in owner/name form.
    .PARAMETER ModulePath
        Module path that prefixes the tags.
    .EXAMPLE
        Get-AvmIssueTriageModuleReleaseTag -State $state -Repository Azure/bicep-registry-modules -ModulePath 'avm/res/storage/storage-account'
    .OUTPUTS
        String array of full tag names.
    #>
    [CmdletBinding()]
    [OutputType([string[]], [object[]])]
    param(
        [Parameter(Mandatory)] [hashtable] $State,
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [string] $ModulePath
    )

    $pages = Invoke-AvmIssueTriageBudgetedGitHubCli -State $State -ArgumentList @(
        'api', '--paginate', '--slurp', "repos/$Repository/git/matching-refs/tags/$ModulePath/")
    $pageList = @(Get-AvmIssueTriageJsonArrayItem -InputObject $pages)
    if ($pageList.Count -eq 0 -or @($pageList | Where-Object { $_ -isnot [Collections.Generic.List[object]] }).Count -gt 0) {
        throw [IO.InvalidDataException]::new('GitHub returned an invalid tag listing.')
    }
    $prefix = "refs/tags/$ModulePath/"
    $versions = foreach ($page in $pageList) {
        foreach ($reference in $page) {
            $name = Get-AvmIssueTriageJsonProperty -InputObject $reference -Path 'ref'
            if ($name -is [string] -and $name.StartsWith($prefix, [StringComparison]::Ordinal)) {
                $version = $name.Substring($prefix.Length)
                if ($version -cmatch '^[0-9]+\.[0-9]+\.[0-9]+$') { $version }
            }
        }
    }
    $unique = Get-AvmIssueTriageSortedUniqueString -InputObject @($versions)
    $sorted = Get-AvmIssueTriageStableSortedItem -InputObject $unique -Comparison {
        param($a, $b)
        $left = $a.Split('.') | ForEach-Object { [Numerics.BigInteger]::Parse($_) }
        $right = $b.Split('.') | ForEach-Object { [Numerics.BigInteger]::Parse($_) }
        for ($index = 0; $index -lt 3; $index++) {
            $difference = $left[$index].CompareTo($right[$index])
            if ($difference -ne 0) { return $difference }
        }
        return 0
    }
    [Array]::Reverse($sorted)
    return , [string[]]@($sorted | ForEach-Object { "$ModulePath/$_" })
}

function Get-AvmIssueTriagePullRequestReleaseStatus {
    <#
    .SYNOPSIS
        Decide whether one PR's merge commit shipped in a published module tag.
    .DESCRIPTION
        Reports unknown whenever metadata, default-branch membership, or a tag comparison cannot be proven.
    .PARAMETER State
        Release lookup state from New-AvmIssueTriageReleaseBudget.
    .PARAMETER Repository
        Repository that owns the PR, in owner/name form.
    .PARAMETER DefaultBranch
        Branch the PR must target.
    .PARAMETER DefaultSha
        Current commit SHA of the default branch.
    .PARAMETER Number
        PR number.
    .PARAMETER ReleaseTag
        Module tags, newest first.
    .PARAMETER TagCommitCache
        Cache of tag commit SHAs shared across PRs; failed lookups are cached as empty strings.
    .EXAMPLE
        Get-AvmIssueTriagePullRequestReleaseStatus -State $state -Repository Azure/bicep-registry-modules -DefaultBranch main `
            -DefaultSha $defaultSha -Number 7600 -ReleaseTag $ReleaseTag -TagCommitCache @{}
    .OUTPUTS
        Ordered dictionary with number, status, reason, and release_tag.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)] [hashtable] $State,
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [string] $DefaultBranch,
        [Parameter(Mandatory)] [string] $DefaultSha,
        [Parameter(Mandatory)] [long] $Number,
        [Parameter(Mandatory)] [string[]] $ReleaseTag,
        [Parameter(Mandatory)] [hashtable] $TagCommitCache
    )

    $result = {
        param([string] $Status, [string] $Reason, [string] $Tag)
        if ($Status -ceq 'unknown' -and $State.Exhausted) { $Reason = 'request_budget_exhausted' }
        return [ordered]@{ number = $Number; status = $Status; reason = $Reason; release_tag = if ($Tag) { $Tag } else { $null } }
    }
    if ($State.Exhausted) { return & $result 'unknown' 'request_budget_exhausted' }
    try {
        $pr = Invoke-AvmIssueTriageBudgetedGitHubCli -State $State -ArgumentList @('api', "repos/$Repository/pulls/$Number")
        if (-not ($pr -is [Collections.IDictionary] -and $pr['number'] -is [long] -and $pr['number'] -eq $Number -and
                $pr['merged'] -is [bool] -and $pr['draft'] -is [bool])) { throw [IO.InvalidDataException]::new('Invalid pull request.') }
    }
    catch { return & $result 'unknown' 'pr_metadata_unavailable' }
    if (-not ($pr['merged'] -and -not $pr['draft'])) { return & $result 'unknown' 'pr_not_merged' }
    if ((Get-AvmIssueTriageJsonProperty -InputObject $pr -Path 'base', 'repo', 'full_name') -cne $Repository -or
        (Get-AvmIssueTriageJsonProperty -InputObject $pr -Path 'base', 'ref') -cne $DefaultBranch) {
        return & $result 'unknown' 'pr_not_targeting_default_branch'
    }
    $mergeSha = $pr['merge_commit_sha']
    if ($mergeSha -isnot [string] -or $mergeSha -cnotmatch '^[0-9a-f]{40}$') { return & $result 'unknown' 'merge_commit_unavailable' }
    try { $relation = Get-AvmIssueTriageCommitRelation -State $State -Repository $Repository -Base $mergeSha -Head $DefaultSha }
    catch { $relation = '' }
    if ($relation -cne 'ahead' -and $relation -cne 'identical') { return & $result 'unknown' 'default_branch_membership_unverified' }

    $status = 'awaiting_release'
    $reason = 'all_releases_precede_merge_commit'
    foreach ($tag in $ReleaseTag) {
        if (-not $TagCommitCache.ContainsKey($tag)) {
            try { $TagCommitCache[$tag] = Resolve-AvmIssueTriageCommitSha -State $State -Repository $Repository -Reference "refs/tags/$tag" }
            catch { $TagCommitCache[$tag] = '' }
        }
        if (-not $TagCommitCache[$tag]) {
            $status = 'unknown'
            $reason = 'release_tag_unavailable'
            if ($State.Exhausted) { break }
            continue
        }
        try { $relation = Get-AvmIssueTriageCommitRelation -State $State -Repository $Repository -Base $mergeSha -Head $TagCommitCache[$tag] }
        catch {
            $status = 'unknown'
            $reason = 'release_comparison_unavailable'
            if ($State.Exhausted) { break }
            continue
        }
        if ($relation -ceq 'ahead' -or $relation -ceq 'identical') { return & $result 'released' 'release_contains_merge_commit' $tag }
        if ($relation -ceq 'diverged') {
            $status = 'unknown'
            $reason = 'release_history_diverged'
        }
    }
    return & $result $status $reason
}

function Save-AvmIssueTriageReleaseStatus {
    <#
    .SYNOPSIS
        Write release-status.json with whether each candidate PR shipped in a published module version.
    .DESCRIPTION
        Bicep modules publish one Git tag per version (`<module_path>/<x.y.z>`), so membership is
        checked against the resolved module's tags. Requests share a count and time budget.
        Any lookup that cannot be proven is reported as unknown, never as unreleased.
    .PARAMETER Repository
        Repository that owns the PRs and tags, in owner/name form.
    .PARAMETER DefaultBranch
        Repository default branch; empty when unknown.
    .PARAMETER OutputDirectory
        Directory that holds the PR evidence and receives release-status.json.
    .PARAMETER Configuration
        Issue triage configuration from Get-AvmIssueTriageConfiguration.
    .EXAMPLE
        Save-AvmIssueTriageReleaseStatus -Repository Azure/bicep-registry-modules -DefaultBranch main -OutputDirectory /tmp/gh-aw/agent -Configuration $configuration
    .OUTPUTS
        None. Writes release-status.json.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Repository,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $DefaultBranch,
        [Parameter(Mandatory)] [string] $OutputDirectory,
        [Parameter(Mandatory)] [hashtable] $Configuration
    )

    $state = New-AvmIssueTriageReleaseBudget -OutputDirectory $OutputDirectory -ReleaseConfiguration $Configuration['release']
    if (-not $PSCmdlet.ShouldProcess($state.Path, 'Write release status')) { return }
    Write-AvmIssueTriageUnknownReleaseStatus -State $state -Reason 'lookup_incomplete'
    try {
        $index = Read-AvmIssueTriageJsonFile -Path (Join-Path -Path $OutputDirectory -ChildPath 'pr-candidate-screening-index.json')
        $entries = foreach ($name in @('required_inspection', 'open_inventory_screening')) {
            $value = Get-AvmIssueTriageJsonProperty -InputObject $index -Path $name
            if ($value -isnot [Collections.Generic.List[object]]) { throw [IO.InvalidDataException]::new("Missing $name.") }
            Get-AvmIssueTriageJsonArrayItem -InputObject $value
        }
        $numbers = ConvertFrom-AvmIssueTriageJson -Json (ConvertTo-AvmIssueTriageSortedNumberJson -InputObject @($entries | ForEach-Object { Get-AvmIssueTriageJsonProperty -InputObject $_ -Path 'number' }))
        foreach ($number in $numbers) {
            if ($number -isnot [long] -or $number -le 0) { throw [IO.InvalidDataException]::new('Candidate numbers must be positive integers.') }
        }
        $state.Numbers = [long[]]@($numbers)
    }
    catch {
        Write-AvmIssueTriageUnknownReleaseStatus -State $state -Reason 'candidate_index_unavailable'
        return
    }
    $validation = Read-AvmIssueTriageJsonFile -Path (Join-Path -Path $OutputDirectory -ChildPath 'pr-evidence-validation.json')
    if ($validation -isnot [Collections.IDictionary] -or -not (Test-AvmIssueTriageJsonTrue $validation['valid'])) {
        Write-AvmIssueTriageUnknownReleaseStatus -State $state -Reason 'incomplete_pr_evidence'
        return
    }
    Write-AvmIssueTriageUnknownReleaseStatus -State $state -Reason 'lookup_incomplete'
    if (-not $DefaultBranch) {
        Write-AvmIssueTriageUnknownReleaseStatus -State $state -Reason 'default_branch_unavailable'
        return
    }
    $modulePath = Get-AvmIssueTriageResolvedModulePath -OutputDirectory $OutputDirectory
    if (-not $modulePath) {
        Write-AvmIssueTriageUnknownReleaseStatus -State $state -Reason 'module_unresolved'
        return
    }
    try { $tags = Get-AvmIssueTriageModuleReleaseTag -State $state -Repository $Repository -ModulePath $modulePath }
    catch {
        Write-AvmIssueTriageUnknownReleaseStatus -State $state -Reason 'release_list_unavailable'
        return
    }
    if ($tags.Count -eq 0) {
        $state.HasRelease = $false
        Write-AvmIssueTriageUnknownReleaseStatus -State $state -Reason 'no_published_release' -Loaded $true
        return
    }
    $state.HasRelease = $true
    $state.LatestTag = $tags[0]
    Write-AvmIssueTriageUnknownReleaseStatus -State $state -Reason 'lookup_incomplete'
    try { $defaultSha = Resolve-AvmIssueTriageCommitSha -State $state -Repository $Repository -Reference "refs/heads/$DefaultBranch" }
    catch {
        Write-AvmIssueTriageUnknownReleaseStatus -State $state -Reason 'default_branch_unavailable'
        return
    }
    $tagCommits = @{}
    $prs = [Collections.Generic.List[object]]::new()
    foreach ($number in $state.Numbers) {
        $prs.Add((Get-AvmIssueTriagePullRequestReleaseStatus -State $state -Repository $Repository -DefaultBranch $DefaultBranch `
                    -DefaultSha $defaultSha -Number $number -ReleaseTag $tags -TagCommitCache $tagCommits))
    }
    Write-AvmIssueTriageJsonFile -Path $state.Path -InputObject ([ordered]@{
            version = 1; loaded = $true; has_release = $true; latest_tag = $state.LatestTag
            latest_published_at = $null; reason = $null; prs = $prs
        })
}
