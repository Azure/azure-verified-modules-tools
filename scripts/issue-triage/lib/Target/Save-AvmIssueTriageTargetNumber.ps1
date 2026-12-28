#Requires -Version 7.4

function Save-AvmIssueTriageTargetNumber {
    <#
    .SYNOPSIS
        Write issue-number.txt exactly as the workflow received the number.
    .PARAMETER IssueNumber
        Issue number exactly as the workflow received it, even when invalid.
    .PARAMETER OutputDirectory
        Directory that receives issue-number.txt.
    .EXAMPLE
        Save-AvmIssueTriageTargetNumber -IssueNumber 7593 -OutputDirectory /tmp/gh-aw/agent
    .OUTPUTS
        None. Writes issue-number.txt.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $IssueNumber,
        [Parameter(Mandatory)] [string] $OutputDirectory
    )

    $path = Join-Path -Path $OutputDirectory -ChildPath 'issue-number.txt'
    if (-not $PSCmdlet.ShouldProcess($path, 'Write issue number')) { return }
    Write-AvmIssueTriageTextFile -Path $path -Content "$IssueNumber`n"
}
