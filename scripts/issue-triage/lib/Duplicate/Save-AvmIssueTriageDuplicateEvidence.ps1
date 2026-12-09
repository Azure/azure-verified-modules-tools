#Requires -Version 7.4

function Save-AvmIssueTriageDuplicateEvidence {
    <#
    .SYNOPSIS
        Prefetch likely duplicate issues and write issue-candidate-index.json.
    .DESCRIPTION
        Runs title-derived searches, scoped to the module when it is known, and one search for
        every issue that names the module path. Scores each candidate by word overlap. Writes a
        failure contract first and records failed searches as incomplete evidence.
    .PARAMETER Repository
        Repository that owns the issue, in owner/name form.
    .PARAMETER IssueNumber
        Issue whose duplicates are searched for.
    .PARAMETER OutputDirectory
        Directory that holds module-scope.json and receives issue-candidate-index.json.
    .PARAMETER Configuration
        Issue triage configuration from Get-AvmIssueTriageConfiguration.
    .PARAMETER Cache
        Run-scoped issue cache shared with Get-AvmIssueTriageTargetIssue.
    .EXAMPLE
        Save-AvmIssueTriageDuplicateEvidence -Repository Azure/bicep-registry-modules -IssueNumber 7593 -OutputDirectory /tmp/gh-aw/agent `
            -Configuration $configuration -Cache $cache
    .OUTPUTS
        None. Writes issue-candidate-index.json.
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

    if (-not $PSCmdlet.ShouldProcess($OutputDirectory, 'Write duplicate candidate evidence')) { return }
    $modulePath = Get-AvmIssueTriageResolvedModulePath -OutputDirectory $OutputDirectory
    $moduleQuery = if ($modulePath) { "`"$modulePath`"" } else { '' }
    if (-not (Test-AvmIssueTriageTarget -Repository $Repository -IssueNumber $IssueNumber)) {
        Write-AvmIssueTriageDuplicateFailureContract -OutputDirectory $OutputDirectory -Repository $Repository -IssueNumber $IssueNumber -Message 'invalid repository or issue number'
        return
    }
    Write-AvmIssueTriageDuplicateFailureContract -OutputDirectory $OutputDirectory -Repository $Repository -IssueNumber $IssueNumber -Message 'duplicate prefetch step did not finish'

    $errors = [Collections.Generic.List[string]]::new()
    $results = [Collections.Generic.List[object]]::new()
    $queries = [Collections.Generic.List[object]]::new()
    $target = [long]$IssueNumber
    $limits = $Configuration['duplicates']
    $stopWords = $Configuration['StopWordSet']
    try { $issue = Get-AvmIssueTriageTargetIssue -Repository $Repository -IssueNumber $IssueNumber -Cache $Cache }
    catch {
        $issue = [ordered]@{ title = ''; body = '' }
        Add-AvmIssueTriageError -ErrorLog $errors -ErrorRecord $_ -Message "issue metadata: gh api fetch failed for issue #$IssueNumber"
    }
    try {
        $terms = Get-AvmIssueTriageDuplicateQuery -Title ([string](Get-AvmIssueTriageJsonFallback -Value $issue['title'] -Fallback '')) -StopWordSet $stopWords -Configuration $Configuration
    }
    catch {
        $terms = [string[]]@()
        Add-AvmIssueTriageError -ErrorLog $errors -ErrorRecord $_ -Message 'query derivation: jq processing failed'
    }

    $queryCount = 0
    foreach ($term in $terms) {
        if (-not $term) { continue }
        $query = $term
        if ($moduleQuery -and $query -cnotmatch ' (allow|support|custom)$') { $query = "$moduleQuery $query" }
        $queryCount++
        try {
            $response = Invoke-AvmIssueTriageDuplicateSearch -Repository $Repository -SearchQuery $query -PerPage 30
            try { $queries.Add((Get-AvmIssueTriageDuplicateSearchSummary -PaginatedResponse @($response) -Query $query -Target $target)) }
            catch { Add-AvmIssueTriageError -ErrorLog $errors -ErrorRecord $_ -Message "search: jq summary failed for query [$query]" }
            try { Add-AvmIssueTriageDuplicateSearchResult -PaginatedResponse @($response) -Query $query -Target $target -ResultList $results -Configuration $Configuration }
            catch { Add-AvmIssueTriageError -ErrorLog $errors -ErrorRecord $_ -Message "search: jq extraction failed for query [$query]" }
        }
        catch {
            Add-AvmIssueTriageError -ErrorLog $errors -ErrorRecord $_ -Message "search: gh api failed for query [$query]"
        }
        Start-Sleep -Seconds $limits['searchDelaySeconds']
    }

    if ($moduleQuery) {
        $queryCount++
        $pages = [Collections.Generic.List[object]]::new()
        $collected = 0
        $total = 0
        for ($page = 1; $page -le $limits['modulePages']; $page++) {
            try { $pages.Add((Invoke-AvmIssueTriageDuplicateSearch -Repository $Repository -SearchQuery $moduleQuery -PerPage 100 -Page $page)) }
            catch {
                Add-AvmIssueTriageError -ErrorLog $errors -ErrorRecord $_ -Message "search: gh api failed for module query page $page"
                break
            }
            $collected = (@($pages | ForEach-Object { @(Get-AvmIssueTriageJsonArrayItem -InputObject $_['items']).Count }) | Measure-Object -Sum).Sum
            $total = (@($pages | ForEach-Object { Get-AvmIssueTriageJsonFallback -Value $_['total_count'] -Fallback 0 }) | Measure-Object -Maximum).Maximum
            if ($collected -ge $total) { break }
            Start-Sleep -Seconds $limits['searchDelaySeconds']
        }
        if ($collected -lt $total) {
            Add-AvmIssueTriageError -ErrorLog $errors -Message "search: module query returned $collected of $total results"
        }
        try { $queries.Add((Get-AvmIssueTriageDuplicateSearchSummary -PaginatedResponse $pages.ToArray() -Query $moduleQuery -Target $target)) }
        catch { Add-AvmIssueTriageError -ErrorLog $errors -ErrorRecord $_ -Message 'search: jq summary failed for module query' }
        try { Add-AvmIssueTriageDuplicateSearchResult -PaginatedResponse $pages.ToArray() -Query $moduleQuery -Target $target -ResultList $results -Configuration $Configuration }
        catch { Add-AvmIssueTriageError -ErrorLog $errors -ErrorRecord $_ -Message 'search: jq extraction failed for module query' }
    }

    try {
        $complete = $errors.Count -eq 0
        $moduleTokens = Get-AvmIssueTriageLexicalToken -Text $moduleQuery -StopWordSet $stopWords
        $titleTokens = Get-AvmIssueTriageTokenDifference -Right $moduleTokens -Left (Get-AvmIssueTriageLexicalToken -StopWordSet $stopWords `
                -Text ([string](Get-AvmIssueTriageJsonFallback -Value $issue['title'] -Fallback '')))
        $bodyTokens = Get-AvmIssueTriageTokenDifference -Right $moduleTokens -Left (Get-AvmIssueTriageLexicalToken -StopWordSet $stopWords -Text (Get-AvmIssueTriageBodyProse `
                    -Text ([string](Get-AvmIssueTriageJsonFallback -Value $issue['body'] -Fallback '')) -Boilerplate $Configuration['issueFormBoilerplate']))
        $groups = [Collections.Generic.SortedDictionary[long, Collections.Generic.List[object]]]::new()
        foreach ($result in $results) {
            $number = [long]$result['number']
            if (-not $groups.ContainsKey($number)) { $groups[$number] = [Collections.Generic.List[object]]::new() }
            $groups[$number].Add($result)
        }
        $candidates = [Collections.Generic.List[object]]::new()
        $signalTokenCount = [int]$Configuration['limits']['signalTokenCount']
        foreach ($group in $groups.Values) {
            $first = $group[0]
            $candidateTitle = Get-AvmIssueTriageLexicalToken -Text ([string]$first['title']) -StopWordSet $stopWords
            $candidateBody = Get-AvmIssueTriageLexicalToken -Text ([string]$first['body_excerpt']) -StopWordSet $stopWords
            $titleTitle = Get-AvmIssueTriageTokenOverlap -Left $titleTokens -Right $candidateTitle
            $titleBody = Get-AvmIssueTriageTokenOverlap -Left $titleTokens -Right $candidateBody
            $bodyTitle = Get-AvmIssueTriageTokenOverlap -Left $bodyTokens -Right $candidateTitle
            $sameModule = $moduleQuery -ne '' -and @($group | Where-Object { $_['query'] -ceq $moduleQuery }).Count -gt 0
            $score = $titleTitle.Count * 5 + $titleBody.Count * 3 + $bodyTitle.Count * 2 + $(if ($sameModule) { $limits['sameModuleBoost'] } else { 0 })
            $candidates.Add([ordered]@{
                    number            = $first['number']
                    title             = $first['title']
                    url               = $first['url']
                    state             = $first['state']
                    created_at        = $first['created_at']
                    body_excerpt      = $first['body_excerpt']
                    matched_queries   = Get-AvmIssueTriageSortedUniqueString -InputObject @($group | ForEach-Object { $_['query'] })
                    same_module       = $sameModule
                    lexical_relevance = [ordered]@{
                        version = 1
                        score   = [long]$score
                        signals = [ordered]@{
                            issue_title_to_candidate_title = [string[]]@($titleTitle | Select-Object -First $signalTokenCount)
                            issue_title_to_candidate_body  = [string[]]@($titleBody | Select-Object -First $signalTokenCount)
                            issue_body_to_candidate_title  = [string[]]@($bodyTitle | Select-Object -First $signalTokenCount)
                        }
                    }
                })
        }
        $openNumbers = @($candidates | Where-Object { $_['state'] -ceq 'open' })
        $strong = Get-AvmIssueTriageStableSortedItem -InputObject @($candidates | Where-Object { $_['lexical_relevance']['score'] -ge $limits['mustCompareScore'] }) -Comparison {
            param($a, $b)
            $difference = $b['lexical_relevance']['score'].CompareTo($a['lexical_relevance']['score'])
            if ($difference -ne 0) { return $difference }
            return ([long]$a['number']).CompareTo([long]$b['number'])
        }
        $index = [ordered]@{
            version              = 1
            issue_number         = $target
            repository           = $Repository
            loaded               = $true
            complete             = $complete
            success              = $complete
            errors               = Get-AvmIssueTriageErrorLine -ErrorLog $errors -Configuration $Configuration
            query_count          = [long]$queryCount
            queries              = $queries
            candidate_count      = [long]$candidates.Count
            open_candidate_count = [long]$openNumbers.Count
            must_compare         = [long[]]@($strong | Select-Object -First ([int]$limits['mustCompareLimit']) | ForEach-Object { $_['number'] })
            candidates           = $candidates
        }
    }
    catch {
        Write-Host "Duplicate candidate index generation failed: $($_.Exception.Message)"
        Write-AvmIssueTriageDuplicateFailureContract -OutputDirectory $OutputDirectory -Repository $Repository -IssueNumber $IssueNumber -Message 'duplicate index generation failed'
        return
    }
    $indexPath = Join-Path -Path $OutputDirectory -ChildPath 'issue-candidate-index.json'
    Write-AvmIssueTriageJsonFile -Path $indexPath -InputObject $index
    Write-Host "Duplicate candidate prefetch: queries=$queryCount, index=$indexPath, complete=$($complete.ToString().ToLowerInvariant())"
}

function Write-AvmIssueTriageDuplicateFailureContract {
    <#
    .SYNOPSIS
        Write an unloaded, incomplete issue-candidate-index.json with one error.
    .PARAMETER OutputDirectory
        Directory that receives issue-candidate-index.json.
    .PARAMETER Repository
        Repository recorded in the file, even when invalid.
    .PARAMETER IssueNumber
        Issue number recorded in the file, even when invalid.
    .PARAMETER Message
        Error recorded in the file.
    .EXAMPLE
        Write-AvmIssueTriageDuplicateFailureContract -OutputDirectory /tmp/gh-aw/agent -Repository Azure/bicep-registry-modules -IssueNumber 7593 -Message 'duplicate prefetch step did not finish'
    .OUTPUTS
        None. Writes issue-candidate-index.json.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)] [string] $OutputDirectory,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Repository,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $IssueNumber,
        [Parameter(Mandatory)] [string] $Message
    )

    $path = Join-Path -Path $OutputDirectory -ChildPath 'issue-candidate-index.json'
    if (-not $PSCmdlet.ShouldProcess($path, 'Write duplicate evidence failure contract')) { return }
    Write-AvmIssueTriageJsonFile -Path $path -InputObject ([ordered]@{
            version = 1; issue_number = ConvertTo-AvmIssueTriageIssueNumber -Value $IssueNumber; repository = $Repository
            loaded = $false; complete = $false; success = $false; errors = @($Message); query_count = 0; queries = @()
            candidate_count = 0; open_candidate_count = 0; must_compare = @(); candidates = @()
        })
}

function Get-AvmIssueTriageDuplicateQuery {
    <#
    .SYNOPSIS
        Derive short search queries from the issue title's longest distinctive words.
    .DESCRIPTION
        Takes limits.duplicateQueryWordCount words and emits every pair, because GitHub search ANDs terms.
        Also emits remedy-worded variants of the longest word so a symptom report can find a matching feature request.
    .PARAMETER Title
        Issue title.
    .PARAMETER StopWordSet
        Tokens to ignore, from the configuration's StopWordSet.
    .PARAMETER Configuration
        Issue triage configuration from Get-AvmIssueTriageConfiguration.
    .EXAMPLE
        Get-AvmIssueTriageDuplicateQuery -Title 'Diagnostic settings missing for private endpoints' -StopWordSet $configuration['StopWordSet'] -Configuration $configuration
    .OUTPUTS
        String array of queries, ordinal sorted and unique.
    #>
    [CmdletBinding()]
    [OutputType([string[]], [object[]])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Title,
        [Parameter(Mandatory)] [Collections.Generic.HashSet[string]] $StopWordSet,
        [Parameter(Mandatory)] [hashtable] $Configuration
    )

    $tokens = Get-AvmIssueTriageLexicalToken -Text $Title -StopWordSet $StopWordSet
    $sorted = Get-AvmIssueTriageStableSortedItem -InputObject $tokens -Comparison { param($a, $b) $b.Length.CompareTo($a.Length) }
    $top = [string[]]@($sorted | Select-Object -First ([int]$Configuration['limits']['duplicateQueryWordCount']))
    $queries = [Collections.Generic.List[string]]::new()
    if ($top.Count -ge 2) {
        for ($i = 0; $i -lt $top.Count; $i++) {
            for ($j = $i + 1; $j -lt $top.Count; $j++) { $queries.Add("$($top[$i]) $($top[$j])") }
        }
    }
    else { $queries.AddRange($top) }
    if ($top.Count -gt 0) { $queries.AddRange([string[]]@("$($top[0]) allow", "$($top[0]) support", "$($top[0]) custom")) }
    return , (Get-AvmIssueTriageSortedUniqueString -InputObject $queries)
}

function Get-AvmIssueTriageFormDescription {
    <#
    .SYNOPSIS
        Return the reporter's text under an issue form's Description heading, without leading whitespace.
    .DESCRIPTION
        Bodies without a Description heading are returned whole, minus carriage returns and leading whitespace.
    .PARAMETER Body
        Issue body.
    .EXAMPLE
        Get-AvmIssueTriageFormDescription -Body $item['body']
    .OUTPUTS
        String.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Body)

    $text = $Body.Replace("`r", '')
    if ($text.Contains('### Description', [StringComparison]::Ordinal)) {
        $text = (Split-AvmIssueTriageString -Text (Split-AvmIssueTriageString -Text $text -Separator '### Description')[1] -Separator "`n### ")[0]
    }
    return [regex]::Replace($text, '\A\s+', '')
}

function Add-AvmIssueTriageDuplicateSearchResult {
    <#
    .SYNOPSIS
        Convert one search page into query summaries and per-issue results, excluding PRs and the target issue.
    .DESCRIPTION
        Each body excerpt is cut to limits.excerptLength code points.
    .PARAMETER PaginatedResponse
        Search responses for one query.
    .PARAMETER Query
        Query that produced the pages.
    .PARAMETER Target
        Issue being triaged, excluded from the results.
    .PARAMETER ResultList
        Result list that receives one entry per matching issue.
    .PARAMETER Configuration
        Issue triage configuration from Get-AvmIssueTriageConfiguration.
    .EXAMPLE
        Add-AvmIssueTriageDuplicateSearchResult -PaginatedResponse @($response) -Query 'diagnostic private' -Target 7593 -ResultList $ResultList -Configuration $configuration
    .OUTPUTS
        None. Adds to Results.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $PaginatedResponse,
        [Parameter(Mandatory)] [string] $Query,
        [Parameter(Mandatory)] [long] $Target,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [Collections.Generic.List[object]] $ResultList,
        [Parameter(Mandatory)] [hashtable] $Configuration
    )

    $excerptLength = [int]$Configuration['limits']['excerptLength']
    $found = [Collections.Generic.List[object]]::new()
    foreach ($page in $PaginatedResponse) {
        foreach ($item in @(Get-AvmIssueTriageJsonArrayItem -InputObject (Get-AvmIssueTriageJsonProperty -InputObject $page -Path 'items'))) {
            if ($null -ne (Get-AvmIssueTriageJsonProperty -InputObject $item -Path 'pull_request') -or $item['number'] -eq $Target) { continue }
            $found.Add([ordered]@{
                    number       = $item['number']
                    title        = Get-AvmIssueTriageJsonFallback -Value $item['title'] -Fallback ''
                    url          = $item['html_url']
                    state        = Get-AvmIssueTriageJsonFallback -Value $item['state'] -Fallback 'unknown'
                    created_at   = Get-AvmIssueTriageJsonFallback -Value $item['created_at'] -Fallback ''
                    body_excerpt = Select-AvmIssueTriageCodePointPrefix -Count $excerptLength -Text (Get-AvmIssueTriageFormDescription -Body ([string](Get-AvmIssueTriageJsonFallback -Value $item['body'] -Fallback '')))
                    query        = $Query
                })
        }
    }
    $ResultList.AddRange($found)
}

function Get-AvmIssueTriageDuplicateSearchSummary {
    <#
    .SYNOPSIS
        Summarize one query's search pages as its total count and the sorted matching issue numbers.
    .PARAMETER PaginatedResponse
        Search responses for one query.
    .PARAMETER Query
        Query that produced the pages.
    .PARAMETER Target
        Issue being triaged, excluded from the numbers.
    .EXAMPLE
        Get-AvmIssueTriageDuplicateSearchSummary -PaginatedResponse @($response) -Query 'diagnostic private' -Target 7593
    .OUTPUTS
        OrderedDictionary with query, total_count, and numbers.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $PaginatedResponse,
        [Parameter(Mandatory)] [string] $Query,
        [Parameter(Mandatory)] [long] $Target
    )

    $numbers = foreach ($page in $PaginatedResponse) {
        foreach ($item in @(Get-AvmIssueTriageJsonArrayItem -InputObject (Get-AvmIssueTriageJsonProperty -InputObject $page -Path 'items'))) {
            if ($null -eq (Get-AvmIssueTriageJsonProperty -InputObject $item -Path 'pull_request') -and $item['number'] -ne $Target) { $item['number'] }
        }
    }
    $totals = @(foreach ($page in $PaginatedResponse) { Get-AvmIssueTriageJsonFallback -Value (Get-AvmIssueTriageJsonProperty -InputObject $page -Path 'total_count') -Fallback 0 })
    return [ordered]@{
        query       = $Query
        total_count = if ($totals.Count -gt 0) { [long]($totals | Measure-Object -Maximum).Maximum } else { [long]0 }
        numbers     = Get-AvmIssueTriageSortedUniqueNumber -InputObject @($numbers)
    }
}

function Invoke-AvmIssueTriageDuplicateSearch {
    <#
    .SYNOPSIS
        Run one GitHub issue search scoped to the repository.
    .DESCRIPTION
        Throws when GitHub returns anything other than a search result object.
    .PARAMETER Repository
        Repository to search, in owner/name form.
    .PARAMETER SearchQuery
        Search terms appended after `repo:<Repository> is:issue`.
    .PARAMETER PerPage
        Results per page.
    .PARAMETER Page
        Page number to request; 0 omits the page parameter.
    .EXAMPLE
        Invoke-AvmIssueTriageDuplicateSearch -Repository Azure/bicep-registry-modules -SearchQuery 'diagnostic private' -PerPage 30
    .OUTPUTS
        OrderedDictionary with the search response.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary], [object[]])]
    param(
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [string] $SearchQuery,
        [Parameter(Mandatory)] [int] $PerPage,
        [int] $Page = 0
    )

    $arguments = @('api', '-X', 'GET', 'search/issues', '-f', "q=repo:$Repository is:issue $SearchQuery", '-f', "per_page=$PerPage")
    if ($Page -gt 0) { $arguments += @('-f', "page=$Page") }
    $response = Invoke-AvmIssueTriageGitHubCli -ArgumentList $arguments
    if ($response -isnot [Collections.IDictionary]) { throw [IO.InvalidDataException]::new('GitHub search returned an invalid response.') }
    return , $response
}
