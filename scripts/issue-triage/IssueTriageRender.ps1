#Requires -Version 7.4

$script:AvmTriageAuditFallback = '- Prefetched duplicate searches: the deterministic duplicate index did not load, so no prefetched search record is available for this run. Do not close this issue as a duplicate in this run.'
$script:AvmTriageStatusFallback = '- **PR-evidence and screening status:** the deterministic PR evidence contracts did not pass, so screening counts and candidate numbers are unavailable for this run. Confirmed-fix closure and PR linking were skipped; duplicate-closure decisions are unaffected.'

function Test-AvmTriageJsonType {
    <#
    .SYNOPSIS
        Test a parsed JSON value against a jq type name.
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

function Test-AvmTriageTrue {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()] [object] $Value)

    return $Value -is [bool] -and $Value
}

function Test-AvmTriageNumberEqual {
    <#
    .SYNOPSIS
        Apply jq `==` where the right side is a number.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()] [object] $Value, [Parameter(Mandatory)] [double] $Expected)

    return (Test-AvmTriageJsonType -Value $Value -Type number) -and [double]$Value -eq $Expected
}

function Test-AvmTriageEmptyArray {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()] [object] $Value)

    return (Test-AvmTriageJsonType -Value $Value -Type array) -and $Value.Count -eq 0
}

function Get-AvmTriageJsonLength {
    <#
    .SYNOPSIS
        Apply jq `length` to arrays, objects, strings, and null.
    #>
    [CmdletBinding()]
    [OutputType([long])]
    param([AllowNull()] [object] $Value)

    if ($null -eq $Value) { return 0 }
    if ($Value -is [string]) { return Get-AvmTriageCodePointCount -Text $Value }
    if ($Value -is [Collections.ICollection]) { return $Value.Count }
    throw [IO.InvalidDataException]::new("Cannot take the length of $($Value.GetType().Name).")
}

function Get-AvmTriageNumberList {
    <#
    .SYNOPSIS
        Return jq `unique | sort` of the numbers in an array, failing on any non-number.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()] [object] $Values)

    $sorted = Get-AvmTriageStableSorted -InputObject @(Get-AvmTriageItem -InputObject $Values) -Comparison { param($a, $b) Compare-AvmTriageJsonScalar $a $b }
    $unique = [Collections.Generic.List[object]]::new()
    foreach ($value in $sorted) {
        if ($value -is [Collections.ICollection] -and $value -isnot [string]) { throw [IO.InvalidDataException]::new('Expected scalar values.') }
        if ($unique.Count -eq 0 -or (Compare-AvmTriageJsonScalar $unique[$unique.Count - 1] $value) -ne 0) { $unique.Add($value) }
    }
    return ConvertTo-AvmTriageJson -InputObject $unique -Compress
}

function Test-AvmTriageDuplicateIndexContract {
    <#
    .SYNOPSIS
        Validate the duplicate index contract before its audit block is rendered.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()] [object] $Index)

    try {
        if (-not (Test-AvmTriageJsonType -Value $Index -Type object)) { return $false }
        $get = { param($Name) Get-AvmTriageProperty -InputObject $Index -Path $Name }
        if (-not ((Test-AvmTriageTrue (& $get 'loaded')) -and (Test-AvmTriageTrue (& $get 'complete')) -and (Test-AvmTriageTrue (& $get 'success')))) { return $false }
        if (-not (Test-AvmTriageEmptyArray (& $get 'errors')) -or -not (Test-AvmTriageNumberEqual (& $get 'version') 1)) { return $false }
        foreach ($pair in @(@('query_count', 'number'), @('queries', 'array'), @('candidate_count', 'number'), @('candidates', 'array'),
                @('open_candidate_count', 'number'), @('must_compare', 'array'))) {
            if (-not (Test-AvmTriageJsonType -Value (& $get $pair[0]) -Type $pair[1])) { return $false }
        }
        $candidates = $Index['candidates']
        $numbers = @($candidates | ForEach-Object { Get-AvmTriageProperty -InputObject $_ -Path 'number' })
        $numberKeys = [Collections.Generic.HashSet[string]]::new([string[]]@($numbers | ForEach-Object { ConvertTo-AvmTriageJson -InputObject $_ -Compress }), [StringComparer]::Ordinal)
        foreach ($value in $Index['must_compare']) {
            if (-not $numberKeys.Contains((ConvertTo-AvmTriageJson -InputObject $value -Compress))) { return $false }
        }
        if ([double]$Index['query_count'] -ne $Index['queries'].Count -or [double]$Index['candidate_count'] -ne $candidates.Count) { return $false }
        $open = @($candidates | Where-Object { (Get-AvmTriageProperty -InputObject $_ -Path 'state') -ceq 'open' }).Count
        if ([double]$Index['open_candidate_count'] -ne $open -or $numberKeys.Count -ne [double]$Index['candidate_count']) { return $false }
        foreach ($query in $Index['queries']) {
            if (-not ((Test-AvmTriageJsonType (Get-AvmTriageProperty -InputObject $query -Path 'query') string) -and
                    (Test-AvmTriageJsonType (Get-AvmTriageProperty -InputObject $query -Path 'numbers') array))) { return $false }
        }
        foreach ($candidate in $candidates) {
            $value = { param($Name) Get-AvmTriageProperty -InputObject $candidate -Path $Name }
            if (-not (Test-AvmTriageJsonType (& $value 'number') number)) { return $false }
            foreach ($name in @('title', 'state', 'created_at', 'url', 'body_excerpt')) {
                if (-not (Test-AvmTriageJsonType (& $value $name) string)) { return $false }
            }
            if ((Get-AvmTriageCodePointCount -Text $candidate['body_excerpt']) -gt 280) { return $false }
            if (-not (Test-AvmTriageJsonType (& $value 'matched_queries') array) -or $candidate['matched_queries'].Count -eq 0) { return $false }
            if (-not (Test-AvmTriageJsonType (Get-AvmTriageProperty -InputObject $candidate -Path 'lexical_relevance', 'score') number)) { return $false }
            if (-not (Test-AvmTriageJsonType (Get-AvmTriageProperty -InputObject $candidate -Path 'lexical_relevance', 'signals') object)) { return $false }
        }
        return $true
    }
    catch {
        Write-Verbose "Duplicate index contract evaluation failed: $($_.Exception.Message)"
        return $false
    }
}

function Test-AvmTriagePullRequestStatusContract {
    <#
    .SYNOPSIS
        Validate the PR candidate status contract before the screening status line is rendered.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()] [object] $Status)

    try {
        if (-not (Test-AvmTriageJsonType -Value $Status -Type object)) { return $false }
        $get = { param($Name) Get-AvmTriageProperty -InputObject $Status -Path $Name }
        if (-not ((Test-AvmTriageTrue (& $get 'loaded')) -and (Test-AvmTriageTrue (& $get 'complete')) -and (Test-AvmTriageTrue (& $get 'success')))) { return $false }
        if (-not (Test-AvmTriageEmptyArray (& $get 'errors'))) { return $false }
        foreach ($name in @('candidate_count', 'open_inventory_count', 'merged_inventory_count')) {
            if (-not (Test-AvmTriageJsonType (& $get $name) number)) { return $false }
        }
        foreach ($prefix in @('', 'exact_', 'timeline_', 'commit_')) {
            if (-not (Test-AvmTriageJsonType (& $get "${prefix}required_inspection_count") number)) { return $false }
            if (-not (Test-AvmTriageJsonType (& $get "${prefix}required_inspection_numbers") array)) { return $false }
        }
        foreach ($prefix in @('', 'exact_', 'timeline_', 'commit_')) {
            if ([double]$Status["${prefix}required_inspection_count"] -ne $Status["${prefix}required_inspection_numbers"].Count) { return $false }
        }
        $union = @($Status['exact_required_inspection_numbers']) + @($Status['timeline_required_inspection_numbers']) + @($Status['commit_required_inspection_numbers'])
        if ((ConvertTo-AvmTriageJson -InputObject $Status['required_inspection_numbers'] -Compress) -cne (Get-AvmTriageNumberList -Values $union)) { return $false }
        $candidateCount = [double]$Status['candidate_count']
        foreach ($name in @('required_inspection_count', 'open_inventory_count', 'merged_inventory_count')) {
            if ([double]$Status[$name] -gt $candidateCount) { return $false }
        }
        return (Test-AvmTriageJsonType (& $get 'screening_index_path') string) -and (Test-AvmTriageNumberEqual (& $get 'index_version') 1)
    }
    catch {
        Write-Verbose "PR status contract evaluation failed: $($_.Exception.Message)"
        return $false
    }
}

function Test-AvmTriagePullRequestIndexContract {
    <#
    .SYNOPSIS
        Validate the PR screening index contract before the screening status line is rendered.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()] [object] $Index)

    try {
        if (-not (Test-AvmTriageJsonType -Value $Index -Type object)) { return $false }
        $get = { param($Name) Get-AvmTriageProperty -InputObject $Index -Path $Name }
        if (-not ((Test-AvmTriageTrue (& $get 'loaded')) -and (Test-AvmTriageTrue (& $get 'complete')) -and (Test-AvmTriageTrue (& $get 'success')))) { return $false }
        if (-not (Test-AvmTriageEmptyArray (& $get 'errors')) -or -not (Test-AvmTriageNumberEqual (& $get 'version') 1)) { return $false }
        foreach ($pair in @(@('candidate_count', 'number'), @('open_inventory_count', 'number'), @('required_inspection_count', 'number'),
                @('required_inspection_numbers', 'array'), @('required_inspection', 'array'), @('open_inventory_screening', 'array'))) {
            if (-not (Test-AvmTriageJsonType -Value (& $get $pair[0]) -Type $pair[1])) { return $false }
        }
        $required = $Index['required_inspection']
        $screening = $Index['open_inventory_screening']
        if ([double]$Index['required_inspection_count'] -ne $required.Count) { return $false }
        $requiredNumbers = @($required | ForEach-Object { Get-AvmTriageProperty -InputObject $_ -Path 'number' })
        if ((ConvertTo-AvmTriageJson -InputObject $Index['required_inspection_numbers'] -Compress) -cne (Get-AvmTriageNumberList -Values $requiredNumbers)) { return $false }
        $all = @($required) + @($screening)
        $numbers = @($all | ForEach-Object { Get-AvmTriageProperty -InputObject $_ -Path 'number' })
        $candidateCount = [double]$Index['candidate_count']
        if ($numbers.Count -ne $candidateCount) { return $false }
        if ((ConvertFrom-AvmTriageJson -Json (Get-AvmTriageNumberList -Values $numbers)).Count -ne $candidateCount) { return $false }
        $openCount = @($all | Where-Object { Test-AvmTriageTruthy (Get-AvmTriageProperty -InputObject $_ -Path 'open_inventory') }).Count
        $mergedCount = @($all | Where-Object { Test-AvmTriageTruthy (Get-AvmTriageProperty -InputObject $_ -Path 'merged_inventory') }).Count
        if ($openCount -ne [double]$Index['open_inventory_count']) { return $false }
        if (-not (Test-AvmTriageNumberEqual $Index['merged_inventory_count'] $mergedCount)) { return $false }
        foreach ($entry in $required) {
            if (@(Get-AvmTriageItem -InputObject $entry['sources'] | Where-Object { $_ -cne 'open_pr_inventory' -and $_ -cne 'merged_pr_inventory' }).Count -eq 0) { return $false }
        }
        foreach ($entry in $screening) {
            $sources = @(Get-AvmTriageItem -InputObject $entry['sources'])
            if ((Get-AvmTriageJsonLength $entry['sources']) -le 0) { return $false }
            if (@($sources | Where-Object { $_ -cne 'open_pr_inventory' -and $_ -cne 'merged_pr_inventory' }).Count -gt 0) { return $false }
            if (-not ((Test-AvmTriageTruthy $entry['open_inventory']) -or (Test-AvmTriageTruthy $entry['merged_inventory']))) { return $false }
        }
        foreach ($entry in $all) {
            $value = { param($Name) Get-AvmTriageProperty -InputObject $entry -Path $Name }
            $types = [ordered]@{
                number = 'number'; title = 'string'; sources = 'array'; url = 'string'; state = 'string'; draft = 'boolean'
                merged = 'boolean'; body_excerpt = 'string'; file_names = 'array'; file_names_truncated = 'boolean'
                open_inventory = 'boolean'; merged_inventory = 'boolean'
            }
            foreach ($name in $types.Keys) { if (-not (Test-AvmTriageJsonType (& $value $name) $types[$name])) { return $false } }
            if ((Get-AvmTriageCodePointCount -Text $entry['body_excerpt']) -gt 280 -or $entry['file_names'].Count -gt 12) { return $false }
            if (-not (Test-AvmTriageJsonType (Get-AvmTriageProperty -InputObject $entry -Path 'lexical_relevance', 'score') number)) { return $false }
            if (-not (Test-AvmTriageJsonType (Get-AvmTriageProperty -InputObject $entry -Path 'lexical_relevance', 'plausible') boolean)) { return $false }
            if (-not (Test-AvmTriageJsonType (Get-AvmTriageProperty -InputObject $entry -Path 'lexical_relevance', 'signals') object)) { return $false }
        }
        return $true
    }
    catch {
        Write-Verbose "PR index contract evaluation failed: $($_.Exception.Message)"
        return $false
    }
}

function Test-AvmTriageEvidenceAgreement {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)] [Collections.IDictionary] $Status, [Parameter(Mandatory)] [Collections.IDictionary] $Index)

    foreach ($name in @('candidate_count', 'open_inventory_count', 'merged_inventory_count', 'required_inspection_count', 'required_inspection_numbers')) {
        $left = ConvertTo-AvmTriageJson -InputObject (Get-AvmTriageProperty -InputObject $Status -Path $name) -Compress -SortKeys
        $right = ConvertTo-AvmTriageJson -InputObject (Get-AvmTriageProperty -InputObject $Index -Path $name) -Compress -SortKeys
        if ($left -cne $right) { return $false }
    }
    return $true
}

function Format-AvmTriageAuditBlock {
    <#
    .SYNOPSIS
        Render the duplicate-search audit lines that the agent pastes into its comment.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [Collections.IDictionary] $Index)

    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add('- Prefetched duplicate searches (from `issue-candidate-index.json`):')
    foreach ($query in $Index['queries']) {
        $numbers = @(Get-AvmTriageItem -InputObject (Get-AvmTriageAlternative -Value $query['numbers'] -Fallback @()))
        $rendered = if ($numbers.Count -eq 0) { 'no results' }
        elseif ($numbers.Count -gt 15) {
            $newest = Get-AvmTriageStableSorted -InputObject $numbers -Comparison { param($a, $b) Compare-AvmTriageJsonScalar $b $a }
            (@($newest | Select-Object -First 15 | ForEach-Object { '`#' + (ConvertTo-AvmTriageJson -InputObject $_) + '`' }) -join ', ') +
            ", and $($numbers.Count - 15) older (all listed in ``issue-candidate-index.json``)"
        }
        else { @($numbers | ForEach-Object { '`#' + (ConvertTo-AvmTriageJson -InputObject $_) + '`' }) -join ', ' }
        $lines.Add('  - `' + [string](Get-AvmTriageAlternative -Value $query['query'] -Fallback '') + '` ' + [char]0x2192 + ' ' + $rendered)
    }
    $mustCompare = @(Get-AvmTriageItem -InputObject (Get-AvmTriageAlternative -Value $Index['must_compare'] -Fallback @()))
    $list = if ($mustCompare.Count -eq 0) { 'none' } else { @($mustCompare | ForEach-Object { '#' + (ConvertTo-AvmTriageJson -InputObject $_) }) -join ', ' }
    $lines.Add("- Candidates requiring explicit comparison: $list")
    return (($lines -join "`n") + "`n")
}

function Format-AvmTriageScreeningStatus {
    <#
    .SYNOPSIS
        Render the PR screening status line that the agent pastes into its comment.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [Collections.IDictionary] $Status, [Parameter(Mandatory)] [Collections.IDictionary] $Index)

    $numberList = {
        param($Values)
        $items = @(Get-AvmTriageItem -InputObject $Values)
        if ($items.Count -eq 0) { return 'none' }
        $sorted = Get-AvmTriageStableSorted -InputObject $items -Comparison { param($a, $b) Compare-AvmTriageJsonScalar $a $b }
        return (@($sorted | ForEach-Object { '`#' + (ConvertTo-AvmTriageJson -InputObject $_) + '`' }) -join ', ')
    }
    $plausible = ConvertFrom-AvmTriageJson -Json (Get-AvmTriageNumberList -Values @($Index['open_inventory_screening'] |
                Where-Object { Test-AvmTriageTrue (Get-AvmTriageProperty -InputObject $_ -Path 'lexical_relevance', 'plausible') } |
                ForEach-Object { $_['number'] }))
    $text = { param($Value) ConvertTo-AvmTriageJson -InputObject $Value }
    $line = '- **PR-evidence and screening status:** `candidate_count`: ' + (& $text $Index['candidate_count']) + ', '
    $line += '`open_inventory_count`: ' + (& $text $Index['open_inventory_count'])
    $modulePath = Get-AvmTriageAlternative -Value (Get-AvmTriageProperty -InputObject $Status -Path 'module_path') -Fallback $null
    if ($null -ne $modulePath) {
        $total = Get-AvmTriageAlternative -Value (Get-AvmTriageProperty -InputObject $Status -Path 'open_pr_total') -Fallback 0
        $modulePathText = if ($modulePath -is [string]) { $modulePath } else { ConvertTo-AvmTriageJson -InputObject $modulePath -Compress }
        $line += ' (of ' + (& $text $total) + ' open PRs, scoped to `' + $modulePathText + '`)'
    }
    $line += ', `merged_inventory_count`: ' + (& $text $Index['merged_inventory_count']) + ', '
    $line += '`required_inspection_count`: ' + (& $text $Index['required_inspection_count']) + '. '
    $line += 'Required inspection: ' + (& $numberList $Index['required_inspection_numbers']) + '. '
    $line += 'Lexically plausible (full inspection mandatory): ' + (& $numberList $plausible) + '. '
    $line += 'Direct status/index parses succeeded and all count/inspection invariants passed.'
    return "$line`n"
}

function Save-AvmTriageEvidenceBlock {
    <#
    .SYNOPSIS
        Validate the prefetched evidence contracts and render triage-audit-block.md and triage-screening-status.md.
    .DESCRIPTION
        Writes pr-evidence-validation.json as invalid first and marks it valid only after every
        PR contract passes. Any failed contract renders a fixed fallback line instead of counts.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $OutputDirectory)

    $validationPath = Join-Path $OutputDirectory 'pr-evidence-validation.json'
    $auditPath = Join-Path $OutputDirectory 'triage-audit-block.md'
    $statusPath = Join-Path $OutputDirectory 'triage-screening-status.md'
    Write-AvmTriageFile -Path $validationPath -Content "{`"valid`":false}`n"
    $fallback = {
        param([string] $Path, [string] $Text, [string] $Reason)
        Write-AvmTriageFile -Path $Path -Content "$Text`n"
        Write-Host "render: $Reason; wrote fallback line to $Path"
    }

    $duplicates = Read-AvmTriageJsonFile -Path (Join-Path $OutputDirectory 'issue-candidate-index.json')
    if ($null -eq $duplicates) { & $fallback $auditPath $script:AvmTriageAuditFallback 'duplicate index missing or empty' }
    elseif (-not (Test-AvmTriageDuplicateIndexContract -Index $duplicates)) { & $fallback $auditPath $script:AvmTriageAuditFallback 'duplicate index failed its contract' }
    else {
        try {
            Write-AvmTriageFile -Path $auditPath -Content (Format-AvmTriageAuditBlock -Index $duplicates)
            Write-Host "Audit block rendered -> $auditPath"
        }
        catch { & $fallback $auditPath $script:AvmTriageAuditFallback 'audit render failed' }
    }

    $status = Read-AvmTriageJsonFile -Path (Join-Path $OutputDirectory 'pr-candidate-status.json')
    $index = Read-AvmTriageJsonFile -Path (Join-Path $OutputDirectory 'pr-candidate-screening-index.json')
    if ($null -eq $status -or $null -eq $index) { & $fallback $statusPath $script:AvmTriageStatusFallback 'PR status or screening index missing or empty'; return }
    if (-not (Test-AvmTriagePullRequestStatusContract -Status $status)) { & $fallback $statusPath $script:AvmTriageStatusFallback 'PR status failed its contract'; return }
    if (-not (Test-AvmTriagePullRequestIndexContract -Index $index)) { & $fallback $statusPath $script:AvmTriageStatusFallback 'PR screening index failed its contract'; return }
    if (-not (Test-AvmTriageEvidenceAgreement -Status $status -Index $index)) {
        & $fallback $statusPath $script:AvmTriageStatusFallback 'PR status and screening index disagree on counts'
        return
    }
    try { $line = Format-AvmTriageScreeningStatus -Status $status -Index $index }
    catch { & $fallback $statusPath $script:AvmTriageStatusFallback 'status render failed'; return }
    Write-AvmTriageFile -Path $statusPath -Content $line
    Write-Host "Screening status rendered -> $statusPath"
    Write-Host $line.TrimEnd("`n")
    Write-AvmTriageFile -Path $validationPath -Content "{`"valid`":true}`n"
}
