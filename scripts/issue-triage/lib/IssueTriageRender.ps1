#Requires -Version 7.4

$script:AvmIssueTriageAuditFallback = '- Prefetched duplicate searches: the deterministic duplicate index did not load, so no prefetched search record is available for this run. Do not close this issue as a duplicate in this run.'
$script:AvmIssueTriageStatusFallback = '- **PR-evidence and screening status:** the deterministic PR evidence contracts did not pass, so screening counts and candidate numbers are unavailable for this run. Confirmed-fix closure and PR linking were skipped; duplicate-closure decisions are unaffected.'

function Test-AvmIssueTriageJsonType {
    <#
    .SYNOPSIS
        Test a parsed JSON value against a jq type name.
    .PARAMETER Value
        Parsed JSON value to test.
    .PARAMETER Type
        jq type name: object, array, string, number, or boolean.
    .EXAMPLE
        Test-AvmIssueTriageJsonType -Value $index['queries'] -Type array
    .OUTPUTS
        Boolean.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()] [object] $Value, [Parameter(Mandatory)] [ValidateSet('object', 'array', 'string', 'number', 'boolean')] [string] $Type)

    switch ($Type) {
        'object' { return $Value -is [Collections.IDictionary] }
        'array' { return $Value -is [Collections.Generic.List[object]] }
        'string' { return $Value -is [string] }
        'number' { return $Value -is [long] -or $Value -is [double] }
        'boolean' { return $Value -is [bool] }
    }
    return $false
}

function Test-AvmIssueTriageJsonTrue {
    <#
    .SYNOPSIS
        Test whether a value is the JSON boolean true, like jq `== true`.
    .PARAMETER Value
        Parsed JSON value to test.
    .EXAMPLE
        Test-AvmIssueTriageJsonTrue -Value $status['complete']
    .OUTPUTS
        Boolean.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()] [object] $Value)

    return $Value -is [bool] -and $Value
}

function Test-AvmIssueTriageJsonNumberEqual {
    <#
    .SYNOPSIS
        Apply jq `==` where the right side is a number.
    .PARAMETER Value
        Parsed JSON value to compare.
    .PARAMETER Expected
        Number to compare against.
    .EXAMPLE
        Test-AvmIssueTriageJsonNumberEqual -Value $index['version'] -Expected 1
    .OUTPUTS
        Boolean.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()] [object] $Value, [Parameter(Mandatory)] [double] $Expected)

    return (Test-AvmIssueTriageJsonType -Value $Value -Type number) -and [double]$Value -eq $Expected
}

function Test-AvmIssueTriageJsonEmptyArray {
    <#
    .SYNOPSIS
        Test whether a value is an empty JSON array, like jq `== []`.
    .PARAMETER Value
        Parsed JSON value to test.
    .EXAMPLE
        Test-AvmIssueTriageJsonEmptyArray -Value $index['errors']
    .OUTPUTS
        Boolean.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()] [object] $Value)

    return (Test-AvmIssueTriageJsonType -Value $Value -Type array) -and $Value.Count -eq 0
}

function Get-AvmIssueTriageJsonLength {
    <#
    .SYNOPSIS
        Apply jq `length` to arrays, objects, strings, and null.
    .DESCRIPTION
        Strings are measured in code points. Other types throw, as jq does.
    .PARAMETER Value
        Parsed JSON value to measure.
    .EXAMPLE
        Get-AvmIssueTriageJsonLength -Value $entry['sources']
    .OUTPUTS
        Integer length.
    #>
    [CmdletBinding()]
    [OutputType([long], [int])]
    param([AllowNull()] [object] $Value)

    if ($null -eq $Value) { return 0 }
    if ($Value -is [string]) { return Measure-AvmIssueTriageCodePoint -Text $Value }
    if ($Value -is [Collections.ICollection]) { return $Value.Count }
    throw [IO.InvalidDataException]::new("Cannot take the length of $($Value.GetType().Name).")
}

function ConvertTo-AvmIssueTriageSortedNumberJson {
    <#
    .SYNOPSIS
        Return jq `unique | sort` of the numbers in an array, failing on any non-number.
    .PARAMETER InputObject
        Array of scalars to sort and deduplicate.
    .EXAMPLE
        ConvertTo-AvmIssueTriageSortedNumberJson -InputObject @(62, 50, 62)
    .OUTPUTS
        String with the compact JSON array.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()] [object] $InputObject)

    $sorted = Get-AvmIssueTriageStableSortedItem -InputObject @(Get-AvmIssueTriageJsonArrayItem -InputObject $InputObject) -Comparison { param($a, $b) Compare-AvmIssueTriageJsonScalar $a $b }
    $unique = [Collections.Generic.List[object]]::new()
    foreach ($value in $sorted) {
        if ($value -is [Collections.ICollection] -and $value -isnot [string]) { throw [IO.InvalidDataException]::new('Expected scalar values.') }
        if ($unique.Count -eq 0 -or (Compare-AvmIssueTriageJsonScalar $unique[$unique.Count - 1] $value) -ne 0) { $unique.Add($value) }
    }
    return ConvertTo-AvmIssueTriageJson -InputObject $unique -Compress
}

function Test-AvmIssueTriageDuplicateIndexContract {
    <#
    .SYNOPSIS
        Validate the duplicate index contract before its audit block is rendered.
    .DESCRIPTION
        Any evaluation error counts as a failed contract. Excerpts may not exceed limits.excerptLength code points.
    .PARAMETER Index
        Parsed issue-candidate-index.json.
    .PARAMETER Configuration
        Issue triage configuration from Get-AvmIssueTriageConfiguration.
    .EXAMPLE
        Test-AvmIssueTriageDuplicateIndexContract -Index $duplicates -Configuration $configuration
    .OUTPUTS
        Boolean.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()] [object] $Index, [Parameter(Mandatory)] [hashtable] $Configuration)

    $excerptLength = [int]$Configuration['limits']['excerptLength']
    try {
        if (-not (Test-AvmIssueTriageJsonType -Value $Index -Type object)) { return $false }
        $get = { param($Name) Get-AvmIssueTriageJsonProperty -InputObject $Index -Path $Name }
        if (-not ((Test-AvmIssueTriageJsonTrue (& $get 'loaded')) -and (Test-AvmIssueTriageJsonTrue (& $get 'complete')) -and (Test-AvmIssueTriageJsonTrue (& $get 'success')))) { return $false }
        if (-not (Test-AvmIssueTriageJsonEmptyArray (& $get 'errors')) -or -not (Test-AvmIssueTriageJsonNumberEqual (& $get 'version') 1)) { return $false }
        foreach ($pair in @(@('query_count', 'number'), @('queries', 'array'), @('candidate_count', 'number'), @('candidates', 'array'),
                @('open_candidate_count', 'number'), @('must_compare', 'array'))) {
            if (-not (Test-AvmIssueTriageJsonType -Value (& $get $pair[0]) -Type $pair[1])) { return $false }
        }
        $candidates = $Index['candidates']
        $numbers = @($candidates | ForEach-Object { Get-AvmIssueTriageJsonProperty -InputObject $_ -Path 'number' })
        $numberKeys = [Collections.Generic.HashSet[string]]::new([string[]]@($numbers | ForEach-Object { ConvertTo-AvmIssueTriageJson -InputObject $_ -Compress }), [StringComparer]::Ordinal)
        foreach ($value in $Index['must_compare']) {
            if (-not $numberKeys.Contains((ConvertTo-AvmIssueTriageJson -InputObject $value -Compress))) { return $false }
        }
        if ([double]$Index['query_count'] -ne $Index['queries'].Count -or [double]$Index['candidate_count'] -ne $candidates.Count) { return $false }
        $open = @($candidates | Where-Object { (Get-AvmIssueTriageJsonProperty -InputObject $_ -Path 'state') -ceq 'open' }).Count
        if ([double]$Index['open_candidate_count'] -ne $open -or $numberKeys.Count -ne [double]$Index['candidate_count']) { return $false }
        foreach ($query in $Index['queries']) {
            if (-not ((Test-AvmIssueTriageJsonType (Get-AvmIssueTriageJsonProperty -InputObject $query -Path 'query') string) -and
                    (Test-AvmIssueTriageJsonType (Get-AvmIssueTriageJsonProperty -InputObject $query -Path 'numbers') array))) { return $false }
        }
        foreach ($candidate in $candidates) {
            $value = { param($Name) Get-AvmIssueTriageJsonProperty -InputObject $candidate -Path $Name }
            if (-not (Test-AvmIssueTriageJsonType (& $value 'number') number)) { return $false }
            foreach ($name in @('title', 'state', 'created_at', 'url', 'body_excerpt')) {
                if (-not (Test-AvmIssueTriageJsonType (& $value $name) string)) { return $false }
            }
            if ((Measure-AvmIssueTriageCodePoint -Text $candidate['body_excerpt']) -gt $excerptLength) { return $false }
            if (-not (Test-AvmIssueTriageJsonType (& $value 'matched_queries') array) -or $candidate['matched_queries'].Count -eq 0) { return $false }
            if (-not (Test-AvmIssueTriageJsonType (Get-AvmIssueTriageJsonProperty -InputObject $candidate -Path 'lexical_relevance', 'score') number)) { return $false }
            if (-not (Test-AvmIssueTriageJsonType (Get-AvmIssueTriageJsonProperty -InputObject $candidate -Path 'lexical_relevance', 'signals') object)) { return $false }
        }
        return $true
    }
    catch {
        Write-Verbose "Duplicate index contract evaluation failed: $($_.Exception.Message)"
        return $false
    }
}

function Test-AvmIssueTriagePullRequestStatusContract {
    <#
    .SYNOPSIS
        Validate the PR candidate status contract before the screening status line is rendered.
    .DESCRIPTION
        Any evaluation error counts as a failed contract.
    .PARAMETER Status
        Parsed pr-candidate-status.json.
    .EXAMPLE
        Test-AvmIssueTriagePullRequestStatusContract -Status $status
    .OUTPUTS
        Boolean.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()] [object] $Status)

    try {
        if (-not (Test-AvmIssueTriageJsonType -Value $Status -Type object)) { return $false }
        $get = { param($Name) Get-AvmIssueTriageJsonProperty -InputObject $Status -Path $Name }
        if (-not ((Test-AvmIssueTriageJsonTrue (& $get 'loaded')) -and (Test-AvmIssueTriageJsonTrue (& $get 'complete')) -and (Test-AvmIssueTriageJsonTrue (& $get 'success')))) { return $false }
        if (-not (Test-AvmIssueTriageJsonEmptyArray (& $get 'errors'))) { return $false }
        foreach ($name in @('candidate_count', 'open_inventory_count', 'merged_inventory_count')) {
            if (-not (Test-AvmIssueTriageJsonType (& $get $name) number)) { return $false }
        }
        foreach ($prefix in @('', 'exact_', 'timeline_', 'commit_')) {
            if (-not (Test-AvmIssueTriageJsonType (& $get "${prefix}required_inspection_count") number)) { return $false }
            if (-not (Test-AvmIssueTriageJsonType (& $get "${prefix}required_inspection_numbers") array)) { return $false }
        }
        foreach ($prefix in @('', 'exact_', 'timeline_', 'commit_')) {
            if ([double]$Status["${prefix}required_inspection_count"] -ne $Status["${prefix}required_inspection_numbers"].Count) { return $false }
        }
        $union = @($Status['exact_required_inspection_numbers']) + @($Status['timeline_required_inspection_numbers']) + @($Status['commit_required_inspection_numbers'])
        if ((ConvertTo-AvmIssueTriageJson -InputObject $Status['required_inspection_numbers'] -Compress) -cne (ConvertTo-AvmIssueTriageSortedNumberJson -InputObject $union)) { return $false }
        $candidateCount = [double]$Status['candidate_count']
        foreach ($name in @('required_inspection_count', 'open_inventory_count', 'merged_inventory_count')) {
            if ([double]$Status[$name] -gt $candidateCount) { return $false }
        }
        return (Test-AvmIssueTriageJsonType (& $get 'screening_index_path') string) -and (Test-AvmIssueTriageJsonNumberEqual (& $get 'index_version') 1)
    }
    catch {
        Write-Verbose "PR status contract evaluation failed: $($_.Exception.Message)"
        return $false
    }
}

function Test-AvmIssueTriagePullRequestIndexContract {
    <#
    .SYNOPSIS
        Validate the PR screening index contract before the screening status line is rendered.
    .DESCRIPTION
        Any evaluation error counts as a failed contract.
        Excerpts and file lists may not exceed limits.excerptLength and limits.fileNameCount.
    .PARAMETER Index
        Parsed pr-candidate-screening-index.json.
    .PARAMETER Configuration
        Issue triage configuration from Get-AvmIssueTriageConfiguration.
    .EXAMPLE
        Test-AvmIssueTriagePullRequestIndexContract -Index $index -Configuration $configuration
    .OUTPUTS
        Boolean.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()] [object] $Index, [Parameter(Mandatory)] [hashtable] $Configuration)

    $excerptLength = [int]$Configuration['limits']['excerptLength']
    $fileNameCount = [int]$Configuration['limits']['fileNameCount']
    try {
        if (-not (Test-AvmIssueTriageJsonType -Value $Index -Type object)) { return $false }
        $get = { param($Name) Get-AvmIssueTriageJsonProperty -InputObject $Index -Path $Name }
        if (-not ((Test-AvmIssueTriageJsonTrue (& $get 'loaded')) -and (Test-AvmIssueTriageJsonTrue (& $get 'complete')) -and (Test-AvmIssueTriageJsonTrue (& $get 'success')))) { return $false }
        if (-not (Test-AvmIssueTriageJsonEmptyArray (& $get 'errors')) -or -not (Test-AvmIssueTriageJsonNumberEqual (& $get 'version') 1)) { return $false }
        foreach ($pair in @(@('candidate_count', 'number'), @('open_inventory_count', 'number'), @('required_inspection_count', 'number'),
                @('required_inspection_numbers', 'array'), @('required_inspection', 'array'), @('open_inventory_screening', 'array'))) {
            if (-not (Test-AvmIssueTriageJsonType -Value (& $get $pair[0]) -Type $pair[1])) { return $false }
        }
        $required = $Index['required_inspection']
        $screening = $Index['open_inventory_screening']
        if ([double]$Index['required_inspection_count'] -ne $required.Count) { return $false }
        $requiredNumbers = @($required | ForEach-Object { Get-AvmIssueTriageJsonProperty -InputObject $_ -Path 'number' })
        if ((ConvertTo-AvmIssueTriageJson -InputObject $Index['required_inspection_numbers'] -Compress) -cne (ConvertTo-AvmIssueTriageSortedNumberJson -InputObject $requiredNumbers)) { return $false }
        $all = @($required) + @($screening)
        $numbers = @($all | ForEach-Object { Get-AvmIssueTriageJsonProperty -InputObject $_ -Path 'number' })
        $candidateCount = [double]$Index['candidate_count']
        if ($numbers.Count -ne $candidateCount) { return $false }
        if ((ConvertFrom-AvmIssueTriageJson -Json (ConvertTo-AvmIssueTriageSortedNumberJson -InputObject $numbers)).Count -ne $candidateCount) { return $false }
        $openCount = @($all | Where-Object { Test-AvmIssueTriageJsonTruthy (Get-AvmIssueTriageJsonProperty -InputObject $_ -Path 'open_inventory') }).Count
        $mergedCount = @($all | Where-Object { Test-AvmIssueTriageJsonTruthy (Get-AvmIssueTriageJsonProperty -InputObject $_ -Path 'merged_inventory') }).Count
        if ($openCount -ne [double]$Index['open_inventory_count']) { return $false }
        if (-not (Test-AvmIssueTriageJsonNumberEqual $Index['merged_inventory_count'] $mergedCount)) { return $false }
        foreach ($entry in $required) {
            if (@(Get-AvmIssueTriageJsonArrayItem -InputObject $entry['sources'] | Where-Object { $_ -cne 'open_pr_inventory' -and $_ -cne 'merged_pr_inventory' }).Count -eq 0) { return $false }
        }
        foreach ($entry in $screening) {
            $sources = @(Get-AvmIssueTriageJsonArrayItem -InputObject $entry['sources'])
            if ((Get-AvmIssueTriageJsonLength $entry['sources']) -le 0) { return $false }
            if (@($sources | Where-Object { $_ -cne 'open_pr_inventory' -and $_ -cne 'merged_pr_inventory' }).Count -gt 0) { return $false }
            if (-not ((Test-AvmIssueTriageJsonTruthy $entry['open_inventory']) -or (Test-AvmIssueTriageJsonTruthy $entry['merged_inventory']))) { return $false }
        }
        foreach ($entry in $all) {
            $value = { param($Name) Get-AvmIssueTriageJsonProperty -InputObject $entry -Path $Name }
            $types = [ordered]@{
                number = 'number'; title = 'string'; sources = 'array'; url = 'string'; state = 'string'; draft = 'boolean'
                merged = 'boolean'; body_excerpt = 'string'; file_names = 'array'; file_names_truncated = 'boolean'
                open_inventory = 'boolean'; merged_inventory = 'boolean'
            }
            foreach ($name in $types.Keys) { if (-not (Test-AvmIssueTriageJsonType (& $value $name) $types[$name])) { return $false } }
            if ((Measure-AvmIssueTriageCodePoint -Text $entry['body_excerpt']) -gt $excerptLength -or $entry['file_names'].Count -gt $fileNameCount) { return $false }
            if (-not (Test-AvmIssueTriageJsonType (Get-AvmIssueTriageJsonProperty -InputObject $entry -Path 'lexical_relevance', 'score') number)) { return $false }
            if (-not (Test-AvmIssueTriageJsonType (Get-AvmIssueTriageJsonProperty -InputObject $entry -Path 'lexical_relevance', 'plausible') boolean)) { return $false }
            if (-not (Test-AvmIssueTriageJsonType (Get-AvmIssueTriageJsonProperty -InputObject $entry -Path 'lexical_relevance', 'signals') object)) { return $false }
        }
        return $true
    }
    catch {
        Write-Verbose "PR index contract evaluation failed: $($_.Exception.Message)"
        return $false
    }
}

function Test-AvmIssueTriagePullRequestEvidenceAgreement {
    <#
    .SYNOPSIS
        Test that the PR status and screening index agree on every shared count and number list.
    .PARAMETER Status
        Parsed pr-candidate-status.json.
    .PARAMETER Index
        Parsed pr-candidate-screening-index.json.
    .EXAMPLE
        Test-AvmIssueTriagePullRequestEvidenceAgreement -Status $status -Index $index
    .OUTPUTS
        Boolean.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)] [Collections.IDictionary] $Status, [Parameter(Mandatory)] [Collections.IDictionary] $Index)

    foreach ($name in @('candidate_count', 'open_inventory_count', 'merged_inventory_count', 'required_inspection_count', 'required_inspection_numbers')) {
        $left = ConvertTo-AvmIssueTriageJson -InputObject (Get-AvmIssueTriageJsonProperty -InputObject $Status -Path $name) -Compress -SortKeys
        $right = ConvertTo-AvmIssueTriageJson -InputObject (Get-AvmIssueTriageJsonProperty -InputObject $Index -Path $name) -Compress -SortKeys
        if ($left -cne $right) { return $false }
    }
    return $true
}

function Format-AvmIssueTriageAuditBlock {
    <#
    .SYNOPSIS
        Render the duplicate-search audit lines that the agent pastes into its comment.
    .DESCRIPTION
        A query with more than limits.auditNumberCount results lists that many newest numbers and counts the rest as older.
    .PARAMETER Index
        Parsed issue-candidate-index.json that passed its contract.
    .PARAMETER Configuration
        Issue triage configuration from Get-AvmIssueTriageConfiguration.
    .EXAMPLE
        Format-AvmIssueTriageAuditBlock -Index $duplicates -Configuration $configuration
    .OUTPUTS
        String with Markdown list lines, ending in a newline.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [Collections.IDictionary] $Index, [Parameter(Mandatory)] [hashtable] $Configuration)

    $numberCount = [int]$Configuration['limits']['auditNumberCount']
    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add('- Prefetched duplicate searches (from `issue-candidate-index.json`):')
    foreach ($query in $Index['queries']) {
        $numbers = @(Get-AvmIssueTriageJsonArrayItem -InputObject (Get-AvmIssueTriageJsonFallback -Value $query['numbers'] -Fallback @()))
        $rendered = if ($numbers.Count -eq 0) { 'no results' }
        elseif ($numbers.Count -gt $numberCount) {
            $newest = Get-AvmIssueTriageStableSortedItem -InputObject $numbers -Comparison { param($a, $b) Compare-AvmIssueTriageJsonScalar $b $a }
            (@($newest | Select-Object -First $numberCount | ForEach-Object { '`#' + (ConvertTo-AvmIssueTriageJson -InputObject $_) + '`' }) -join ', ') +
            ", and $($numbers.Count - $numberCount) older (all listed in ``issue-candidate-index.json``)"
        }
        else { @($numbers | ForEach-Object { '`#' + (ConvertTo-AvmIssueTriageJson -InputObject $_) + '`' }) -join ', ' }
        $lines.Add('  - `' + [string](Get-AvmIssueTriageJsonFallback -Value $query['query'] -Fallback '') + '` ' + [char]0x2192 + ' ' + $rendered)
    }
    $mustCompare = @(Get-AvmIssueTriageJsonArrayItem -InputObject (Get-AvmIssueTriageJsonFallback -Value $Index['must_compare'] -Fallback @()))
    $list = if ($mustCompare.Count -eq 0) { 'none' } else { @($mustCompare | ForEach-Object { '#' + (ConvertTo-AvmIssueTriageJson -InputObject $_) }) -join ', ' }
    $lines.Add("- Candidates requiring explicit comparison: $list")
    return (($lines -join "`n") + "`n")
}

function Format-AvmIssueTriageScreeningStatus {
    <#
    .SYNOPSIS
        Render the PR screening status line that the agent pastes into its comment.
    .PARAMETER Status
        Parsed pr-candidate-status.json that passed its contract.
    .PARAMETER Index
        Parsed pr-candidate-screening-index.json that passed its contract.
    .EXAMPLE
        Format-AvmIssueTriageScreeningStatus -Status $status -Index $index
    .OUTPUTS
        String with one Markdown list item, ending in a newline.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [Collections.IDictionary] $Status, [Parameter(Mandatory)] [Collections.IDictionary] $Index)

    $numberList = {
        param($Values)
        $items = @(Get-AvmIssueTriageJsonArrayItem -InputObject $Values)
        if ($items.Count -eq 0) { return 'none' }
        $sorted = Get-AvmIssueTriageStableSortedItem -InputObject $items -Comparison { param($a, $b) Compare-AvmIssueTriageJsonScalar $a $b }
        return (@($sorted | ForEach-Object { '`#' + (ConvertTo-AvmIssueTriageJson -InputObject $_) + '`' }) -join ', ')
    }
    $plausible = ConvertFrom-AvmIssueTriageJson -Json (ConvertTo-AvmIssueTriageSortedNumberJson -InputObject @($Index['open_inventory_screening'] |
                Where-Object { Test-AvmIssueTriageJsonTrue (Get-AvmIssueTriageJsonProperty -InputObject $_ -Path 'lexical_relevance', 'plausible') } |
                ForEach-Object { $_['number'] }))
    $text = { param($Value) ConvertTo-AvmIssueTriageJson -InputObject $Value }
    $line = '- **PR-evidence and screening status:** `candidate_count`: ' + (& $text $Index['candidate_count']) + ', '
    $line += '`open_inventory_count`: ' + (& $text $Index['open_inventory_count'])
    $modulePath = Get-AvmIssueTriageJsonFallback -Value (Get-AvmIssueTriageJsonProperty -InputObject $Status -Path 'module_path') -Fallback $null
    if ($null -ne $modulePath) {
        $total = Get-AvmIssueTriageJsonFallback -Value (Get-AvmIssueTriageJsonProperty -InputObject $Status -Path 'open_pr_total') -Fallback 0
        $modulePathText = if ($modulePath -is [string]) { $modulePath } else { ConvertTo-AvmIssueTriageJson -InputObject $modulePath -Compress }
        $line += ' (of ' + (& $text $total) + ' open PRs, scoped to `' + $modulePathText + '`)'
    }
    $line += ', `merged_inventory_count`: ' + (& $text $Index['merged_inventory_count']) + ', '
    $line += '`required_inspection_count`: ' + (& $text $Index['required_inspection_count']) + '. '
    $line += 'Required inspection: ' + (& $numberList $Index['required_inspection_numbers']) + '. '
    $line += 'Lexically plausible (full inspection mandatory): ' + (& $numberList $plausible) + '. '
    $line += 'Direct status/index parses succeeded and all count/inspection invariants passed.'
    return "$line`n"
}

function Save-AvmIssueTriageEvidenceBlock {
    <#
    .SYNOPSIS
        Validate the prefetched evidence contracts and render triage-audit-block.md and triage-screening-status.md.
    .DESCRIPTION
        Writes pr-evidence-validation.json as invalid first and marks it valid only after every
        PR contract passes. Any failed contract renders a fixed fallback line instead of counts.
    .PARAMETER OutputDirectory
        Directory that holds the prefetched evidence and receives the rendered blocks.
    .PARAMETER Configuration
        Issue triage configuration from Get-AvmIssueTriageConfiguration.
    .EXAMPLE
        Save-AvmIssueTriageEvidenceBlock -OutputDirectory /tmp/gh-aw/agent -Configuration $configuration
    .OUTPUTS
        None. Writes triage-audit-block.md, triage-screening-status.md, and pr-evidence-validation.json.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([void])]
    param([Parameter(Mandatory)] [string] $OutputDirectory, [Parameter(Mandatory)] [hashtable] $Configuration)

    if (-not $PSCmdlet.ShouldProcess($OutputDirectory, 'Write rendered evidence blocks')) { return }
    $validationPath = Join-Path -Path $OutputDirectory -ChildPath 'pr-evidence-validation.json'
    $auditPath = Join-Path -Path $OutputDirectory -ChildPath 'triage-audit-block.md'
    $statusPath = Join-Path -Path $OutputDirectory -ChildPath 'triage-screening-status.md'
    Write-AvmIssueTriageTextFile -Path $validationPath -Content "{`"valid`":false}`n"
    $fallback = {
        param([string] $Path, [string] $Text, [string] $Reason)
        Write-AvmIssueTriageTextFile -Path $Path -Content "$Text`n"
        Write-Host "render: $Reason; wrote fallback line to $Path"
    }

    $duplicates = Read-AvmIssueTriageJsonFile -Path (Join-Path -Path $OutputDirectory -ChildPath 'issue-candidate-index.json')
    if ($null -eq $duplicates) { & $fallback $auditPath $script:AvmIssueTriageAuditFallback 'duplicate index missing or empty' }
    elseif (-not (Test-AvmIssueTriageDuplicateIndexContract -Index $duplicates -Configuration $Configuration)) { & $fallback $auditPath $script:AvmIssueTriageAuditFallback 'duplicate index failed its contract' }
    else {
        try {
            Write-AvmIssueTriageTextFile -Path $auditPath -Content (Format-AvmIssueTriageAuditBlock -Index $duplicates -Configuration $Configuration)
            Write-Host "Audit block rendered -> $auditPath"
        }
        catch { & $fallback $auditPath $script:AvmIssueTriageAuditFallback 'audit render failed' }
    }

    $status = Read-AvmIssueTriageJsonFile -Path (Join-Path -Path $OutputDirectory -ChildPath 'pr-candidate-status.json')
    $index = Read-AvmIssueTriageJsonFile -Path (Join-Path -Path $OutputDirectory -ChildPath 'pr-candidate-screening-index.json')
    if ($null -eq $status -or $null -eq $index) { & $fallback $statusPath $script:AvmIssueTriageStatusFallback 'PR status or screening index missing or empty'; return }
    if (-not (Test-AvmIssueTriagePullRequestStatusContract -Status $status)) { & $fallback $statusPath $script:AvmIssueTriageStatusFallback 'PR status failed its contract'; return }
    if (-not (Test-AvmIssueTriagePullRequestIndexContract -Index $index -Configuration $Configuration)) { & $fallback $statusPath $script:AvmIssueTriageStatusFallback 'PR screening index failed its contract'; return }
    if (-not (Test-AvmIssueTriagePullRequestEvidenceAgreement -Status $status -Index $index)) {
        & $fallback $statusPath $script:AvmIssueTriageStatusFallback 'PR status and screening index disagree on counts'
        return
    }
    try { $line = Format-AvmIssueTriageScreeningStatus -Status $status -Index $index }
    catch { & $fallback $statusPath $script:AvmIssueTriageStatusFallback 'status render failed'; return }
    Write-AvmIssueTriageTextFile -Path $statusPath -Content $line
    Write-Host "Screening status rendered -> $statusPath"
    Write-Host $line.TrimEnd("`n")
    Write-AvmIssueTriageTextFile -Path $validationPath -Content "{`"valid`":true}`n"
}
