#Requires -Version 7.4

function Get-AvmIssueTriageTargetIssue {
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
            $Cache['Issue'] = Invoke-AvmIssueTriageGitHubCli -ArgumentList @('api', "repos/$Repository/issues/$IssueNumber")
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

function Save-AvmIssueTriageLabelDefinition {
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
    Write-AvmIssueTriageJsonFile -Path $path -InputObject @()
    try {
        $labels = Invoke-AvmIssueTriageGitHubCli -ArgumentList @('api', "repos/$Repository/labels?per_page=100")
        if ($labels -isnot [Collections.Generic.List[object]]) {
            throw [IO.InvalidDataException]::new('GitHub returned an invalid label collection.')
        }
        $definitions = [Collections.Generic.List[object]]::new()
        foreach ($label in $labels) {
            $definitions.Add([ordered]@{
                    name        = Get-AvmIssueTriageJsonProperty -InputObject $label -Path 'name'
                    description = Get-AvmIssueTriageJsonProperty -InputObject $label -Path 'description'
                })
        }
        Write-AvmIssueTriageJsonFile -Path $path -InputObject $definitions
    }
    catch {
        Write-Host "Label definitions unavailable: $($_.Exception.Message)"
    }
}

function Save-AvmIssueTriageTargetNumber {
    <#
    .SYNOPSIS
        Write issue-number.txt exactly as the workflow received the number.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $IssueNumber,
        [Parameter(Mandatory)] [string] $OutputDirectory
    )

    Write-AvmIssueTriageTextFile -Path (Join-Path $OutputDirectory 'issue-number.txt') -Content "$IssueNumber`n"
}

function Save-AvmIssueTriageTargetType {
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
    Write-AvmIssueTriageTextFile -Path $path -Content "UNKNOWN`n"
    try {
        $issue = Get-AvmIssueTriageTargetIssue -Repository $Repository -IssueNumber $IssueNumber -Cache $Cache
        $name = Get-AvmIssueTriageJsonFallback -Value (Get-AvmIssueTriageJsonProperty -InputObject $issue -Path 'type', 'name') -Fallback 'NONE'
        $text = if ($name -is [string]) { $name } else { ConvertTo-AvmIssueTriageJson -InputObject $name -Compress }
        Write-AvmIssueTriageTextFile -Path $path -Content ($text.Replace("`r", '').Split("`n")[0] + "`n")
    }
    catch {
        Write-Host "Issue type unavailable: $($_.Exception.Message)"
    }
}

function Save-AvmIssueTriageTargetState {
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
    Write-AvmIssueTriageTextFile -Path $path -Content "{`"loaded`":false,`"state`":`"unknown`",`"state_reason`":null,`"closed_at`":null,`"closed_by`":null}`n"
    try {
        $issue = Get-AvmIssueTriageTargetIssue -Repository $Repository -IssueNumber $IssueNumber -Cache $Cache
        $state = [ordered]@{
            loaded       = $true
            state        = Get-AvmIssueTriageJsonFallback -Value (Get-AvmIssueTriageJsonProperty -InputObject $issue -Path 'state') -Fallback 'unknown'
            state_reason = Get-AvmIssueTriageJsonProperty -InputObject $issue -Path 'state_reason'
            closed_at    = Get-AvmIssueTriageJsonProperty -InputObject $issue -Path 'closed_at'
            closed_by    = Get-AvmIssueTriageJsonFallback -Value (Get-AvmIssueTriageJsonProperty -InputObject $issue -Path 'closed_by', 'login') -Fallback $null
        }
        Write-AvmIssueTriageJsonFile -Path $path -InputObject $state -Compress -SortKeys
    }
    catch {
        Write-Host "Issue state unavailable: $($_.Exception.Message)"
    }
    Write-Host ([IO.File]::ReadAllText($path).TrimEnd("`n"))
}

function Save-AvmIssueTriageTargetStateHistory {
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
    Write-AvmIssueTriageTextFile -Path $path -Content "{`"loaded`":false,`"events`":[]}`n"
    try {
        $pages = Invoke-AvmIssueTriageGitHubCli -ArgumentList @(
            'api', '--paginate', '--slurp', "repos/$Repository/issues/$IssueNumber/events?per_page=100")
        $events = [Collections.Generic.List[object]]::new()
        foreach ($entry in @(Get-AvmIssueTriagePaginatedItem -Pages $pages)) {
            $name = Get-AvmIssueTriageJsonProperty -InputObject $entry -Path 'event'
            if ($name -cne 'closed' -and $name -cne 'reopened') { continue }
            $events.Add([ordered]@{
                    event      = $name
                    created_at = Get-AvmIssueTriageJsonProperty -InputObject $entry -Path 'created_at'
                    actor      = [ordered]@{
                        login = Get-AvmIssueTriageJsonProperty -InputObject $entry -Path 'actor', 'login'
                        type  = Get-AvmIssueTriageJsonProperty -InputObject $entry -Path 'actor', 'type'
                    }
                })
        }
        Write-AvmIssueTriageJsonFile -Path $path -InputObject ([ordered]@{ loaded = $true; events = $events })
    }
    catch {
        Write-Host "Issue state history unavailable: $($_.Exception.Message)"
    }
}
