#Requires -Version 7.4

$script:AvmTriagePullRequestScanQuery = @'
query($owner: String!, $repo: String!, $endCursor: String) {
  repository(owner: $owner, name: $repo) {
    pullRequests(first: 50, after: $endCursor, states: [OPEN, CLOSED, MERGED], orderBy: {field: UPDATED_AT, direction: DESC}) {
      pageInfo { hasNextPage endCursor }
      nodes {
        number
        title
        url
        state
        isDraft
        merged
        body
        updatedAt
        commits(first: 100) {
          pageInfo { hasNextPage endCursor }
          nodes { commit { oid message } }
        }
      }
    }
  }
}
'@

$script:AvmTriagePullRequestCommitQuery = @'
query($owner: String!, $repo: String!, $number: Int!, $endCursor: String) {
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $number) {
      number
      title
      url
      state
      isDraft
      merged
      body
      commits(first: 100, after: $endCursor) {
        pageInfo { hasNextPage endCursor }
        nodes { commit { oid message } }
      }
    }
  }
}
'@

$script:AvmTriageOpenPullRequestQuery = @'
query($owner: String!, $repo: String!, $endCursor: String) {
  repository(owner: $owner, name: $repo) {
    pullRequests(first: 50, after: $endCursor, states: [OPEN], orderBy: {field: UPDATED_AT, direction: DESC}) {
      pageInfo { hasNextPage endCursor }
      nodes {
        number
        title
        url
        state
        isDraft
        merged
        body
        files(first: 100) {
          pageInfo { hasNextPage }
          nodes { path }
        }
      }
    }
  }
}
'@

$script:AvmTriageMergedPullRequestQuery = @'
query($owner: String!, $repo: String!, $since: GitTimestamp!, $path: String) {
  repository(owner: $owner, name: $repo) {
    defaultBranchRef {
      name
      target {
        ... on Commit {
          history(first: 50, since: $since, path: $path) {
            nodes {
              associatedPullRequests(first: 5) {
                nodes {
                  number
                  title
                  url
                  state
                  isDraft
                  merged
                  mergedAt
                  baseRefName
                  body
                  files(first: 100) {
                    pageInfo { hasNextPage }
                    nodes { path }
                  }
                }
              }
            }
          }
        }
      }
    }
  }
}
'@

$script:AvmTriageRequiredSources = @(
    'timeline_cross_reference', 'issue_number_search_title', 'issue_number_search_body',
    'issue_number_search_comment', 'commit_body_refs', 'commit_message_reference')
$script:AvmTriageExactSources = @('issue_number_search_title', 'issue_number_search_body', 'issue_number_search_comment')
$script:AvmTriageCommitSources = @('commit_body_refs', 'commit_message_reference')
$script:AvmTriageInventorySources = @('open_pr_inventory', 'merged_pr_inventory')

function Get-AvmTriageResolvedModulePath {
    <#
    .SYNOPSIS
        Read a validated top-level module path from module-scope.json, or an empty string.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [string] $OutputDirectory)

    $scope = Read-AvmTriageJsonFile -Path (Join-Path $OutputDirectory 'module-scope.json')
    if ($scope -isnot [Collections.IDictionary] -or $scope['resolved'] -isnot [bool] -or -not $scope['resolved']) { return '' }
    $path = $scope['module_path']
    if ($path -is [string] -and $path -cmatch '^avm/(res|ptn|utl)/[a-z0-9-]+/[a-z0-9-]+$') { return $path }
    return ''
}

function Test-AvmTriageRepositoryAndIssue {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyString()] [string] $Repository, [AllowEmptyString()] [string] $IssueNumber)

    return $Repository -cmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' -and $IssueNumber -cmatch '^[1-9][0-9]*$'
}

function Write-AvmTriagePullRequestFailure {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $OutputDirectory,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Repository,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $IssueNumber,
        [Parameter(Mandatory)] [string] $Message
    )

    $issue = ConvertTo-AvmTriageNumberOrString -Value $IssueNumber
    $indexPath = Join-Path $OutputDirectory 'pr-candidate-screening-index.json'
    Write-AvmTriageJsonFile -Path $indexPath -InputObject ([ordered]@{
            version = 1; issue_number = $issue; repository = $Repository; loaded = $false; complete = $false
            success = $false; errors = @($Message); candidate_count = 0; required_inspection = @(); open_inventory_screening = @()
        })
    Write-AvmTriageJsonFile -Path (Join-Path $OutputDirectory 'pr-candidate-status.json') -InputObject ([ordered]@{
            issue_number = $issue; repository = $Repository; loaded = $false; complete = $false; success = $false
            errors = @($Message); candidate_count = 0; open_inventory_count = 0; merged_inventory_count = 0
            required_inspection_count = 0; required_inspection_numbers = @()
            exact_required_inspection_count = 0; exact_required_inspection_numbers = @()
            timeline_required_inspection_count = 0; timeline_required_inspection_numbers = @()
            commit_required_inspection_count = 0; commit_required_inspection_numbers = @()
            screening_index_path = $indexPath; index_version = 1
        })
}

function ConvertTo-AvmTriagePullRequestCandidate {
    [CmdletBinding()]
    [OutputType([Collections.Specialized.OrderedDictionary])]
    param(
        [AllowNull()] [object] $Number,
        [AllowNull()] [object] $Title,
        [AllowNull()] [object] $Url,
        [AllowNull()] [object] $State,
        [AllowNull()] [object] $Draft,
        [AllowNull()] [object] $Merged,
        [AllowNull()] [object] $Body,
        [Parameter(Mandatory)] [string] $Source,
        [Parameter(Mandatory)] [string] $Detail
    )

    return [ordered]@{
        number = $Number; title = $Title; url = $Url; state = $State; draft = $Draft; merged = $Merged
        body = Get-AvmTriageAlternative -Value $Body -Fallback ''; source = $Source; detail = $Detail
    }
}

function Get-AvmTriageReferencePattern {
    <#
    .SYNOPSIS
        Build the issue-reference patterns used to match PR titles, bodies, and commits.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [string] $IssueNumber
    )

    $timeout = [TimeSpan]::FromSeconds(5)
    return @{
        Number    = [regex]::new("#$IssueNumber\b", [Text.RegularExpressions.RegexOptions]::None, $timeout)
        Qualified = [regex]::new([regex]::Escape($Repository) + "#$IssueNumber\b", [Text.RegularExpressions.RegexOptions]::None, $timeout)
        Closing   = [regex]::new("\b(refs?|fixes?|closes?|resolves?)\b\s*#$IssueNumber\b",
            [Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant', $timeout)
    }
}

function Test-AvmTriageReference {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()] [object] $Text, [Parameter(Mandatory)] [hashtable] $Pattern)

    if ($Text -isnot [string]) { throw [IO.InvalidDataException]::new('Cannot match a non-string value against an issue reference.') }
    return $Pattern.Number.IsMatch($Text) -or $Pattern.Qualified.IsMatch($Text)
}

function Get-AvmTriageCommitCandidate {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [Collections.IDictionary] $PullRequest,
        [Parameter(Mandatory)] [hashtable] $Pattern,
        [Parameter(Mandatory)] [string] $IssueNumber
    )

    foreach ($node in @(Get-AvmTriageItem -InputObject (Get-AvmTriageProperty -InputObject $PullRequest -Path 'commits', 'nodes'))) {
        $commit = Get-AvmTriageProperty -InputObject $node -Path 'commit'
        $message = Get-AvmTriageProperty -InputObject $commit -Path 'message'
        if (-not (Test-AvmTriageReference -Text $message -Pattern $Pattern)) { continue }
        $source = if ($Pattern.Closing.IsMatch($message)) { 'commit_body_refs' } else { 'commit_message_reference' }
        $candidate = ConvertTo-AvmTriagePullRequestCandidate -Number $PullRequest['number'] -Title $PullRequest['title'] -Url $PullRequest['url'] `
            -State $PullRequest['state'] -Draft $PullRequest['isDraft'] -Merged $PullRequest['merged'] -Body $PullRequest['body'] `
            -Source $source -Detail "Commit message references #$IssueNumber"
        $candidate['sha'] = Get-AvmTriageProperty -InputObject $commit -Path 'oid'
        $candidate['message'] = $message
        , $candidate
    }
}

function Add-AvmTriageTimelineCandidate {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable] $Context,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [Collections.Generic.List[object]] $Candidates
    )

    try {
        $pages = Invoke-AvmTriageGitHub -ArgumentList @(
            'api', '--paginate', '--slurp', "repos/$($Context.Repository)/issues/$($Context.IssueNumber)/timeline?per_page=100")
    }
    catch {
        Add-AvmTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message "timeline: gh api fetch failed for issue #$($Context.IssueNumber)"
        return
    }
    try {
        $found = [Collections.Generic.List[object]]::new()
        $repositoryUrl = "https://api.github.com/repos/$($Context.Repository)"
        foreach ($entry in @(Get-AvmTriagePageItem -Pages $pages)) {
            if ((Get-AvmTriageProperty -InputObject $entry -Path 'event') -cne 'cross-referenced') { continue }
            $source = Get-AvmTriageProperty -InputObject $entry -Path 'source'
            $issue = if ($source -is [Collections.IDictionary]) { Get-AvmTriageProperty -InputObject $source -Path 'issue' } else { $null }
            if (-not (Test-AvmTriageTruthy -Value $issue)) { continue }
            if ((Get-AvmTriageProperty -InputObject $issue -Path 'repository_url') -cne $repositoryUrl) { continue }
            if ($null -eq (Get-AvmTriageProperty -InputObject $issue -Path 'pull_request')) { continue }
            $found.Add((ConvertTo-AvmTriagePullRequestCandidate -Number $issue['number'] -Title $issue['title'] -Url $issue['html_url'] `
                        -State (ConvertTo-AvmTriageAsciiCase -Upper -Text ([string](Get-AvmTriageAlternative -Value (Get-AvmTriageProperty -InputObject $issue -Path 'state') -Fallback 'unknown'))) `
                        -Draft (Get-AvmTriageAlternative -Value (Get-AvmTriageProperty -InputObject $issue -Path 'draft') -Fallback $false) `
                        -Merged ($null -ne (Get-AvmTriageProperty -InputObject $issue -Path 'pull_request', 'merged_at')) `
                        -Body (Get-AvmTriageProperty -InputObject $issue -Path 'body') -Source 'timeline_cross_reference' `
                        -Detail 'Timeline cross-reference on the issue (includes non-closing mentions)'))
        }
        $Candidates.AddRange($found)
    }
    catch {
        Add-AvmTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message "timeline: jq processing failed for issue #$($Context.IssueNumber)"
    }
}

function Add-AvmTriageReferenceScanCandidate {
    <#
    .SYNOPSIS
        Scan PRs newest-updated first for exact references to the issue in titles, bodies, and commits.
    .DESCRIPTION
        Stops after the first page that reaches PRs last updated before the issue was created,
        then fetches the remaining commits of any scanned PR with more than 100 commits.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable] $Context,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [Collections.Generic.List[object]] $Candidates
    )

    $owner, $name = $Context.Repository.Split('/', 2)
    $number = $Context.IssueNumber
    $limits = $Context.Configuration['pullRequests']
    $pages = [Collections.Generic.List[object]]::new()
    if (-not $Context.IssueCreated) {
        Add-AvmTriageError -ErrorLog $Context.Errors -Message 'graphql pr scan: issue creation time unavailable, so the scan has no safe stopping point'
    }
    else {
        $cursor = ''
        $page = 0
        while ($true) {
            $page++
            if ($page -gt $limits['scanMaxPages']) {
                Add-AvmTriageError -ErrorLog $Context.Errors -Message "graphql pr scan: reached $($limits['scanMaxPages']) pages before PRs older than the issue - results may be partial"
                break
            }
            $arguments = @('api', 'graphql', '-f', "query=$script:AvmTriagePullRequestScanQuery", '-f', "owner=$owner", '-f', "repo=$name")
            if ($cursor) { $arguments += @('-f', "endCursor=$cursor") }
            try { $response = Invoke-AvmTriageGitHub -ArgumentList $arguments }
            catch {
                Add-AvmTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message "graphql pr scan: page $page fetch failed for repo $($Context.Repository)"
                break
            }
            $pages.Add($response)
            $connection = Get-AvmTriageProperty -InputObject $response -Path 'data', 'repository', 'pullRequests'
            $hasNext = Get-AvmTriageProperty -InputObject $connection -Path 'pageInfo', 'hasNextPage'
            $cursor = [string](Get-AvmTriageAlternative -Value (Get-AvmTriageProperty -InputObject $connection -Path 'pageInfo', 'endCursor') -Fallback '')
            $updated = Get-AvmTriageSortedString -InputObject @(Get-AvmTriageItem -InputObject (Get-AvmTriageProperty -InputObject $connection -Path 'nodes') |
                    ForEach-Object { Get-AvmTriageProperty -InputObject $_ -Path 'updatedAt' })
            if ($hasNext -isnot [bool] -or -not $hasNext -or -not $cursor) { break }
            if ($updated.Count -gt 0 -and [string]::CompareOrdinal($updated[0], $Context.IssueCreated) -lt 0) { break }
        }
    }
    if ($pages.Count -eq 0) { return }

    $pattern = Get-AvmTriageReferencePattern -Repository $Context.Repository -IssueNumber $number
    $pullRequests = @(foreach ($response in $pages) {
            Get-AvmTriageItem -InputObject (Get-AvmTriageProperty -InputObject $response -Path 'data', 'repository', 'pullRequests', 'nodes')
        })
    try {
        $found = [Collections.Generic.List[object]]::new()
        foreach ($pr in $pullRequests) {
            foreach ($field in @('title', 'body')) {
                $text = [string](Get-AvmTriageAlternative -Value $pr[$field] -Fallback '')
                if (Test-AvmTriageReference -Text $text -Pattern $pattern) {
                    $found.Add((ConvertTo-AvmTriagePullRequestCandidate -Number $pr['number'] -Title $pr['title'] -Url $pr['url'] -State $pr['state'] `
                                -Draft $pr['isDraft'] -Merged $pr['merged'] -Body $pr['body'] -Source "issue_number_search_$field" `
                                -Detail "PR $field contains #$number or a repo-qualified reference"))
                }
            }
            foreach ($candidate in @(Get-AvmTriageCommitCandidate -PullRequest $pr -Pattern $pattern -IssueNumber $number)) { $found.Add($candidate) }
        }
        $Candidates.AddRange($found)
    }
    catch {
        Add-AvmTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message "graphql pr scan: jq processing failed for issue #$number"
    }

    $truncated = [Collections.Generic.SortedDictionary[long, string]]::new()
    try {
        foreach ($pr in $pullRequests) {
            $info = Get-AvmTriageProperty -InputObject $pr -Path 'commits', 'pageInfo'
            if ((Get-AvmTriageProperty -InputObject $info -Path 'hasNextPage') -isnot [bool] -or -not $info['hasNextPage']) { continue }
            if (-not $truncated.ContainsKey([long]$pr['number'])) {
                $truncated[[long]$pr['number']] = [string](Get-AvmTriageAlternative -Value $info['endCursor'] -Fallback '')
            }
        }
    }
    catch {
        Add-AvmTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message 'graphql pr scan: jq commit-pagination check failed'
    }
    $maxPages = [int]$limits['commitPagesPerPullRequest']
    foreach ($long in $truncated.GetEnumerator()) {
        $cursor = $long.Value
        if (-not $cursor) {
            Add-AvmTriageError -ErrorLog $Context.Errors -Message "graphql pr scan: PR #$($long.Key) has more than 100 commits but no continuation cursor; commit-reference evidence is incomplete"
            continue
        }
        $commitPages = 0
        while ($cursor) {
            $commitPages++
            if ($commitPages -gt $maxPages) {
                Add-AvmTriageError -ErrorLog $Context.Errors -Message "graphql pr scan: PR #$($long.Key) has more than $(100 * ($maxPages + 1)) commits; commit-reference evidence is incomplete"
                break
            }
            try {
                $response = Invoke-AvmTriageGitHub -ArgumentList @(
                    'api', 'graphql', '-f', "query=$script:AvmTriagePullRequestCommitQuery", '-f', "owner=$owner", '-f', "repo=$name",
                    '-F', "number=$($long.Key)", '-f', "endCursor=$cursor")
            }
            catch {
                Add-AvmTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message "graphql pr scan: commit page $commitPages fetch failed for PR #$($long.Key); commit-reference evidence is incomplete"
                break
            }
            $pr = Get-AvmTriageProperty -InputObject $response -Path 'data', 'repository', 'pullRequest'
            try {
                if ($pr -is [Collections.IDictionary]) {
                    $Candidates.AddRange([object[]]@(Get-AvmTriageCommitCandidate -PullRequest $pr -Pattern $pattern -IssueNumber $number))
                }
            }
            catch {
                Add-AvmTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message "graphql pr scan: jq commit processing failed for PR #$($long.Key)"
            }
            $info = Get-AvmTriageProperty -InputObject $pr -Path 'commits', 'pageInfo'
            $cursor = if ((Get-AvmTriageProperty -InputObject $info -Path 'hasNextPage') -eq $true) {
                [string](Get-AvmTriageAlternative -Value $info['endCursor'] -Fallback '')
            }
            else { '' }
        }
    }
}

function Add-AvmTriageOpenInventoryCandidate {
    <#
    .SYNOPSIS
        Add open PRs that change, name, or cannot be ruled out for the module; every open PR when unscoped.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable] $Context,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [Collections.Generic.List[object]] $Candidates
    )

    $owner, $name = $Context.Repository.Split('/', 2)
    $module = $Context.ModulePath
    try {
        $pages = Invoke-AvmTriageGitHub -ArgumentList @(
            'api', 'graphql', '--paginate', '--slurp', '-f', "query=$script:AvmTriageOpenPullRequestQuery", '-f', "owner=$owner", '-f', "repo=$name")
    }
    catch {
        Add-AvmTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message "open pr inventory: gh api graphql fetch failed for repo $($Context.Repository)"
        return
    }
    $pullRequests = @(foreach ($response in @(Get-AvmTriageItem -InputObject $pages)) {
            Get-AvmTriageItem -InputObject (Get-AvmTriageProperty -InputObject $response -Path 'data', 'repository', 'pullRequests', 'nodes')
        })
    $Context.OpenPullRequestTotal = [long]$pullRequests.Count
    try {
        $found = [Collections.Generic.List[object]]::new()
        foreach ($pr in $pullRequests) {
            $files = [Collections.Generic.List[object]]::new()
            foreach ($node in @(Get-AvmTriageItem -InputObject (Get-AvmTriageProperty -InputObject $pr -Path 'files', 'nodes'))) {
                $files.Add((Get-AvmTriageProperty -InputObject $node -Path 'path'))
            }
            $truncated = Get-AvmTriageAlternative -Value (Get-AvmTriageProperty -InputObject $pr -Path 'files', 'pageInfo', 'hasNextPage') -Fallback $false
            $touches = $module -ne '' -and @($files | Where-Object { ([string]$_).StartsWith("$module/", [StringComparison]::Ordinal) }).Count -gt 0
            $text = [string](Get-AvmTriageAlternative -Value $pr['title'] -Fallback '') + ' ' + [string](Get-AvmTriageAlternative -Value $pr['body'] -Fallback '')
            $mentions = $module -ne '' -and $text.Contains($module, [StringComparison]::Ordinal)
            if (-not ($module -eq '' -or $touches -or $mentions -or (Test-AvmTriageTruthy -Value $truncated))) { continue }
            $detail = if ($module -eq '') { 'Current open PR; module scope unresolved, so every open PR is screened' }
            elseif ($touches) { "Current open PR that changes files under $module" }
            elseif ($mentions) { "Current open PR whose title or body names $module" }
            else { 'Current open PR with more than 100 changed files; this module cannot be ruled out' }
            $candidate = ConvertTo-AvmTriagePullRequestCandidate -Number $pr['number'] -Title $pr['title'] -Url $pr['url'] -State $pr['state'] `
                -Draft $pr['isDraft'] -Merged $pr['merged'] -Body $pr['body'] -Source 'open_pr_inventory' -Detail $detail
            $candidate['file_names'] = $files
            $candidate['files_truncated'] = $truncated
            $candidate['touches_module'] = $touches
            $found.Add($candidate)
        }
        $Candidates.AddRange($found)
    }
    catch {
        Add-AvmTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message 'open pr inventory: jq processing failed'
    }
    $last = @(Get-AvmTriageItem -InputObject $pages) | Select-Object -Last 1
    if ((Get-AvmTriageProperty -InputObject $last -Path 'data', 'repository', 'pullRequests', 'pageInfo', 'hasNextPage') -eq $true) {
        Add-AvmTriageError -ErrorLog $Context.Errors -Message 'open pr inventory: pagination did not complete (hasNextPage still true) - results may be partial'
    }
}

function Add-AvmTriageMergedInventoryCandidate {
    <#
    .SYNOPSIS
        Add recently merged default-branch PRs that changed the module, newest merge first.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable] $Context,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [Collections.Generic.List[object]] $Candidates
    )

    $owner, $name = $Context.Repository.Split('/', 2)
    $module = $Context.ModulePath
    $limits = $Context.Configuration['pullRequests']
    $lookback = -1 * [int]$limits['mergedLookbackDays']
    $since = [DateTime]::UtcNow.AddDays($lookback).ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
    $arguments = @('api', 'graphql', '-f', "query=$script:AvmTriageMergedPullRequestQuery", '-f', "owner=$owner", '-f', "repo=$name", '-f', "since=$since")
    if ($module) { $arguments += @('-f', "path=$module") }
    try { $response = Invoke-AvmTriageGitHub -ArgumentList $arguments }
    catch {
        Add-AvmTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message "merged pr inventory: gh api graphql fetch failed for repo $($Context.Repository)"
        return
    }
    try {
        $branch = Get-AvmTriageProperty -InputObject $response -Path 'data', 'repository', 'defaultBranchRef'
        $branchName = Get-AvmTriageProperty -InputObject $branch -Path 'name'
        $merged = foreach ($commit in @(Get-AvmTriageItem -InputObject (Get-AvmTriageProperty -InputObject $branch -Path 'target', 'history', 'nodes'))) {
            foreach ($pr in @(Get-AvmTriageItem -InputObject (Get-AvmTriageProperty -InputObject $commit -Path 'associatedPullRequests', 'nodes'))) {
                if ((Get-AvmTriageProperty -InputObject $pr -Path 'merged') -eq $true -and
                    (Get-AvmTriageProperty -InputObject $pr -Path 'baseRefName') -ceq $branchName) { , $pr }
            }
        }
        $byNumber = Get-AvmTriageStableSorted -InputObject @($merged) -Comparison { param($a, $b) Compare-AvmTriageJsonScalar $a['number'] $b['number'] }
        $unique = [Collections.Generic.List[object]]::new()
        foreach ($pr in $byNumber) {
            if ($unique.Count -eq 0 -or (Compare-AvmTriageJsonScalar $unique[$unique.Count - 1]['number'] $pr['number']) -ne 0) { $unique.Add($pr) }
        }
        $ordered = Get-AvmTriageStableSorted -InputObject $unique.ToArray() -Comparison { param($a, $b) Compare-AvmTriageJsonScalar $a['mergedAt'] $b['mergedAt'] }
        [Array]::Reverse($ordered)
        $detail = if ($module -eq '') { 'Recently merged PR; screen for a fix that already shipped on the default branch' }
        else { "Merged PR that changed $module in the last $($limits['mergedLookbackDays']) days; screen for a fix that already shipped" }
        $found = [Collections.Generic.List[object]]::new()
        foreach ($pr in @($ordered | Select-Object -First ([int]$limits['mergedLimit']))) {
            $candidate = ConvertTo-AvmTriagePullRequestCandidate -Number $pr['number'] -Title $pr['title'] -Url $pr['url'] -State $pr['state'] `
                -Draft $pr['isDraft'] -Merged $pr['merged'] -Body $pr['body'] -Source 'merged_pr_inventory' -Detail $detail
            $files = [Collections.Generic.List[object]]::new()
            foreach ($node in @(Get-AvmTriageItem -InputObject (Get-AvmTriageProperty -InputObject $pr -Path 'files', 'nodes'))) {
                $files.Add((Get-AvmTriageProperty -InputObject $node -Path 'path'))
            }
            $candidate['file_names'] = $files
            $candidate['files_truncated'] = Get-AvmTriageAlternative -Value (Get-AvmTriageProperty -InputObject $pr -Path 'files', 'pageInfo', 'hasNextPage') -Fallback $false
            $candidate['touches_module'] = $module -ne ''
            $found.Add($candidate)
        }
        $Candidates.AddRange($found)
    }
    catch {
        Add-AvmTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message 'merged pr inventory: jq processing failed'
    }
}

function Add-AvmTriageCommentSearchCandidate {
    <#
    .SYNOPSIS
        Add PRs whose comments mention the issue number, using GitHub search.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable] $Context,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [Collections.Generic.List[object]] $Candidates
    )

    foreach ($variant in @("#$($Context.IssueNumber)", "$($Context.Repository)#$($Context.IssueNumber)")) {
        try {
            $pages = @(Get-AvmTriageItem -InputObject (Invoke-AvmTriageGitHub -ArgumentList @(
                        'api', '--paginate', '--slurp', '--method', 'GET', 'search/issues',
                        '-f', "q=repo:$($Context.Repository) is:pr in:comments `"$variant`"")))
        }
        catch {
            Add-AvmTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message "comment search: gh api search fetch failed for variant $variant"
            continue
        }
        try {
            $found = [Collections.Generic.List[object]]::new()
            foreach ($page in $pages) {
                foreach ($item in @(Get-AvmTriageItem -InputObject (Get-AvmTriageAlternative -Value (Get-AvmTriageProperty -InputObject $page -Path 'items') -Fallback @()))) {
                    $found.Add((ConvertTo-AvmTriagePullRequestCandidate -Number $item['number'] -Title $item['title'] -Url $item['html_url'] `
                                -State (ConvertTo-AvmTriageAsciiCase -Upper -Text ([string]$item['state'])) `
                                -Draft (Get-AvmTriageAlternative -Value (Get-AvmTriageProperty -InputObject $item -Path 'draft') -Fallback $false) `
                                -Merged ($null -ne (Get-AvmTriageProperty -InputObject $item -Path 'pull_request', 'merged_at')) `
                                -Body $item['body'] -Source 'issue_number_search_comment' -Detail 'Matched via GitHub search in a PR comment'))
                }
            }
            $Candidates.AddRange($found)
        }
        catch {
            Add-AvmTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message "comment search: jq processing failed for variant $variant"
        }
        $total = [long](@($pages | ForEach-Object { Get-AvmTriageAlternative -Value $_['total_count'] -Fallback 0 }) + 0 | Measure-Object -Maximum).Maximum
        $collected = [long](@($pages | ForEach-Object { @(Get-AvmTriageItem -InputObject $_['items']).Count }) + 0 | Measure-Object -Sum).Sum
        if ($total -gt $collected) {
            Add-AvmTriageError -ErrorLog $Context.Errors -Message "comment search: GitHub search returned $collected of $total results for $variant (1000-result cap or incomplete pagination)"
        }
    }
}

function Merge-AvmTriagePullRequestCandidate {
    <#
    .SYNOPSIS
        Merge candidates by PR number, keeping every source and its evidence, sorted by number.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [Collections.Generic.List[object]] $Candidates)

    $sorted = Get-AvmTriageStableSorted -InputObject $Candidates.ToArray() -Comparison { param($a, $b) Compare-AvmTriageJsonScalar $a['number'] $b['number'] }
    $groups = [Collections.Generic.List[object]]::new()
    foreach ($candidate in $sorted) {
        if ($groups.Count -eq 0 -or (Compare-AvmTriageJsonScalar $groups[$groups.Count - 1][0]['number'] $candidate['number']) -ne 0) {
            $groups.Add([Collections.Generic.List[object]]::new())
        }
        $groups[$groups.Count - 1].Add($candidate)
    }
    $firstText = {
        param($Group, $Name)
        foreach ($item in $Group) { if ($null -ne $item[$Name] -and $item[$Name] -ne '') { return , $item[$Name] } }
        return , $Group[0][$Name]
    }
    $merged = [Collections.Generic.List[object]]::new()
    foreach ($group in $groups) {
        $body = ''
        foreach ($item in $group) { if ($null -ne $item['body'] -and $item['body'] -ne '') { $body = $item['body']; break } }
        $evidence = [Collections.Generic.List[object]]::new()
        foreach ($item in $group) {
            $entry = [ordered]@{}
            foreach ($key in @('source', 'detail', 'sha', 'message')) {
                if ($item.Contains($key) -and $null -ne $item[$key]) { $entry[$key] = $item[$key] }
            }
            $evidence.Add($entry)
        }
        $merged.Add([ordered]@{
                number          = $group[0]['number']
                title           = & $firstText $group 'title'
                url             = & $firstText $group 'url'
                state           = & $firstText $group 'state'
                draft           = @($group | Where-Object { $_['draft'] -eq $true }).Count -gt 0
                merged          = @($group | Where-Object { $_['merged'] -eq $true }).Count -gt 0
                body_excerpt    = Select-AvmTriagePrefix -Text ([string]$body) -Count 600
                sources         = Get-AvmTriageSortedString -InputObject @($group | ForEach-Object { $_['source'] })
                file_names      = Get-AvmTriageSortedString -InputObject @($group | ForEach-Object { if ($_.Contains('file_names')) { Get-AvmTriageItem -InputObject $_['file_names'] } })
                files_truncated = @($group | Where-Object { $_.Contains('files_truncated') -and $_['files_truncated'] -eq $true }).Count -gt 0
                touches_module  = @($group | Where-Object { $_.Contains('touches_module') -and $_['touches_module'] -eq $true }).Count -gt 0
                evidence        = $evidence
            })
    }
    return , $merged
}

function Test-AvmTriageSource {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)] [Collections.IDictionary] $Candidate, [Parameter(Mandatory)] [string[]] $Names)

    foreach ($source in @($Candidate['sources'])) { if ($Names -ccontains $source) { return $true } }
    return $false
}

function ConvertTo-AvmTriageCompactPullRequest {
    <#
    .SYNOPSIS
        Build one bounded screening-index entry with lexical relevance signals.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [Collections.IDictionary] $Candidate,
        [Parameter(Mandatory)] [hashtable] $Lexicon
    )

    $config = $Lexicon.Configuration
    $module = $Lexicon.ModulePath
    $inModule = { param([string] $Name) $module -ne '' -and $Name.StartsWith("$module/", [StringComparison]::Ordinal) }
    $titleTokens = Get-AvmTriageToken -Text ([string](Get-AvmTriageAlternative -Value $Candidate['title'] -Fallback '')) -StopWordSet $config['StopWordSet']
    $bodyTokens = Get-AvmTriageToken -Text ([string](Get-AvmTriageAlternative -Value $Candidate['body_excerpt'] -Fallback '')) -StopWordSet $config['StopWordSet']
    $fileTokens = Get-AvmTriageSortedString -InputObject @(foreach ($file in @($Candidate['file_names'])) {
            if ($module -eq '' -or (& $inModule $file)) {
                $tokens = Get-AvmTriageToken -Text $file -StopWordSet $config['StopWordSet']
                $tokens
            }
        })
    $fileTokens = Get-AvmTriageDifference -Left $fileTokens -Right $Lexicon.ModuleTokens
    $titleTitle = Get-AvmTriageOverlap -Left $Lexicon.IssueTitleTokens -Right $titleTokens
    $titleBody = Get-AvmTriageOverlap -Left $Lexicon.IssueTitleTokens -Right $bodyTokens
    $bodyTitle = Get-AvmTriageOverlap -Left $Lexicon.IssueBodyTokens -Right $titleTokens
    $bodyBody = Get-AvmTriageOverlap -Left $Lexicon.IssueBodyTokens -Right $bodyTokens
    $fileMatches = Get-AvmTriageOverlap -Left (Get-AvmTriageSortedString -InputObject ($Lexicon.IssueTitleTokens + $Lexicon.IssueBodyTokens)) -Right $fileTokens
    $titleFile = Get-AvmTriageOverlap -Left $Lexicon.IssueTitleTokens -Right $fileTokens
    $titleFileDistinct = [string[]]@($titleFile | Where-Object { -not $config['UbiquitousFileTokenSet'].Contains($_) })
    $score = $titleTitle.Count * 5 + $titleBody.Count * 3 + $bodyTitle.Count * 2 + [math]::Min($bodyBody.Count, 4) +
    $fileMatches.Count * 2 + $titleFileDistinct.Count * 3
    $limits = $config['pullRequests']
    $files = @($Candidate['file_names'])
    $orderedFiles = @($files | Where-Object { & $inModule $_ }) + @($files | Where-Object { -not (& $inModule $_) })
    $first = { param([string[]] $Items) , [string[]]@($Items | Select-Object -First 10) }
    return [ordered]@{
        number               = $Candidate['number']
        title                = $Candidate['title']
        sources              = $Candidate['sources']
        url                  = $Candidate['url']
        state                = $Candidate['state']
        draft                = $Candidate['draft']
        merged               = $Candidate['merged']
        body_excerpt         = Select-AvmTriagePrefix -Text ([string](Get-AvmTriageAlternative -Value $Candidate['body_excerpt'] -Fallback '')) -Count 280
        file_names           = [string[]]@($orderedFiles | Select-Object -First 12)
        file_names_truncated = $Candidate['files_truncated'] -eq $true -or $files.Count -gt 12
        touches_module       = $Candidate['touches_module'] -eq $true
        open_inventory       = @($Candidate['sources']) -ccontains 'open_pr_inventory'
        merged_inventory     = @($Candidate['sources']) -ccontains 'merged_pr_inventory'
        lexical_relevance    = [ordered]@{
            version   = 1
            score     = [long]$score
            plausible = $score -ge $limits['plausibleScore'] -or $titleTitle.Count -ge $limits['plausibleTitleMatches'] -or
            $titleFileDistinct.Count -ge $limits['plausibleFileMatches']
            signals   = [ordered]@{
                issue_title_to_pr_title         = & $first $titleTitle
                issue_title_to_pr_body          = & $first $titleBody
                issue_body_to_pr_title          = & $first $bodyTitle
                issue_body_to_pr_body           = & $first $bodyBody
                issue_identifiers_to_file_names = & $first $fileMatches
                issue_title_to_file_names       = & $first $titleFileDistinct
            }
        }
    }
}

function Test-AvmTriagePullRequestIndexInvariant {
    <#
    .SYNOPSIS
        Check the screening index's count, uniqueness, and partition invariants.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [Collections.IDictionary] $Index,
        [Parameter(Mandatory)] [long] $ExpectedCount
    )

    $required = @($Index['required_inspection'])
    $screening = @($Index['open_inventory_screening'])
    $all = @($required) + @($screening)
    $numbers = @($all | ForEach-Object { [long]$_['number'] })
    $requiredNumbers = Get-AvmTriageSortedNumber -InputObject @($required | ForEach-Object { $_['number'] })
    return $Index['version'] -eq 1 -and $Index['candidate_count'] -eq $ExpectedCount -and
    $Index['required_inspection_count'] -eq $required.Count -and
    (@($Index['required_inspection_numbers']) -join ',') -ceq ($requiredNumbers -join ',') -and
    $numbers.Count -eq $ExpectedCount -and (Get-AvmTriageSortedNumber -InputObject $numbers).Count -eq $ExpectedCount -and
    @($all | Where-Object { $_['open_inventory'] }).Count -eq $Index['open_inventory_count'] -and
    @($all | Where-Object { $_['merged_inventory'] }).Count -eq $Index['merged_inventory_count'] -and
    @($required | Where-Object { @($_['sources'] | Where-Object { $script:AvmTriageInventorySources -cnotcontains $_ }).Count -eq 0 }).Count -eq 0 -and
    @($screening | Where-Object { @($_['sources']).Count -eq 0 -or @($_['sources'] | Where-Object { $script:AvmTriageInventorySources -cnotcontains $_ }).Count -gt 0 }).Count -eq 0 -and
    @($all | Where-Object { (Get-AvmTriageCodePointCount -Text $_['body_excerpt']) -gt 280 -or @($_['file_names']).Count -gt 12 }).Count -eq 0
}

function Save-AvmTriagePullRequestEvidence {
    <#
    .SYNOPSIS
        Prefetch PR candidates for the issue and write pr-candidate-status.json and pr-candidate-screening-index.json.
    .DESCRIPTION
        Collects timeline cross-references, exact references in PR titles, bodies, commits, and
        comments, plus open and recently merged PR inventories. Writes failure contracts first,
        records every fetch or processing failure as incomplete evidence, and never turns a
        failed lookup into an empty successful result.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Repository,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $IssueNumber,
        [Parameter(Mandatory)] [string] $OutputDirectory,
        [Parameter(Mandatory)] [hashtable] $Configuration,
        [Parameter(Mandatory)] [hashtable] $Cache
    )

    if (-not (Test-AvmTriageRepositoryAndIssue -Repository $Repository -IssueNumber $IssueNumber)) {
        Write-AvmTriagePullRequestFailure -OutputDirectory $OutputDirectory -Repository $Repository -IssueNumber $IssueNumber -Message 'invalid repository or issue number'
        return
    }
    Write-AvmTriagePullRequestFailure -OutputDirectory $OutputDirectory -Repository $Repository -IssueNumber $IssueNumber -Message 'prefetch step did not finish'

    $context = @{
        Repository = $Repository; IssueNumber = $IssueNumber; Configuration = $Configuration
        Errors = [Collections.Generic.List[string]]::new(); OpenPullRequestTotal = [long]0
        ModulePath = Get-AvmTriageResolvedModulePath -OutputDirectory $OutputDirectory; IssueCreated = ''
    }
    try { $issue = Get-AvmTriageIssue -Repository $Repository -IssueNumber $IssueNumber -Cache $Cache }
    catch {
        $issue = [ordered]@{ title = ''; body = '' }
        Add-AvmTriageError -ErrorLog $context.Errors -ErrorRecord $_ -Message "issue metadata: gh api fetch failed for issue #$IssueNumber"
    }
    $created = Get-AvmTriageProperty -InputObject $issue -Path 'created_at'
    if (Test-AvmTriageTruthy -Value $created) { $context.IssueCreated = [string]$created }

    $candidates = [Collections.Generic.List[object]]::new()
    Add-AvmTriageTimelineCandidate -Context $context -Candidates $candidates
    Add-AvmTriageReferenceScanCandidate -Context $context -Candidates $candidates
    Add-AvmTriageOpenInventoryCandidate -Context $context -Candidates $candidates
    Add-AvmTriageMergedInventoryCandidate -Context $context -Candidates $candidates
    Add-AvmTriageCommentSearchCandidate -Context $context -Candidates $candidates
    try { $merged = Merge-AvmTriagePullRequestCandidate -Candidates $candidates }
    catch {
        Add-AvmTriageError -ErrorLog $context.Errors -ErrorRecord $_ -Message 'dedupe: jq processing failed'
        $merged = [Collections.Generic.List[object]]::new()
    }

    $complete = $context.Errors.Count -eq 0
    $indexPath = Join-Path $OutputDirectory 'pr-candidate-screening-index.json'
    try {
        $lexicon = @{
            Configuration    = $Configuration
            ModulePath       = $context.ModulePath
            ModuleTokens     = Get-AvmTriageToken -Text $context.ModulePath -StopWordSet $Configuration['StopWordSet']
            IssueTitleTokens = Get-AvmTriageToken -Text ([string](Get-AvmTriageAlternative -Value $issue['title'] -Fallback '')) -StopWordSet $Configuration['StopWordSet']
            IssueBodyTokens  = Get-AvmTriageToken -StopWordSet $Configuration['StopWordSet'] -Text (Get-AvmTriageIssueProse `
                    -Text ([string](Get-AvmTriageAlternative -Value $issue['body'] -Fallback '')) -Boilerplate $Configuration['issueFormBoilerplate'])
        }
        $required = @($merged | Where-Object { Test-AvmTriageSource -Candidate $_ -Names $script:AvmTriageRequiredSources })
        $screening = @($merged | Where-Object { -not (Test-AvmTriageSource -Candidate $_ -Names $script:AvmTriageRequiredSources) })
        $errorLines = Get-AvmTriageErrorLine -ErrorLog $context.Errors
        $index = [ordered]@{
            version                     = 1
            issue_number                = [long]$IssueNumber
            repository                  = $Repository
            loaded                      = $true
            complete                    = $complete
            success                     = $complete
            errors                      = $errorLines
            candidate_count             = [long]$merged.Count
            open_inventory_count        = [long]@($merged | Where-Object { $_['sources'] -ccontains 'open_pr_inventory' }).Count
            merged_inventory_count      = [long]@($merged | Where-Object { $_['sources'] -ccontains 'merged_pr_inventory' }).Count
            required_inspection_count   = [long]$required.Count
            required_inspection_numbers = Get-AvmTriageSortedNumber -InputObject @($required | ForEach-Object { $_['number'] })
            required_inspection         = @($required | ForEach-Object { ConvertTo-AvmTriageCompactPullRequest -Candidate $_ -Lexicon $lexicon })
            open_inventory_screening    = @($screening | ForEach-Object { ConvertTo-AvmTriageCompactPullRequest -Candidate $_ -Lexicon $lexicon })
        }
    }
    catch {
        Write-Host "PR screening index generation failed: $($_.Exception.Message)"
        Write-AvmTriagePullRequestFailure -OutputDirectory $OutputDirectory -Repository $Repository -IssueNumber $IssueNumber -Message 'screening index generation failed'
        return
    }
    if (-not (Test-AvmTriagePullRequestIndexInvariant -Index $index -ExpectedCount $merged.Count)) {
        Write-AvmTriagePullRequestFailure -OutputDirectory $OutputDirectory -Repository $Repository -IssueNumber $IssueNumber -Message 'screening index invariant failed'
        return
    }

    $numbersWith = {
        param([string[]] $Names)
        Get-AvmTriageSortedNumber -InputObject @($merged | Where-Object { Test-AvmTriageSource -Candidate $_ -Names $Names } | ForEach-Object { $_['number'] })
    }
    $exact = & $numbersWith $script:AvmTriageExactSources
    $timeline = & $numbersWith @('timeline_cross_reference')
    $commit = & $numbersWith $script:AvmTriageCommitSources
    $requiredNumbers = Get-AvmTriageSortedNumber -InputObject (@($exact) + @($timeline) + @($commit))
    $status = [ordered]@{
        issue_number                         = [long]$IssueNumber
        repository                           = $Repository
        loaded                               = $true
        complete                             = $complete
        success                              = $complete
        errors                               = $errorLines
        candidate_count                      = [long]$merged.Count
        open_inventory_count                 = [long](& $numbersWith @('open_pr_inventory')).Count
        merged_inventory_count               = [long](& $numbersWith @('merged_pr_inventory')).Count
        required_inspection_count            = [long]$requiredNumbers.Count
        required_inspection_numbers          = $requiredNumbers
        exact_required_inspection_count      = [long]$exact.Count
        exact_required_inspection_numbers    = $exact
        timeline_required_inspection_count   = [long]$timeline.Count
        timeline_required_inspection_numbers = $timeline
        commit_required_inspection_count     = [long]$commit.Count
        commit_required_inspection_numbers   = $commit
        screening_index_path                 = $indexPath
        index_version                        = 1
        module_path                          = if ($context.ModulePath) { $context.ModulePath } else { $null }
        open_pr_total                        = $context.OpenPullRequestTotal
    }
    Write-AvmTriageJsonFile -Path $indexPath -InputObject $index
    Write-AvmTriageJsonFile -Path (Join-Path $OutputDirectory 'pr-candidate-status.json') -InputObject $status
    Write-Host "PR candidate prefetch: candidates=$($merged.Count), status=$(Join-Path $OutputDirectory 'pr-candidate-status.json'), index=$indexPath, complete=$($complete.ToString().ToLowerInvariant())"
}
