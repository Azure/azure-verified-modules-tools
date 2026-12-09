#Requires -Version 7.4

function Save-AvmIssueTriageTargetState {
    <#
    .SYNOPSIS
        Write issue-state.json with the issue's current open or closed state.
    .DESCRIPTION
        Writes an unloaded, unknown state first, so a failed lookup never reads as an open issue.
    .PARAMETER Repository
        Repository that owns the issue, in owner/name form.
    .PARAMETER IssueNumber
        Issue to read.
    .PARAMETER OutputDirectory
        Directory that receives issue-state.json.
    .PARAMETER Cache
        Run-scoped issue cache shared with Get-AvmIssueTriageTargetIssue.
    .EXAMPLE
        Save-AvmIssueTriageTargetState -Repository Azure/bicep-registry-modules -IssueNumber 7593 -OutputDirectory /tmp/gh-aw/agent -Cache $cache
    .OUTPUTS
        None. Writes issue-state.json.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $IssueNumber,
        [Parameter(Mandatory)] [string] $OutputDirectory,
        [Parameter(Mandatory)] [hashtable] $Cache
    )

    $path = Join-Path -Path $OutputDirectory -ChildPath 'issue-state.json'
    if (-not $PSCmdlet.ShouldProcess($path, 'Write issue state')) { return }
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
