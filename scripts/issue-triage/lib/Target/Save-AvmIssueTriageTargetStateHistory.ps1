#Requires -Version 7.4

function Save-AvmIssueTriageTargetStateHistory {
    <#
    .SYNOPSIS
        Write issue-state-history.json with every close and reopen event and its actor.
    .DESCRIPTION
        Writes an unloaded, empty history first, so a failed lookup never reads as a history without events.
    .PARAMETER Repository
        Repository that owns the issue, in owner/name form.
    .PARAMETER IssueNumber
        Issue whose events are listed.
    .PARAMETER OutputDirectory
        Directory that receives issue-state-history.json.
    .EXAMPLE
        Save-AvmIssueTriageTargetStateHistory -Repository Azure/bicep-registry-modules -IssueNumber 7593 -OutputDirectory /tmp/gh-aw/agent
    .OUTPUTS
        None. Writes issue-state-history.json.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $IssueNumber,
        [Parameter(Mandatory)] [string] $OutputDirectory
    )

    $path = Join-Path -Path $OutputDirectory -ChildPath 'issue-state-history.json'
    if (-not $PSCmdlet.ShouldProcess($path, 'Write issue state history')) { return }
    Write-AvmIssueTriageTextFile -Path $path -Content "{`"loaded`":false,`"events`":[]}`n"
    try {
        $pages = Invoke-AvmIssueTriageGitHubCli -ArgumentList @(
            'api', '--paginate', '--slurp', "repos/$Repository/issues/$IssueNumber/events?per_page=100")
        $events = [Collections.Generic.List[object]]::new()
        foreach ($entry in @(Get-AvmIssueTriagePaginatedItem -PaginatedResponse $pages)) {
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
