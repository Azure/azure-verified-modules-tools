#Requires -Version 7.4

function Write-AvmIssueTriageTextFile {
    <#
    .SYNOPSIS
        Write text as UTF-8 without a byte order mark.
    .PARAMETER Path
        File to create or overwrite.
    .PARAMETER Content
        Exact text to write, including any trailing newline.
    .EXAMPLE
        Write-AvmIssueTriageTextFile -Path /tmp/gh-aw/agent/issue-number.txt -Content "7593`n"
    .OUTPUTS
        None. Writes the file at Path.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Content
    )

    if ($PSCmdlet.ShouldProcess($Path, 'Write issue triage evidence')) {
        [IO.File]::WriteAllText($Path, $Content, [Text.UTF8Encoding]::new($false))
    }
}
