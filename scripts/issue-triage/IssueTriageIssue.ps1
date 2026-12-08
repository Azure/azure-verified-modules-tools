#Requires -Version 7.4

function Get-AvmTriageIssue {
    <#
    .SYNOPSIS
        Fetch the target issue once per run and replay the result or failure to later callers.
    .PARAMETER Cache
        Run-scoped dictionary that holds the fetched issue or the failure.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [string] $IssueNumber,
        [Parameter(Mandatory)] [hashtable] $Cache
    )

    if (-not $Cache.ContainsKey('Issue') -and -not $Cache.ContainsKey('IssueError')) {
        try {
            $Cache['Issue'] = Invoke-AvmTriageGitHub -ArgumentList @('api', "repos/$Repository/issues/$IssueNumber")
            if ($Cache['Issue'] -isnot [Collections.IDictionary]) {
                $Cache.Remove('Issue')
                throw [IO.InvalidDataException]::new("GitHub returned an invalid issue object for #$IssueNumber.")
            }
        }
        catch {
            $Cache['IssueError'] = $_
        }
    }
    if ($Cache.ContainsKey('IssueError')) { throw $Cache['IssueError'] }
    return , $Cache['Issue']
}

function Save-AvmTriageLabelDefinition {
    <#
    .SYNOPSIS
        Write repo-labels.json with the name and description of the first 100 labels.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [string] $OutputDirectory
    )

    $path = Join-Path $OutputDirectory 'repo-labels.json'
    Write-AvmTriageJsonFile -Path $path -InputObject @()
    try {
        $labels = Invoke-AvmTriageGitHub -ArgumentList @('api', "repos/$Repository/labels?per_page=100")
        if ($labels -isnot [Collections.Generic.List[object]]) {
            throw [IO.InvalidDataException]::new('GitHub returned an invalid label collection.')
        }
        $definitions = [Collections.Generic.List[object]]::new()
        foreach ($label in $labels) {
            $definitions.Add([ordered]@{
                    name        = Get-AvmTriageProperty -InputObject $label -Path 'name'
                    description = Get-AvmTriageProperty -InputObject $label -Path 'description'
                })
        }
        Write-AvmTriageJsonFile -Path $path -InputObject $definitions
    }
    catch {
        Write-Host "Label definitions unavailable: $($_.Exception.Message)"
    }
}

function Save-AvmTriageIssueNumber {
    <#
    .SYNOPSIS
        Write issue-number.txt exactly as the workflow received the number.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $IssueNumber,
        [Parameter(Mandatory)] [string] $OutputDirectory
    )

    Write-AvmTriageFile -Path (Join-Path $OutputDirectory 'issue-number.txt') -Content "$IssueNumber`n"
}

function Save-AvmTriageIssueType {
    <#
    .SYNOPSIS
        Write issue-type.txt with the native issue type, NONE, or UNKNOWN when the lookup fails.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $IssueNumber,
        [Parameter(Mandatory)] [string] $OutputDirectory,
        [Parameter(Mandatory)] [hashtable] $Cache
    )

    $path = Join-Path $OutputDirectory 'issue-type.txt'
    Write-AvmTriageFile -Path $path -Content "UNKNOWN`n"
    try {
        $issue = Get-AvmTriageIssue -Repository $Repository -IssueNumber $IssueNumber -Cache $Cache
        $name = Get-AvmTriageAlternative -Value (Get-AvmTriageProperty -InputObject $issue -Path 'type', 'name') -Fallback 'NONE'
        $text = if ($name -is [string]) { $name } else { ConvertTo-AvmTriageJson -InputObject $name -Compress }
        Write-AvmTriageFile -Path $path -Content ($text.Replace("`r", '').Split("`n")[0] + "`n")
    }
    catch {
        Write-Host "Issue type unavailable: $($_.Exception.Message)"
    }
}

function Save-AvmTriageIssueState {
    <#
    .SYNOPSIS
        Write issue-state.json with the issue's current open or closed state.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $IssueNumber,
        [Parameter(Mandatory)] [string] $OutputDirectory,
        [Parameter(Mandatory)] [hashtable] $Cache
    )

    $path = Join-Path $OutputDirectory 'issue-state.json'
    Write-AvmTriageFile -Path $path -Content "{`"loaded`":false,`"state`":`"unknown`",`"state_reason`":null,`"closed_at`":null,`"closed_by`":null}`n"
    try {
        $issue = Get-AvmTriageIssue -Repository $Repository -IssueNumber $IssueNumber -Cache $Cache
        $state = [ordered]@{
            loaded       = $true
            state        = Get-AvmTriageAlternative -Value (Get-AvmTriageProperty -InputObject $issue -Path 'state') -Fallback 'unknown'
            state_reason = Get-AvmTriageProperty -InputObject $issue -Path 'state_reason'
            closed_at    = Get-AvmTriageProperty -InputObject $issue -Path 'closed_at'
            closed_by    = Get-AvmTriageAlternative -Value (Get-AvmTriageProperty -InputObject $issue -Path 'closed_by', 'login') -Fallback $null
        }
        Write-AvmTriageJsonFile -Path $path -InputObject $state -Compress -SortKeys
    }
    catch {
        Write-Host "Issue state unavailable: $($_.Exception.Message)"
    }
    Write-Host ([IO.File]::ReadAllText($path).TrimEnd("`n"))
}

function Save-AvmTriageIssueStateHistory {
    <#
    .SYNOPSIS
        Write issue-state-history.json with every close and reopen event and its actor.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $IssueNumber,
        [Parameter(Mandatory)] [string] $OutputDirectory
    )

    $path = Join-Path $OutputDirectory 'issue-state-history.json'
    Write-AvmTriageFile -Path $path -Content "{`"loaded`":false,`"events`":[]}`n"
    try {
        $pages = Invoke-AvmTriageGitHub -ArgumentList @(
            'api', '--paginate', '--slurp', "repos/$Repository/issues/$IssueNumber/events?per_page=100")
        $events = [Collections.Generic.List[object]]::new()
        foreach ($entry in @(Get-AvmTriagePageItem -Pages $pages)) {
            $name = Get-AvmTriageProperty -InputObject $entry -Path 'event'
            if ($name -cne 'closed' -and $name -cne 'reopened') { continue }
            $events.Add([ordered]@{
                    event      = $name
                    created_at = Get-AvmTriageProperty -InputObject $entry -Path 'created_at'
                    actor      = [ordered]@{
                        login = Get-AvmTriageProperty -InputObject $entry -Path 'actor', 'login'
                        type  = Get-AvmTriageProperty -InputObject $entry -Path 'actor', 'type'
                    }
                })
        }
        Write-AvmTriageJsonFile -Path $path -InputObject ([ordered]@{ loaded = $true; events = $events })
    }
    catch {
        Write-Host "Issue state history unavailable: $($_.Exception.Message)"
    }
}
