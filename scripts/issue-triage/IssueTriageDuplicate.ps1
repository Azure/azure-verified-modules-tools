#Requires -Version 7.4

function Write-AvmTriageDuplicateFailure {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $OutputDirectory,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Repository,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $IssueNumber,
        [Parameter(Mandatory)] [string] $Message
    )

    Write-AvmTriageJsonFile -Path (Join-Path $OutputDirectory 'issue-candidate-index.json') -InputObject ([ordered]@{
            version = 1; issue_number = ConvertTo-AvmTriageNumberOrString -Value $IssueNumber; repository = $Repository
            loaded = $false; complete = $false; success = $false; errors = @($Message); query_count = 0; queries = @()
            candidate_count = 0; open_candidate_count = 0; must_compare = @(); candidates = @()
        })
}

function Get-AvmTriageDuplicateQuery {
    <#
    .SYNOPSIS
        Derive short search queries from the issue title's four longest distinctive words.
    .DESCRIPTION
        Emits every pair of those words, because GitHub search ANDs terms, plus remedy-worded
        variants of the longest word so a symptom report can find a matching feature request.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Title,
        [Parameter(Mandatory)] [Collections.Generic.HashSet[string]] $StopWordSet
    )

    $tokens = Get-AvmTriageToken -Text $Title -StopWordSet $StopWordSet
    $sorted = Get-AvmTriageStableSorted -InputObject $tokens -Comparison { param($a, $b) $b.Length.CompareTo($a.Length) }
    $top = [string[]]@($sorted | Select-Object -First 4)
    $queries = [Collections.Generic.List[string]]::new()
    if ($top.Count -ge 2) {
        for ($i = 0; $i -lt $top.Count; $i++) {
            for ($j = $i + 1; $j -lt $top.Count; $j++) { $queries.Add("$($top[$i]) $($top[$j])") }
        }
    }
    else { $queries.AddRange($top) }
    if ($top.Count -gt 0) { $queries.AddRange([string[]]@("$($top[0]) allow", "$($top[0]) support", "$($top[0]) custom")) }
    return , (Get-AvmTriageSortedString -InputObject $queries)
}

function Get-AvmTriageIssueDescription {
    <#
    .SYNOPSIS
        Return the reporter's text under an issue form's Description heading, without leading whitespace.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Body)

    $text = $Body.Replace("`r", '')
    if ($text.Contains('### Description', [StringComparison]::Ordinal)) {
        $text = (Split-AvmTriageText -Text (Split-AvmTriageText -Text $text -Separator '### Description')[1] -Separator "`n### ")[0]
    }
    return [regex]::Replace($text, '\A\s+', '')
}

function ConvertTo-AvmTriageSearchResult {
    <#
    .SYNOPSIS
        Convert one search page into query summaries and per-issue results, excluding PRs and the target issue.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Pages,
        [Parameter(Mandatory)] [string] $Query,
        [Parameter(Mandatory)] [long] $Target,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [Collections.Generic.List[object]] $Results
    )

    $found = [Collections.Generic.List[object]]::new()
    foreach ($page in $Pages) {
        foreach ($item in @(Get-AvmTriageItem -InputObject (Get-AvmTriageProperty -InputObject $page -Path 'items'))) {
            if ($null -ne (Get-AvmTriageProperty -InputObject $item -Path 'pull_request') -or $item['number'] -eq $Target) { continue }
            $found.Add([ordered]@{
                    number       = $item['number']
                    title        = Get-AvmTriageAlternative -Value $item['title'] -Fallback ''
                    url          = $item['html_url']
                    state        = Get-AvmTriageAlternative -Value $item['state'] -Fallback 'unknown'
                    created_at   = Get-AvmTriageAlternative -Value $item['created_at'] -Fallback ''
                    body_excerpt = Select-AvmTriagePrefix -Count 280 -Text (Get-AvmTriageIssueDescription -Body ([string](Get-AvmTriageAlternative -Value $item['body'] -Fallback '')))
                    query        = $Query
                })
        }
    }
    $Results.AddRange($found)
}

function Get-AvmTriageSearchSummary {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Pages,
        [Parameter(Mandatory)] [string] $Query,
        [Parameter(Mandatory)] [long] $Target
    )

    $numbers = foreach ($page in $Pages) {
        foreach ($item in @(Get-AvmTriageItem -InputObject (Get-AvmTriageProperty -InputObject $page -Path 'items'))) {
            if ($null -eq (Get-AvmTriageProperty -InputObject $item -Path 'pull_request') -and $item['number'] -ne $Target) { $item['number'] }
        }
    }
    $totals = @(foreach ($page in $Pages) { Get-AvmTriageAlternative -Value (Get-AvmTriageProperty -InputObject $page -Path 'total_count') -Fallback 0 })
    return [ordered]@{
        query       = $Query
        total_count = if ($totals.Count -gt 0) { [long]($totals | Measure-Object -Maximum).Maximum } else { [long]0 }
        numbers     = Get-AvmTriageSortedNumber -InputObject @($numbers)
    }
}

function Invoke-AvmTriageIssueSearch {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [string] $Terms,
        [Parameter(Mandatory)] [int] $PerPage,
        [int] $Page = 0
    )

    $arguments = @('api', '-X', 'GET', 'search/issues', '-f', "q=repo:$Repository is:issue $Terms", '-f', "per_page=$PerPage")
    if ($Page -gt 0) { $arguments += @('-f', "page=$Page") }
    $response = Invoke-AvmTriageGitHub -ArgumentList $arguments
    if ($response -isnot [Collections.IDictionary]) { throw [IO.InvalidDataException]::new('GitHub search returned an invalid response.') }
    return , $response
}

function Save-AvmTriageDuplicateEvidence {
    <#
    .SYNOPSIS
        Prefetch likely duplicate issues and write issue-candidate-index.json.
    .DESCRIPTION
        Runs title-derived searches, scoped to the module when it is known, and one search for
        every issue that names the module path. Scores each candidate by word overlap. Writes a
        failure contract first and records failed searches as incomplete evidence.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Repository,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $IssueNumber,
        [Parameter(Mandatory)] [string] $OutputDirectory,
        [Parameter(Mandatory)] [hashtable] $Configuration,
        [Parameter(Mandatory)] [hashtable] $Cache
    )

    $modulePath = Get-AvmTriageResolvedModulePath -OutputDirectory $OutputDirectory
    $moduleQuery = if ($modulePath) { "`"$modulePath`"" } else { '' }
    if (-not (Test-AvmTriageRepositoryAndIssue -Repository $Repository -IssueNumber $IssueNumber)) {
        Write-AvmTriageDuplicateFailure -OutputDirectory $OutputDirectory -Repository $Repository -IssueNumber $IssueNumber -Message 'invalid repository or issue number'
        return
    }
    Write-AvmTriageDuplicateFailure -OutputDirectory $OutputDirectory -Repository $Repository -IssueNumber $IssueNumber -Message 'duplicate prefetch step did not finish'

    $errors = [Collections.Generic.List[string]]::new()
    $results = [Collections.Generic.List[object]]::new()
    $queries = [Collections.Generic.List[object]]::new()
    $target = [long]$IssueNumber
    $limits = $Configuration['duplicates']
    $stopWords = $Configuration['StopWordSet']
    try { $issue = Get-AvmTriageIssue -Repository $Repository -IssueNumber $IssueNumber -Cache $Cache }
    catch {
        $issue = [ordered]@{ title = ''; body = '' }
        Add-AvmTriageError -ErrorLog $errors -ErrorRecord $_ -Message "issue metadata: gh api fetch failed for issue #$IssueNumber"
    }
    try {
        $terms = Get-AvmTriageDuplicateQuery -Title ([string](Get-AvmTriageAlternative -Value $issue['title'] -Fallback '')) -StopWordSet $stopWords
    }
    catch {
        $terms = [string[]]@()
        Add-AvmTriageError -ErrorLog $errors -ErrorRecord $_ -Message 'query derivation: jq processing failed'
    }

    $queryCount = 0
    foreach ($term in $terms) {
        if (-not $term) { continue }
        $query = $term
        if ($moduleQuery -and $query -cnotmatch ' (allow|support|custom)$') { $query = "$moduleQuery $query" }
        $queryCount++
        try {
            $response = Invoke-AvmTriageIssueSearch -Repository $Repository -Terms $query -PerPage 30
            try { $queries.Add((Get-AvmTriageSearchSummary -Pages @($response) -Query $query -Target $target)) }
            catch { Add-AvmTriageError -ErrorLog $errors -ErrorRecord $_ -Message "search: jq summary failed for query [$query]" }
            try { ConvertTo-AvmTriageSearchResult -Pages @($response) -Query $query -Target $target -Results $results }
            catch { Add-AvmTriageError -ErrorLog $errors -ErrorRecord $_ -Message "search: jq extraction failed for query [$query]" }
        }
        catch {
            Add-AvmTriageError -ErrorLog $errors -ErrorRecord $_ -Message "search: gh api failed for query [$query]"
        }
        Start-Sleep -Seconds $limits['searchDelaySeconds']
    }

    if ($moduleQuery) {
        $queryCount++
        $pages = [Collections.Generic.List[object]]::new()
        $collected = 0
        $total = 0
        for ($page = 1; $page -le $limits['modulePages']; $page++) {
            try { $pages.Add((Invoke-AvmTriageIssueSearch -Repository $Repository -Terms $moduleQuery -PerPage 100 -Page $page)) }
            catch {
                Add-AvmTriageError -ErrorLog $errors -ErrorRecord $_ -Message "search: gh api failed for module query page $page"
                break
            }
            $collected = (@($pages | ForEach-Object { @(Get-AvmTriageItem -InputObject $_['items']).Count }) | Measure-Object -Sum).Sum
            $total = (@($pages | ForEach-Object { Get-AvmTriageAlternative -Value $_['total_count'] -Fallback 0 }) | Measure-Object -Maximum).Maximum
            if ($collected -ge $total) { break }
            Start-Sleep -Seconds $limits['searchDelaySeconds']
        }
        if ($collected -lt $total) {
            Add-AvmTriageError -ErrorLog $errors -Message "search: module query returned $collected of $total results"
        }
        try { $queries.Add((Get-AvmTriageSearchSummary -Pages $pages.ToArray() -Query $moduleQuery -Target $target)) }
        catch { Add-AvmTriageError -ErrorLog $errors -ErrorRecord $_ -Message 'search: jq summary failed for module query' }
        try { ConvertTo-AvmTriageSearchResult -Pages $pages.ToArray() -Query $moduleQuery -Target $target -Results $results }
        catch { Add-AvmTriageError -ErrorLog $errors -ErrorRecord $_ -Message 'search: jq extraction failed for module query' }
    }

    try {
        $complete = $errors.Count -eq 0
        $moduleTokens = Get-AvmTriageToken -Text $moduleQuery -StopWordSet $stopWords
        $titleTokens = Get-AvmTriageDifference -Right $moduleTokens -Left (Get-AvmTriageToken -StopWordSet $stopWords `
                -Text ([string](Get-AvmTriageAlternative -Value $issue['title'] -Fallback '')))
        $bodyTokens = Get-AvmTriageDifference -Right $moduleTokens -Left (Get-AvmTriageToken -StopWordSet $stopWords -Text (Get-AvmTriageIssueProse `
                    -Text ([string](Get-AvmTriageAlternative -Value $issue['body'] -Fallback '')) -Boilerplate $Configuration['issueFormBoilerplate']))
        $groups = [Collections.Generic.SortedDictionary[long, Collections.Generic.List[object]]]::new()
        foreach ($result in $results) {
            $number = [long]$result['number']
            if (-not $groups.ContainsKey($number)) { $groups[$number] = [Collections.Generic.List[object]]::new() }
            $groups[$number].Add($result)
        }
        $candidates = [Collections.Generic.List[object]]::new()
        foreach ($group in $groups.Values) {
            $first = $group[0]
            $candidateTitle = Get-AvmTriageToken -Text ([string]$first['title']) -StopWordSet $stopWords
            $candidateBody = Get-AvmTriageToken -Text ([string]$first['body_excerpt']) -StopWordSet $stopWords
            $titleTitle = Get-AvmTriageOverlap -Left $titleTokens -Right $candidateTitle
            $titleBody = Get-AvmTriageOverlap -Left $titleTokens -Right $candidateBody
            $bodyTitle = Get-AvmTriageOverlap -Left $bodyTokens -Right $candidateTitle
            $sameModule = $moduleQuery -ne '' -and @($group | Where-Object { $_['query'] -ceq $moduleQuery }).Count -gt 0
            $score = $titleTitle.Count * 5 + $titleBody.Count * 3 + $bodyTitle.Count * 2 + $(if ($sameModule) { $limits['sameModuleBoost'] } else { 0 })
            $candidates.Add([ordered]@{
                    number            = $first['number']
                    title             = $first['title']
                    url               = $first['url']
                    state             = $first['state']
                    created_at        = $first['created_at']
                    body_excerpt      = $first['body_excerpt']
                    matched_queries   = Get-AvmTriageSortedString -InputObject @($group | ForEach-Object { $_['query'] })
                    same_module       = $sameModule
                    lexical_relevance = [ordered]@{
                        version = 1
                        score   = [long]$score
                        signals = [ordered]@{
                            issue_title_to_candidate_title = [string[]]@($titleTitle | Select-Object -First 10)
                            issue_title_to_candidate_body  = [string[]]@($titleBody | Select-Object -First 10)
                            issue_body_to_candidate_title  = [string[]]@($bodyTitle | Select-Object -First 10)
                        }
                    }
                })
        }
        $openNumbers = @($candidates | Where-Object { $_['state'] -ceq 'open' })
        $strong = Get-AvmTriageStableSorted -InputObject @($candidates | Where-Object { $_['lexical_relevance']['score'] -ge $limits['mustCompareScore'] }) -Comparison {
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
            errors               = Get-AvmTriageErrorLine -ErrorLog $errors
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
        Write-AvmTriageDuplicateFailure -OutputDirectory $OutputDirectory -Repository $Repository -IssueNumber $IssueNumber -Message 'duplicate index generation failed'
        return
    }
    $indexPath = Join-Path $OutputDirectory 'issue-candidate-index.json'
    Write-AvmTriageJsonFile -Path $indexPath -InputObject $index
    Write-Host "Duplicate candidate prefetch: queries=$queryCount, index=$indexPath, complete=$($complete.ToString().ToLowerInvariant())"
}
