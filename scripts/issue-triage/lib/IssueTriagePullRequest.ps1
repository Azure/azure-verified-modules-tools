#Requires -Version 7.4

$script:AvmIssueTriagePullRequestScanQuery = @'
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

$script:AvmIssueTriagePullRequestCommitQuery = @'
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

$script:AvmIssueTriageOpenPullRequestQuery = @'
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

$script:AvmIssueTriageMergedPullRequestQuery = @'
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

$script:AvmIssueTriageRequiredSources = @(
    'timeline_cross_reference', 'issue_number_search_title', 'issue_number_search_body',
    'issue_number_search_comment', 'commit_body_refs', 'commit_message_reference')
$script:AvmIssueTriageExactSources = @('issue_number_search_title', 'issue_number_search_body', 'issue_number_search_comment')
$script:AvmIssueTriageCommitSources = @('commit_body_refs', 'commit_message_reference')
$script:AvmIssueTriageInventorySources = @('open_pr_inventory', 'merged_pr_inventory')

function Get-AvmIssueTriageResolvedModulePath {
    <#
    .SYNOPSIS
        Read a validated top-level module path from module-scope.json, or an empty string.
    .PARAMETER OutputDirectory
        Directory that holds module-scope.json.
    .EXAMPLE
        Get-AvmIssueTriageResolvedModulePath -OutputDirectory /tmp/gh-aw/agent
    .OUTPUTS
        String with the module path, or an empty string when the scope is unresolved or invalid.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [string] $OutputDirectory)

    $scope = Read-AvmIssueTriageJsonFile -Path (Join-Path -Path $OutputDirectory -ChildPath 'module-scope.json')
    if ($scope -isnot [Collections.IDictionary] -or $scope['resolved'] -isnot [bool] -or -not $scope['resolved']) { return '' }
    $path = $scope['module_path']
    if ($path -is [string] -and $path -cmatch '^avm/(res|ptn|utl)/[a-z0-9-]+/[a-z0-9-]+$') { return $path }
    return ''
}

function Test-AvmIssueTriageTarget {
    <#
    .SYNOPSIS
        Test that the repository is in owner/name form and the issue number is a positive integer.
    .PARAMETER Repository
        Repository to validate.
    .PARAMETER IssueNumber
        Issue number to validate.
    .EXAMPLE
        Test-AvmIssueTriageTarget -Repository Azure/bicep-registry-modules -IssueNumber 7593
    .OUTPUTS
        Boolean.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyString()] [string] $Repository, [AllowEmptyString()] [string] $IssueNumber)

    return $Repository -cmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' -and $IssueNumber -cmatch '^[1-9][0-9]*$'
}

function Write-AvmIssueTriagePullRequestFailureContract {
    <#
    .SYNOPSIS
        Write unloaded, incomplete PR candidate status and screening index files with one error.
    .PARAMETER OutputDirectory
        Directory that receives the PR evidence files.
    .PARAMETER Repository
        Repository recorded in the files, even when invalid.
    .PARAMETER IssueNumber
        Issue number recorded in the files, even when invalid.
    .PARAMETER Message
        Error recorded in both files.
    .EXAMPLE
        Write-AvmIssueTriagePullRequestFailureContract -OutputDirectory /tmp/gh-aw/agent -Repository Azure/bicep-registry-modules -IssueNumber 7593 -Message 'prefetch step did not finish'
    .OUTPUTS
        None. Writes pr-candidate-status.json and pr-candidate-screening-index.json.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)] [string] $OutputDirectory,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Repository,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $IssueNumber,
        [Parameter(Mandatory)] [string] $Message
    )

    if (-not $PSCmdlet.ShouldProcess($OutputDirectory, 'Write PR evidence failure contract')) { return }
    $issue = ConvertTo-AvmIssueTriageIssueNumber -Value $IssueNumber
    $indexPath = Join-Path -Path $OutputDirectory -ChildPath 'pr-candidate-screening-index.json'
    Write-AvmIssueTriageJsonFile -Path $indexPath -InputObject ([ordered]@{
            version = 1; issue_number = $issue; repository = $Repository; loaded = $false; complete = $false
            success = $false; errors = @($Message); candidate_count = 0; required_inspection = @(); open_inventory_screening = @()
        })
    Write-AvmIssueTriageJsonFile -Path (Join-Path -Path $OutputDirectory -ChildPath 'pr-candidate-status.json') -InputObject ([ordered]@{
            issue_number = $issue; repository = $Repository; loaded = $false; complete = $false; success = $false
            errors = @($Message); candidate_count = 0; open_inventory_count = 0; merged_inventory_count = 0
            required_inspection_count = 0; required_inspection_numbers = @()
            exact_required_inspection_count = 0; exact_required_inspection_numbers = @()
            timeline_required_inspection_count = 0; timeline_required_inspection_numbers = @()
            commit_required_inspection_count = 0; commit_required_inspection_numbers = @()
            screening_index_path = $indexPath; index_version = 1
        })
}

function New-AvmIssueTriagePullRequestCandidate {
    <#
    .SYNOPSIS
        Build one PR candidate record with the source that found it.
    .PARAMETER Number
        PR number.
    .PARAMETER Title
        PR title.
    .PARAMETER Url
        PR web URL.
    .PARAMETER State
        PR state in upper case, such as OPEN or MERGED.
    .PARAMETER Draft
        Whether the PR is a draft.
    .PARAMETER Merged
        Whether the PR is merged.
    .PARAMETER Body
        PR body; null or false becomes an empty string.
    .PARAMETER Source
        Evidence source name, such as timeline_cross_reference.
    .PARAMETER Detail
        Human-readable reason the source matched.
    .EXAMPLE
        New-AvmIssueTriagePullRequestCandidate -Number 7600 -Title 'fix: retention' -Url $url -State OPEN -Draft $false -Merged $false -Body '' -Source 'open_pr_inventory' -Detail 'Current open PR'
    .OUTPUTS
        OrderedDictionary with the candidate fields.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Constructs an in-memory object; no state is changed.')]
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
        body = Get-AvmIssueTriageJsonFallback -Value $Body -Fallback ''; source = $Source; detail = $Detail
    }
}

function Get-AvmIssueTriageReferencePattern {
    <#
    .SYNOPSIS
        Build the issue-reference patterns used to match PR titles, bodies, and commits.
    .DESCRIPTION
        Number matches #N, Qualified matches owner/name#N, and Closing matches refs, fixes, closes, or resolves #N.
        Each regex has a five-second match timeout.
    .PARAMETER Repository
        Repository for qualified references, in owner/name form.
    .PARAMETER IssueNumber
        Issue number to reference.
    .EXAMPLE
        Get-AvmIssueTriageReferencePattern -Repository Azure/bicep-registry-modules -IssueNumber 7593
    .OUTPUTS
        Hashtable with Number, Qualified, and Closing regex values.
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

function Test-AvmIssueTriageIssueReference {
    <#
    .SYNOPSIS
        Test whether text references the issue as #N or owner/name#N.
    .DESCRIPTION
        Throws for a non-string value, as jq test does, so the caller records a processing error.
    .PARAMETER Text
        Text to search.
    .PARAMETER Pattern
        Patterns from Get-AvmIssueTriageReferencePattern.
    .EXAMPLE
        Test-AvmIssueTriageIssueReference -Text 'Fixes #7593' -Pattern $pattern
    .OUTPUTS
        Boolean.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()] [object] $Text, [Parameter(Mandatory)] [hashtable] $Pattern)

    if ($Text -isnot [string]) { throw [IO.InvalidDataException]::new('Cannot match a non-string value against an issue reference.') }
    return $Pattern.Number.IsMatch($Text) -or $Pattern.Qualified.IsMatch($Text)
}

function Get-AvmIssueTriageCommitCandidate {
    <#
    .SYNOPSIS
        Return a candidate for each commit of a PR whose message references the issue.
    .DESCRIPTION
        A closing keyword marks the source as commit_body_refs; any other reference is commit_message_reference.
    .PARAMETER PullRequest
        GraphQL PR node with a commits connection.
    .PARAMETER Pattern
        Patterns from Get-AvmIssueTriageReferencePattern.
    .PARAMETER IssueNumber
        Issue number shown in the candidate detail.
    .EXAMPLE
        Get-AvmIssueTriageCommitCandidate -PullRequest $pr -Pattern $pattern -IssueNumber 7593
    .OUTPUTS
        OrderedDictionary candidates with sha and message, one at a time.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary], [array])]
    param(
        [Parameter(Mandatory)] [Collections.IDictionary] $PullRequest,
        [Parameter(Mandatory)] [hashtable] $Pattern,
        [Parameter(Mandatory)] [string] $IssueNumber
    )

    foreach ($node in @(Get-AvmIssueTriageJsonArrayItem -InputObject (Get-AvmIssueTriageJsonProperty -InputObject $PullRequest -Path 'commits', 'nodes'))) {
        $commit = Get-AvmIssueTriageJsonProperty -InputObject $node -Path 'commit'
        $message = Get-AvmIssueTriageJsonProperty -InputObject $commit -Path 'message'
        if (-not (Test-AvmIssueTriageIssueReference -Text $message -Pattern $Pattern)) { continue }
        $source = if ($Pattern.Closing.IsMatch($message)) { 'commit_body_refs' } else { 'commit_message_reference' }
        $candidate = New-AvmIssueTriagePullRequestCandidate -Number $PullRequest['number'] -Title $PullRequest['title'] -Url $PullRequest['url'] `
            -State $PullRequest['state'] -Draft $PullRequest['isDraft'] -Merged $PullRequest['merged'] -Body $PullRequest['body'] `
            -Source $source -Detail "Commit message references #$IssueNumber"
        $candidate['sha'] = Get-AvmIssueTriageJsonProperty -InputObject $commit -Path 'oid'
        $candidate['message'] = $message
        , $candidate
    }
}

function Add-AvmIssueTriageTimelineCandidate {
    <#
    .SYNOPSIS
        Add same-repository PRs that cross-reference the issue on its timeline.
    .DESCRIPTION
        Includes non-closing mentions. A failed fetch or processing step is recorded in the context's error log.
    .PARAMETER Context
        PR evidence context with Repository, IssueNumber, and Errors.
    .PARAMETER CandidateList
        Candidate list that receives the matches.
    .EXAMPLE
        Add-AvmIssueTriageTimelineCandidate -Context $context -CandidateList $CandidateList
    .OUTPUTS
        None. Adds to Candidates.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)] [hashtable] $Context,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [Collections.Generic.List[object]] $CandidateList
    )

    try {
        $pages = Invoke-AvmIssueTriageGitHubCli -ArgumentList @(
            'api', '--paginate', '--slurp', "repos/$($Context.Repository)/issues/$($Context.IssueNumber)/timeline?per_page=100")
    }
    catch {
        Add-AvmIssueTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message "timeline: gh api fetch failed for issue #$($Context.IssueNumber)"
        return
    }
    try {
        $found = [Collections.Generic.List[object]]::new()
        $repositoryUrl = "https://api.github.com/repos/$($Context.Repository)"
        foreach ($entry in @(Get-AvmIssueTriagePaginatedItem -PaginatedResponse $pages)) {
            if ((Get-AvmIssueTriageJsonProperty -InputObject $entry -Path 'event') -cne 'cross-referenced') { continue }
            $source = Get-AvmIssueTriageJsonProperty -InputObject $entry -Path 'source'
            $issue = if ($source -is [Collections.IDictionary]) { Get-AvmIssueTriageJsonProperty -InputObject $source -Path 'issue' } else { $null }
            if (-not (Test-AvmIssueTriageJsonTruthy -Value $issue)) { continue }
            if ((Get-AvmIssueTriageJsonProperty -InputObject $issue -Path 'repository_url') -cne $repositoryUrl) { continue }
            if ($null -eq (Get-AvmIssueTriageJsonProperty -InputObject $issue -Path 'pull_request')) { continue }
            $found.Add((New-AvmIssueTriagePullRequestCandidate -Number $issue['number'] -Title $issue['title'] -Url $issue['html_url'] `
                        -State (ConvertTo-AvmIssueTriageAsciiCase -Upper -Text ([string](Get-AvmIssueTriageJsonFallback -Value (Get-AvmIssueTriageJsonProperty -InputObject $issue -Path 'state') -Fallback 'unknown'))) `
                        -Draft (Get-AvmIssueTriageJsonFallback -Value (Get-AvmIssueTriageJsonProperty -InputObject $issue -Path 'draft') -Fallback $false) `
                        -Merged ($null -ne (Get-AvmIssueTriageJsonProperty -InputObject $issue -Path 'pull_request', 'merged_at')) `
                        -Body (Get-AvmIssueTriageJsonProperty -InputObject $issue -Path 'body') -Source 'timeline_cross_reference' `
                        -Detail 'Timeline cross-reference on the issue (includes non-closing mentions)'))
        }
        $CandidateList.AddRange($found)
    }
    catch {
        Add-AvmIssueTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message "timeline: jq processing failed for issue #$($Context.IssueNumber)"
    }
}

function Add-AvmIssueTriageReferenceScanCandidate {
    <#
    .SYNOPSIS
        Scan PRs newest-updated first for exact references to the issue in titles, bodies, and commits.
    .DESCRIPTION
        Stops after the first page that reaches PRs last updated before the issue was created,
        then fetches the remaining commits of any scanned PR with more than 100 commits.
    .PARAMETER Context
        PR evidence context with Repository, IssueNumber, IssueCreated, Configuration, and Errors.
    .PARAMETER CandidateList
        Candidate list that receives the matches.
    .EXAMPLE
        Add-AvmIssueTriageReferenceScanCandidate -Context $context -CandidateList $CandidateList
    .OUTPUTS
        None. Adds to Candidates.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)] [hashtable] $Context,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [Collections.Generic.List[object]] $CandidateList
    )

    $owner, $name = $Context.Repository.Split('/', 2)
    $number = $Context.IssueNumber
    $limits = $Context.Configuration['pullRequests']
    $pages = [Collections.Generic.List[object]]::new()
    if (-not $Context.IssueCreated) {
        Add-AvmIssueTriageError -ErrorLog $Context.Errors -Message 'graphql pr scan: issue creation time unavailable, so the scan has no safe stopping point'
    }
    else {
        $cursor = ''
        $page = 0
        while ($true) {
            $page++
            if ($page -gt $limits['scanMaxPages']) {
                Add-AvmIssueTriageError -ErrorLog $Context.Errors -Message "graphql pr scan: reached $($limits['scanMaxPages']) pages before PRs older than the issue - results may be partial"
                break
            }
            $arguments = @('api', 'graphql', '-f', "query=$script:AvmIssueTriagePullRequestScanQuery", '-f', "owner=$owner", '-f', "repo=$name")
            if ($cursor) { $arguments += @('-f', "endCursor=$cursor") }
            try { $response = Invoke-AvmIssueTriageGitHubCli -ArgumentList $arguments }
            catch {
                Add-AvmIssueTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message "graphql pr scan: page $page fetch failed for repo $($Context.Repository)"
                break
            }
            $pages.Add($response)
            $connection = Get-AvmIssueTriageJsonProperty -InputObject $response -Path 'data', 'repository', 'pullRequests'
            $hasNext = Get-AvmIssueTriageJsonProperty -InputObject $connection -Path 'pageInfo', 'hasNextPage'
            $cursor = [string](Get-AvmIssueTriageJsonFallback -Value (Get-AvmIssueTriageJsonProperty -InputObject $connection -Path 'pageInfo', 'endCursor') -Fallback '')
            $updated = Get-AvmIssueTriageSortedUniqueString -InputObject @(Get-AvmIssueTriageJsonArrayItem -InputObject (Get-AvmIssueTriageJsonProperty -InputObject $connection -Path 'nodes') |
                    ForEach-Object { Get-AvmIssueTriageJsonProperty -InputObject $_ -Path 'updatedAt' })
            if ($hasNext -isnot [bool] -or -not $hasNext -or -not $cursor) { break }
            if ($updated.Count -gt 0 -and [string]::CompareOrdinal($updated[0], $Context.IssueCreated) -lt 0) { break }
        }
    }
    if ($pages.Count -eq 0) { return }

    $pattern = Get-AvmIssueTriageReferencePattern -Repository $Context.Repository -IssueNumber $number
    $pullRequests = @(foreach ($response in $pages) {
            Get-AvmIssueTriageJsonArrayItem -InputObject (Get-AvmIssueTriageJsonProperty -InputObject $response -Path 'data', 'repository', 'pullRequests', 'nodes')
        })
    try {
        $found = [Collections.Generic.List[object]]::new()
        foreach ($pr in $pullRequests) {
            foreach ($field in @('title', 'body')) {
                $text = [string](Get-AvmIssueTriageJsonFallback -Value $pr[$field] -Fallback '')
                if (Test-AvmIssueTriageIssueReference -Text $text -Pattern $pattern) {
                    $found.Add((New-AvmIssueTriagePullRequestCandidate -Number $pr['number'] -Title $pr['title'] -Url $pr['url'] -State $pr['state'] `
                                -Draft $pr['isDraft'] -Merged $pr['merged'] -Body $pr['body'] -Source "issue_number_search_$field" `
                                -Detail "PR $field contains #$number or a repo-qualified reference"))
                }
            }
            foreach ($candidate in @(Get-AvmIssueTriageCommitCandidate -PullRequest $pr -Pattern $pattern -IssueNumber $number)) { $found.Add($candidate) }
        }
        $CandidateList.AddRange($found)
    }
    catch {
        Add-AvmIssueTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message "graphql pr scan: jq processing failed for issue #$number"
    }

    $truncated = [Collections.Generic.SortedDictionary[long, string]]::new()
    try {
        foreach ($pr in $pullRequests) {
            $info = Get-AvmIssueTriageJsonProperty -InputObject $pr -Path 'commits', 'pageInfo'
            if ((Get-AvmIssueTriageJsonProperty -InputObject $info -Path 'hasNextPage') -isnot [bool] -or -not $info['hasNextPage']) { continue }
            if (-not $truncated.ContainsKey([long]$pr['number'])) {
                $truncated[[long]$pr['number']] = [string](Get-AvmIssueTriageJsonFallback -Value $info['endCursor'] -Fallback '')
            }
        }
    }
    catch {
        Add-AvmIssueTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message 'graphql pr scan: jq commit-pagination check failed'
    }
    $maxPages = [int]$limits['commitPagesPerPullRequest']
    foreach ($long in $truncated.GetEnumerator()) {
        $cursor = $long.Value
        if (-not $cursor) {
            Add-AvmIssueTriageError -ErrorLog $Context.Errors -Message "graphql pr scan: PR #$($long.Key) has more than 100 commits but no continuation cursor; commit-reference evidence is incomplete"
            continue
        }
        $commitPages = 0
        while ($cursor) {
            $commitPages++
            if ($commitPages -gt $maxPages) {
                Add-AvmIssueTriageError -ErrorLog $Context.Errors -Message "graphql pr scan: PR #$($long.Key) has more than $(100 * ($maxPages + 1)) commits; commit-reference evidence is incomplete"
                break
            }
            try {
                $response = Invoke-AvmIssueTriageGitHubCli -ArgumentList @(
                    'api', 'graphql', '-f', "query=$script:AvmIssueTriagePullRequestCommitQuery", '-f', "owner=$owner", '-f', "repo=$name",
                    '-F', "number=$($long.Key)", '-f', "endCursor=$cursor")
            }
            catch {
                Add-AvmIssueTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message "graphql pr scan: commit page $commitPages fetch failed for PR #$($long.Key); commit-reference evidence is incomplete"
                break
            }
            $pr = Get-AvmIssueTriageJsonProperty -InputObject $response -Path 'data', 'repository', 'pullRequest'
            try {
                if ($pr -is [Collections.IDictionary]) {
                    $CandidateList.AddRange([object[]]@(Get-AvmIssueTriageCommitCandidate -PullRequest $pr -Pattern $pattern -IssueNumber $number))
                }
            }
            catch {
                Add-AvmIssueTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message "graphql pr scan: jq commit processing failed for PR #$($long.Key)"
            }
            $info = Get-AvmIssueTriageJsonProperty -InputObject $pr -Path 'commits', 'pageInfo'
            $cursor = if ((Get-AvmIssueTriageJsonProperty -InputObject $info -Path 'hasNextPage') -eq $true) {
                [string](Get-AvmIssueTriageJsonFallback -Value $info['endCursor'] -Fallback '')
            }
            else { '' }
        }
    }
}

function Add-AvmIssueTriageOpenInventoryCandidate {
    <#
    .SYNOPSIS
        Add open PRs that change, name, or cannot be ruled out for the module; every open PR when unscoped.
    .PARAMETER Context
        PR evidence context with Repository, ModulePath, and Errors; OpenPullRequestTotal is set.
    .PARAMETER CandidateList
        Candidate list that receives the matches.
    .EXAMPLE
        Add-AvmIssueTriageOpenInventoryCandidate -Context $context -CandidateList $CandidateList
    .OUTPUTS
        None. Adds to Candidates.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)] [hashtable] $Context,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [Collections.Generic.List[object]] $CandidateList
    )

    $owner, $name = $Context.Repository.Split('/', 2)
    $module = $Context.ModulePath
    try {
        $pages = Invoke-AvmIssueTriageGitHubCli -ArgumentList @(
            'api', 'graphql', '--paginate', '--slurp', '-f', "query=$script:AvmIssueTriageOpenPullRequestQuery", '-f', "owner=$owner", '-f', "repo=$name")
    }
    catch {
        Add-AvmIssueTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message "open pr inventory: gh api graphql fetch failed for repo $($Context.Repository)"
        return
    }
    $pullRequests = @(foreach ($response in @(Get-AvmIssueTriageJsonArrayItem -InputObject $pages)) {
            Get-AvmIssueTriageJsonArrayItem -InputObject (Get-AvmIssueTriageJsonProperty -InputObject $response -Path 'data', 'repository', 'pullRequests', 'nodes')
        })
    $Context.OpenPullRequestTotal = [long]$pullRequests.Count
    try {
        $found = [Collections.Generic.List[object]]::new()
        foreach ($pr in $pullRequests) {
            $files = [Collections.Generic.List[object]]::new()
            foreach ($node in @(Get-AvmIssueTriageJsonArrayItem -InputObject (Get-AvmIssueTriageJsonProperty -InputObject $pr -Path 'files', 'nodes'))) {
                $files.Add((Get-AvmIssueTriageJsonProperty -InputObject $node -Path 'path'))
            }
            $truncated = Get-AvmIssueTriageJsonFallback -Value (Get-AvmIssueTriageJsonProperty -InputObject $pr -Path 'files', 'pageInfo', 'hasNextPage') -Fallback $false
            $touches = $module -ne '' -and @($files | Where-Object { ([string]$_).StartsWith("$module/", [StringComparison]::Ordinal) }).Count -gt 0
            $text = [string](Get-AvmIssueTriageJsonFallback -Value $pr['title'] -Fallback '') + ' ' + [string](Get-AvmIssueTriageJsonFallback -Value $pr['body'] -Fallback '')
            $mentions = $module -ne '' -and $text.Contains($module, [StringComparison]::Ordinal)
            if (-not ($module -eq '' -or $touches -or $mentions -or (Test-AvmIssueTriageJsonTruthy -Value $truncated))) { continue }
            $detail = if ($module -eq '') { 'Current open PR; module scope unresolved, so every open PR is screened' }
            elseif ($touches) { "Current open PR that changes files under $module" }
            elseif ($mentions) { "Current open PR whose title or body names $module" }
            else { 'Current open PR with more than 100 changed files; this module cannot be ruled out' }
            $candidate = New-AvmIssueTriagePullRequestCandidate -Number $pr['number'] -Title $pr['title'] -Url $pr['url'] -State $pr['state'] `
                -Draft $pr['isDraft'] -Merged $pr['merged'] -Body $pr['body'] -Source 'open_pr_inventory' -Detail $detail
            $candidate['file_names'] = $files
            $candidate['files_truncated'] = $truncated
            $candidate['touches_module'] = $touches
            $found.Add($candidate)
        }
        $CandidateList.AddRange($found)
    }
    catch {
        Add-AvmIssueTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message 'open pr inventory: jq processing failed'
    }
    $last = @(Get-AvmIssueTriageJsonArrayItem -InputObject $pages) | Select-Object -Last 1
    if ((Get-AvmIssueTriageJsonProperty -InputObject $last -Path 'data', 'repository', 'pullRequests', 'pageInfo', 'hasNextPage') -eq $true) {
        Add-AvmIssueTriageError -ErrorLog $Context.Errors -Message 'open pr inventory: pagination did not complete (hasNextPage still true) - results may be partial'
    }
}

function Add-AvmIssueTriageMergedInventoryCandidate {
    <#
    .SYNOPSIS
        Add recently merged default-branch PRs that changed the module, newest merge first.
    .PARAMETER Context
        PR evidence context with Repository, ModulePath, Configuration, and Errors.
    .PARAMETER CandidateList
        Candidate list that receives the matches.
    .EXAMPLE
        Add-AvmIssueTriageMergedInventoryCandidate -Context $context -CandidateList $CandidateList
    .OUTPUTS
        None. Adds to Candidates.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)] [hashtable] $Context,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [Collections.Generic.List[object]] $CandidateList
    )

    $owner, $name = $Context.Repository.Split('/', 2)
    $module = $Context.ModulePath
    $limits = $Context.Configuration['pullRequests']
    $lookback = -1 * [int]$limits['mergedLookbackDays']
    $since = [DateTime]::UtcNow.AddDays($lookback).ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
    $arguments = @('api', 'graphql', '-f', "query=$script:AvmIssueTriageMergedPullRequestQuery", '-f', "owner=$owner", '-f', "repo=$name", '-f', "since=$since")
    if ($module) { $arguments += @('-f', "path=$module") }
    try { $response = Invoke-AvmIssueTriageGitHubCli -ArgumentList $arguments }
    catch {
        Add-AvmIssueTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message "merged pr inventory: gh api graphql fetch failed for repo $($Context.Repository)"
        return
    }
    try {
        $branch = Get-AvmIssueTriageJsonProperty -InputObject $response -Path 'data', 'repository', 'defaultBranchRef'
        $branchName = Get-AvmIssueTriageJsonProperty -InputObject $branch -Path 'name'
        $merged = foreach ($commit in @(Get-AvmIssueTriageJsonArrayItem -InputObject (Get-AvmIssueTriageJsonProperty -InputObject $branch -Path 'target', 'history', 'nodes'))) {
            foreach ($pr in @(Get-AvmIssueTriageJsonArrayItem -InputObject (Get-AvmIssueTriageJsonProperty -InputObject $commit -Path 'associatedPullRequests', 'nodes'))) {
                if ((Get-AvmIssueTriageJsonProperty -InputObject $pr -Path 'merged') -eq $true -and
                    (Get-AvmIssueTriageJsonProperty -InputObject $pr -Path 'baseRefName') -ceq $branchName) { , $pr }
            }
        }
        $byNumber = Get-AvmIssueTriageStableSortedItem -InputObject @($merged) -Comparison { param($a, $b) Compare-AvmIssueTriageJsonScalar $a['number'] $b['number'] }
        $unique = [Collections.Generic.List[object]]::new()
        foreach ($pr in $byNumber) {
            if ($unique.Count -eq 0 -or (Compare-AvmIssueTriageJsonScalar $unique[$unique.Count - 1]['number'] $pr['number']) -ne 0) { $unique.Add($pr) }
        }
        $ordered = Get-AvmIssueTriageStableSortedItem -InputObject $unique.ToArray() -Comparison { param($a, $b) Compare-AvmIssueTriageJsonScalar $a['mergedAt'] $b['mergedAt'] }
        [Array]::Reverse($ordered)
        $detail = if ($module -eq '') { 'Recently merged PR; screen for a fix that already shipped on the default branch' }
        else { "Merged PR that changed $module in the last $($limits['mergedLookbackDays']) days; screen for a fix that already shipped" }
        $found = [Collections.Generic.List[object]]::new()
        foreach ($pr in @($ordered | Select-Object -First ([int]$limits['mergedLimit']))) {
            $candidate = New-AvmIssueTriagePullRequestCandidate -Number $pr['number'] -Title $pr['title'] -Url $pr['url'] -State $pr['state'] `
                -Draft $pr['isDraft'] -Merged $pr['merged'] -Body $pr['body'] -Source 'merged_pr_inventory' -Detail $detail
            $files = [Collections.Generic.List[object]]::new()
            foreach ($node in @(Get-AvmIssueTriageJsonArrayItem -InputObject (Get-AvmIssueTriageJsonProperty -InputObject $pr -Path 'files', 'nodes'))) {
                $files.Add((Get-AvmIssueTriageJsonProperty -InputObject $node -Path 'path'))
            }
            $candidate['file_names'] = $files
            $candidate['files_truncated'] = Get-AvmIssueTriageJsonFallback -Value (Get-AvmIssueTriageJsonProperty -InputObject $pr -Path 'files', 'pageInfo', 'hasNextPage') -Fallback $false
            $candidate['touches_module'] = $module -ne ''
            $found.Add($candidate)
        }
        $CandidateList.AddRange($found)
    }
    catch {
        Add-AvmIssueTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message 'merged pr inventory: jq processing failed'
    }
}

function Add-AvmIssueTriageCommentSearchCandidate {
    <#
    .SYNOPSIS
        Add PRs whose comments mention the issue number, using GitHub search.
    .DESCRIPTION
        Searches for both #N and owner/name#N. Results beyond the search cap are recorded as incomplete evidence.
    .PARAMETER Context
        PR evidence context with Repository, IssueNumber, and Errors.
    .PARAMETER CandidateList
        Candidate list that receives the matches.
    .EXAMPLE
        Add-AvmIssueTriageCommentSearchCandidate -Context $context -CandidateList $CandidateList
    .OUTPUTS
        None. Adds to Candidates.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)] [hashtable] $Context,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [Collections.Generic.List[object]] $CandidateList
    )

    foreach ($variant in @("#$($Context.IssueNumber)", "$($Context.Repository)#$($Context.IssueNumber)")) {
        try {
            $pages = @(Get-AvmIssueTriageJsonArrayItem -InputObject (Invoke-AvmIssueTriageGitHubCli -ArgumentList @(
                        'api', '--paginate', '--slurp', '--method', 'GET', 'search/issues',
                        '-f', "q=repo:$($Context.Repository) is:pr in:comments `"$variant`"")))
        }
        catch {
            Add-AvmIssueTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message "comment search: gh api search fetch failed for variant $variant"
            continue
        }
        try {
            $found = [Collections.Generic.List[object]]::new()
            foreach ($page in $pages) {
                foreach ($item in @(Get-AvmIssueTriageJsonArrayItem -InputObject (Get-AvmIssueTriageJsonFallback -Value (Get-AvmIssueTriageJsonProperty -InputObject $page -Path 'items') -Fallback @()))) {
                    $found.Add((New-AvmIssueTriagePullRequestCandidate -Number $item['number'] -Title $item['title'] -Url $item['html_url'] `
                                -State (ConvertTo-AvmIssueTriageAsciiCase -Upper -Text ([string]$item['state'])) `
                                -Draft (Get-AvmIssueTriageJsonFallback -Value (Get-AvmIssueTriageJsonProperty -InputObject $item -Path 'draft') -Fallback $false) `
                                -Merged ($null -ne (Get-AvmIssueTriageJsonProperty -InputObject $item -Path 'pull_request', 'merged_at')) `
                                -Body $item['body'] -Source 'issue_number_search_comment' -Detail 'Matched via GitHub search in a PR comment'))
                }
            }
            $CandidateList.AddRange($found)
        }
        catch {
            Add-AvmIssueTriageError -ErrorLog $Context.Errors -ErrorRecord $_ -Message "comment search: jq processing failed for variant $variant"
        }
        $total = [long](@($pages | ForEach-Object { Get-AvmIssueTriageJsonFallback -Value $_['total_count'] -Fallback 0 }) + 0 | Measure-Object -Maximum).Maximum
        $collected = [long](@($pages | ForEach-Object { @(Get-AvmIssueTriageJsonArrayItem -InputObject $_['items']).Count }) + 0 | Measure-Object -Sum).Sum
        if ($total -gt $collected) {
            Add-AvmIssueTriageError -ErrorLog $Context.Errors -Message "comment search: GitHub search returned $collected of $total results for $variant (1000-result cap or incomplete pagination)"
        }
    }
}

function Merge-AvmIssueTriagePullRequestCandidate {
    <#
    .SYNOPSIS
        Merge candidates by PR number, keeping every source and its evidence, sorted by number.
    .DESCRIPTION
        The body excerpt is cut to limits.pullRequestBodyLength code points.
    .PARAMETER CandidateList
        Candidates from every source, possibly with repeated PR numbers.
    .PARAMETER Configuration
        Issue triage configuration from Get-AvmIssueTriageConfiguration.
    .EXAMPLE
        Merge-AvmIssueTriagePullRequestCandidate -CandidateList $CandidateList -Configuration $configuration
    .OUTPUTS
        List[object] of OrderedDictionary values, one per PR.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.List[object]], [object[]])]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [Collections.Generic.List[object]] $CandidateList,
        [Parameter(Mandatory)] [hashtable] $Configuration
    )

    $bodyLength = [int]$Configuration['limits']['pullRequestBodyLength']
    $sorted = Get-AvmIssueTriageStableSortedItem -InputObject $CandidateList.ToArray() -Comparison { param($a, $b) Compare-AvmIssueTriageJsonScalar $a['number'] $b['number'] }
    $groups = [Collections.Generic.List[object]]::new()
    foreach ($candidate in $sorted) {
        if ($groups.Count -eq 0 -or (Compare-AvmIssueTriageJsonScalar $groups[$groups.Count - 1][0]['number'] $candidate['number']) -ne 0) {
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
                body_excerpt    = Select-AvmIssueTriageCodePointPrefix -Text ([string]$body) -Count $bodyLength
                sources         = Get-AvmIssueTriageSortedUniqueString -InputObject @($group | ForEach-Object { $_['source'] })
                file_names      = Get-AvmIssueTriageSortedUniqueString -InputObject @($group | ForEach-Object { if ($_.Contains('file_names')) { Get-AvmIssueTriageJsonArrayItem -InputObject $_['file_names'] } })
                files_truncated = @($group | Where-Object { $_.Contains('files_truncated') -and $_['files_truncated'] -eq $true }).Count -gt 0
                touches_module  = @($group | Where-Object { $_.Contains('touches_module') -and $_['touches_module'] -eq $true }).Count -gt 0
                evidence        = $evidence
            })
    }
    return , $merged
}

function Test-AvmIssueTriageCandidateSource {
    <#
    .SYNOPSIS
        Test whether a merged candidate has any of the named sources.
    .PARAMETER Candidate
        Merged candidate with a sources list.
    .PARAMETER SourceName
        Source names to look for, compared case-sensitively.
    .EXAMPLE
        Test-AvmIssueTriageCandidateSource -Candidate $candidate -SourceName @('timeline_cross_reference')
    .OUTPUTS
        Boolean.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)] [Collections.IDictionary] $Candidate, [Parameter(Mandatory)] [string[]] $SourceName)

    foreach ($source in @($Candidate['sources'])) { if ($SourceName -ccontains $source) { return $true } }
    return $false
}

function ConvertTo-AvmIssueTriageScreeningEntry {
    <#
    .SYNOPSIS
        Build one bounded screening-index entry with lexical relevance signals.
    .DESCRIPTION
        Bounds come from the limits section of Lexicon.Configuration: excerptLength, fileNameCount, and signalTokenCount.
        Files inside the module are listed first.
    .PARAMETER Candidate
        Merged candidate from Merge-AvmIssueTriagePullRequestCandidate.
    .PARAMETER Lexicon
        Hashtable with Configuration, ModulePath, ModuleTokens, IssueTitleTokens, and IssueBodyTokens.
    .EXAMPLE
        ConvertTo-AvmIssueTriageScreeningEntry -Candidate $candidate -Lexicon $lexicon
    .OUTPUTS
        OrderedDictionary with the screening entry.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)] [Collections.IDictionary] $Candidate,
        [Parameter(Mandatory)] [hashtable] $Lexicon
    )

    $config = $Lexicon.Configuration
    $module = $Lexicon.ModulePath
    $inModule = { param([string] $Name) $module -ne '' -and $Name.StartsWith("$module/", [StringComparison]::Ordinal) }
    $titleTokens = Get-AvmIssueTriageLexicalToken -Text ([string](Get-AvmIssueTriageJsonFallback -Value $Candidate['title'] -Fallback '')) -StopWordSet $config['StopWordSet']
    $bodyTokens = Get-AvmIssueTriageLexicalToken -Text ([string](Get-AvmIssueTriageJsonFallback -Value $Candidate['body_excerpt'] -Fallback '')) -StopWordSet $config['StopWordSet']
    $fileTokens = Get-AvmIssueTriageSortedUniqueString -InputObject @(foreach ($file in @($Candidate['file_names'])) {
            if ($module -eq '' -or (& $inModule $file)) {
                $tokens = Get-AvmIssueTriageLexicalToken -Text $file -StopWordSet $config['StopWordSet']
                $tokens
            }
        })
    $fileTokens = Get-AvmIssueTriageTokenDifference -Left $fileTokens -Right $Lexicon.ModuleTokens
    $titleTitle = Get-AvmIssueTriageTokenOverlap -Left $Lexicon.IssueTitleTokens -Right $titleTokens
    $titleBody = Get-AvmIssueTriageTokenOverlap -Left $Lexicon.IssueTitleTokens -Right $bodyTokens
    $bodyTitle = Get-AvmIssueTriageTokenOverlap -Left $Lexicon.IssueBodyTokens -Right $titleTokens
    $bodyBody = Get-AvmIssueTriageTokenOverlap -Left $Lexicon.IssueBodyTokens -Right $bodyTokens
    $fileMatches = Get-AvmIssueTriageTokenOverlap -Left (Get-AvmIssueTriageSortedUniqueString -InputObject ($Lexicon.IssueTitleTokens + $Lexicon.IssueBodyTokens)) -Right $fileTokens
    $titleFile = Get-AvmIssueTriageTokenOverlap -Left $Lexicon.IssueTitleTokens -Right $fileTokens
    $titleFileDistinct = [string[]]@($titleFile | Where-Object { -not $config['UbiquitousFileTokenSet'].Contains($_) })
    $score = $titleTitle.Count * 5 + $titleBody.Count * 3 + $bodyTitle.Count * 2 + [math]::Min($bodyBody.Count, 4) +
    $fileMatches.Count * 2 + $titleFileDistinct.Count * 3
    $limits = $config['pullRequests']
    $bounds = $config['limits']
    $excerptLength = [int]$bounds['excerptLength']
    $fileNameCount = [int]$bounds['fileNameCount']
    $signalTokenCount = [int]$bounds['signalTokenCount']
    $files = @($Candidate['file_names'])
    $orderedFiles = @($files | Where-Object { & $inModule $_ }) + @($files | Where-Object { -not (& $inModule $_) })
    $first = { param([string[]] $Items) , [string[]]@($Items | Select-Object -First $signalTokenCount) }
    return [ordered]@{
        number               = $Candidate['number']
        title                = $Candidate['title']
        sources              = $Candidate['sources']
        url                  = $Candidate['url']
        state                = $Candidate['state']
        draft                = $Candidate['draft']
        merged               = $Candidate['merged']
        body_excerpt         = Select-AvmIssueTriageCodePointPrefix -Text ([string](Get-AvmIssueTriageJsonFallback -Value $Candidate['body_excerpt'] -Fallback '')) -Count $excerptLength
        file_names           = [string[]]@($orderedFiles | Select-Object -First $fileNameCount)
        file_names_truncated = $Candidate['files_truncated'] -eq $true -or $files.Count -gt $fileNameCount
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

function Test-AvmIssueTriagePullRequestIndexInvariant {
    <#
    .SYNOPSIS
        Check the screening index's count, uniqueness, and partition invariants.
    .DESCRIPTION
        Also checks that every excerpt and file list respects limits.excerptLength and limits.fileNameCount.
    .PARAMETER Index
        Screening index about to be written.
    .PARAMETER ExpectedCount
        Number of merged candidates the index must contain.
    .PARAMETER Configuration
        Issue triage configuration from Get-AvmIssueTriageConfiguration.
    .EXAMPLE
        Test-AvmIssueTriagePullRequestIndexInvariant -Index $index -ExpectedCount $merged.Count -Configuration $configuration
    .OUTPUTS
        Boolean.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [Collections.IDictionary] $Index,
        [Parameter(Mandatory)] [long] $ExpectedCount,
        [Parameter(Mandatory)] [hashtable] $Configuration
    )

    $excerptLength = [int]$Configuration['limits']['excerptLength']
    $fileNameCount = [int]$Configuration['limits']['fileNameCount']
    $required = @($Index['required_inspection'])
    $screening = @($Index['open_inventory_screening'])
    $all = @($required) + @($screening)
    $numbers = @($all | ForEach-Object { [long]$_['number'] })
    $requiredNumbers = Get-AvmIssueTriageSortedUniqueNumber -InputObject @($required | ForEach-Object { $_['number'] })
    return $Index['version'] -eq 1 -and $Index['candidate_count'] -eq $ExpectedCount -and
    $Index['required_inspection_count'] -eq $required.Count -and
    (@($Index['required_inspection_numbers']) -join ',') -ceq ($requiredNumbers -join ',') -and
    $numbers.Count -eq $ExpectedCount -and (Get-AvmIssueTriageSortedUniqueNumber -InputObject $numbers).Count -eq $ExpectedCount -and
    @($all | Where-Object { $_['open_inventory'] }).Count -eq $Index['open_inventory_count'] -and
    @($all | Where-Object { $_['merged_inventory'] }).Count -eq $Index['merged_inventory_count'] -and
    @($required | Where-Object { @($_['sources'] | Where-Object { $script:AvmIssueTriageInventorySources -cnotcontains $_ }).Count -eq 0 }).Count -eq 0 -and
    @($screening | Where-Object { @($_['sources']).Count -eq 0 -or @($_['sources'] | Where-Object { $script:AvmIssueTriageInventorySources -cnotcontains $_ }).Count -gt 0 }).Count -eq 0 -and
    @($all | Where-Object { (Measure-AvmIssueTriageCodePoint -Text $_['body_excerpt']) -gt $excerptLength -or @($_['file_names']).Count -gt $fileNameCount }).Count -eq 0
}

function Save-AvmIssueTriagePullRequestEvidence {
    <#
    .SYNOPSIS
        Prefetch PR candidates for the issue and write pr-candidate-status.json and pr-candidate-screening-index.json.
    .DESCRIPTION
        Collects timeline cross-references, exact references in PR titles, bodies, commits, and
        comments, plus open and recently merged PR inventories. Writes failure contracts first,
        records every fetch or processing failure as incomplete evidence, and never turns a
        failed lookup into an empty successful result.
    .PARAMETER Repository
        Repository that owns the issue, in owner/name form.
    .PARAMETER IssueNumber
        Issue whose PR candidates are collected.
    .PARAMETER OutputDirectory
        Directory that holds module-scope.json and receives the PR evidence files.
    .PARAMETER Configuration
        Issue triage configuration from Get-AvmIssueTriageConfiguration.
    .PARAMETER Cache
        Run-scoped issue cache shared with Get-AvmIssueTriageTargetIssue.
    .EXAMPLE
        Save-AvmIssueTriagePullRequestEvidence -Repository Azure/bicep-registry-modules -IssueNumber 7593 -OutputDirectory /tmp/gh-aw/agent `
            -Configuration $configuration -Cache $cache
    .OUTPUTS
        None. Writes pr-candidate-status.json and pr-candidate-screening-index.json.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Repository,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $IssueNumber,
        [Parameter(Mandatory)] [string] $OutputDirectory,
        [Parameter(Mandatory)] [hashtable] $Configuration,
        [Parameter(Mandatory)] [hashtable] $Cache
    )

    if (-not $PSCmdlet.ShouldProcess($OutputDirectory, 'Write PR candidate evidence')) { return }
    if (-not (Test-AvmIssueTriageTarget -Repository $Repository -IssueNumber $IssueNumber)) {
        Write-AvmIssueTriagePullRequestFailureContract -OutputDirectory $OutputDirectory -Repository $Repository -IssueNumber $IssueNumber -Message 'invalid repository or issue number'
        return
    }
    Write-AvmIssueTriagePullRequestFailureContract -OutputDirectory $OutputDirectory -Repository $Repository -IssueNumber $IssueNumber -Message 'prefetch step did not finish'

    $context = @{
        Repository = $Repository; IssueNumber = $IssueNumber; Configuration = $Configuration
        Errors = [Collections.Generic.List[string]]::new(); OpenPullRequestTotal = [long]0
        ModulePath = Get-AvmIssueTriageResolvedModulePath -OutputDirectory $OutputDirectory; IssueCreated = ''
    }
    try { $issue = Get-AvmIssueTriageTargetIssue -Repository $Repository -IssueNumber $IssueNumber -Cache $Cache }
    catch {
        $issue = [ordered]@{ title = ''; body = '' }
        Add-AvmIssueTriageError -ErrorLog $context.Errors -ErrorRecord $_ -Message "issue metadata: gh api fetch failed for issue #$IssueNumber"
    }
    $created = Get-AvmIssueTriageJsonProperty -InputObject $issue -Path 'created_at'
    if (Test-AvmIssueTriageJsonTruthy -Value $created) { $context.IssueCreated = [string]$created }

    $candidates = [Collections.Generic.List[object]]::new()
    Add-AvmIssueTriageTimelineCandidate -Context $context -CandidateList $candidates
    Add-AvmIssueTriageReferenceScanCandidate -Context $context -CandidateList $candidates
    Add-AvmIssueTriageOpenInventoryCandidate -Context $context -CandidateList $candidates
    Add-AvmIssueTriageMergedInventoryCandidate -Context $context -CandidateList $candidates
    Add-AvmIssueTriageCommentSearchCandidate -Context $context -CandidateList $candidates
    try { $merged = Merge-AvmIssueTriagePullRequestCandidate -CandidateList $candidates -Configuration $Configuration }
    catch {
        Add-AvmIssueTriageError -ErrorLog $context.Errors -ErrorRecord $_ -Message 'dedupe: jq processing failed'
        $merged = [Collections.Generic.List[object]]::new()
    }

    $complete = $context.Errors.Count -eq 0
    $indexPath = Join-Path -Path $OutputDirectory -ChildPath 'pr-candidate-screening-index.json'
    try {
        $lexicon = @{
            Configuration    = $Configuration
            ModulePath       = $context.ModulePath
            ModuleTokens     = Get-AvmIssueTriageLexicalToken -Text $context.ModulePath -StopWordSet $Configuration['StopWordSet']
            IssueTitleTokens = Get-AvmIssueTriageLexicalToken -Text ([string](Get-AvmIssueTriageJsonFallback -Value $issue['title'] -Fallback '')) -StopWordSet $Configuration['StopWordSet']
            IssueBodyTokens  = Get-AvmIssueTriageLexicalToken -StopWordSet $Configuration['StopWordSet'] -Text (Get-AvmIssueTriageBodyProse `
                    -Text ([string](Get-AvmIssueTriageJsonFallback -Value $issue['body'] -Fallback '')) -Boilerplate $Configuration['issueFormBoilerplate'])
        }
        $required = @($merged | Where-Object { Test-AvmIssueTriageCandidateSource -Candidate $_ -SourceName $script:AvmIssueTriageRequiredSources })
        $screening = @($merged | Where-Object { -not (Test-AvmIssueTriageCandidateSource -Candidate $_ -SourceName $script:AvmIssueTriageRequiredSources) })
        $errorLines = Get-AvmIssueTriageErrorLine -ErrorLog $context.Errors -Configuration $Configuration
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
            required_inspection_numbers = Get-AvmIssueTriageSortedUniqueNumber -InputObject @($required | ForEach-Object { $_['number'] })
            required_inspection         = @($required | ForEach-Object { ConvertTo-AvmIssueTriageScreeningEntry -Candidate $_ -Lexicon $lexicon })
            open_inventory_screening    = @($screening | ForEach-Object { ConvertTo-AvmIssueTriageScreeningEntry -Candidate $_ -Lexicon $lexicon })
        }
    }
    catch {
        Write-Host "PR screening index generation failed: $($_.Exception.Message)"
        Write-AvmIssueTriagePullRequestFailureContract -OutputDirectory $OutputDirectory -Repository $Repository -IssueNumber $IssueNumber -Message 'screening index generation failed'
        return
    }
    if (-not (Test-AvmIssueTriagePullRequestIndexInvariant -Index $index -ExpectedCount $merged.Count -Configuration $Configuration)) {
        Write-AvmIssueTriagePullRequestFailureContract -OutputDirectory $OutputDirectory -Repository $Repository -IssueNumber $IssueNumber -Message 'screening index invariant failed'
        return
    }

    $numbersWith = {
        param([string[]] $SourceName)
        Get-AvmIssueTriageSortedUniqueNumber -InputObject @($merged | Where-Object { Test-AvmIssueTriageCandidateSource -Candidate $_ -SourceName $SourceName } | ForEach-Object { $_['number'] })
    }
    $exact = & $numbersWith $script:AvmIssueTriageExactSources
    $timeline = & $numbersWith @('timeline_cross_reference')
    $commit = & $numbersWith $script:AvmIssueTriageCommitSources
    $requiredNumbers = Get-AvmIssueTriageSortedUniqueNumber -InputObject (@($exact) + @($timeline) + @($commit))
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
    Write-AvmIssueTriageJsonFile -Path $indexPath -InputObject $index
    Write-AvmIssueTriageJsonFile -Path (Join-Path -Path $OutputDirectory -ChildPath 'pr-candidate-status.json') -InputObject $status
    Write-Host "PR candidate prefetch: candidates=$($merged.Count), status=$(Join-Path -Path $OutputDirectory -ChildPath 'pr-candidate-status.json'), index=$indexPath, complete=$($complete.ToString().ToLowerInvariant())"
}
