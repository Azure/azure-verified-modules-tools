#Requires -Version 7.4

function Save-AvmIssueTriageTargetType {
    <#
    .SYNOPSIS
        Write issue-type.txt with the native issue type, NONE, or UNKNOWN when the lookup fails.
    .PARAMETER Repository
        Repository that owns the issue, in owner/name form.
    .PARAMETER IssueNumber
        Issue to read.
    .PARAMETER OutputDirectory
        Directory that receives issue-type.txt.
    .PARAMETER Cache
        Run-scoped issue cache shared with Get-AvmIssueTriageTargetIssue.
    .EXAMPLE
        Save-AvmIssueTriageTargetType -Repository Azure/bicep-registry-modules -IssueNumber 7593 -OutputDirectory /tmp/gh-aw/agent -Cache $cache
    .OUTPUTS
        None. Writes issue-type.txt.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $IssueNumber,
        [Parameter(Mandatory)] [string] $OutputDirectory,
        [Parameter(Mandatory)] [hashtable] $Cache
    )

    $path = Join-Path -Path $OutputDirectory -ChildPath 'issue-type.txt'
    if (-not $PSCmdlet.ShouldProcess($path, 'Write issue type')) { return }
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
