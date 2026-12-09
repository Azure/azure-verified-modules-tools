#Requires -Version 7.4

function Write-AvmIssueTriageJsonFile {
    <#
    .SYNOPSIS
        Write one JSON value followed by a newline, matching `jq ... > file`.
    .PARAMETER Path
        File to create or overwrite.
    .PARAMETER InputObject
        Value to serialize.
    .PARAMETER Compress
        Write compact JSON, like jq -c.
    .PARAMETER SortKeys
        Order dictionary keys ordinally, like jq -S.
    .EXAMPLE
        Write-AvmIssueTriageJsonFile -Path /tmp/gh-aw/agent/repo-labels.json -InputObject @()
    .OUTPUTS
        None. Writes the file at Path.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [AllowNull()] [object] $InputObject,
        [switch] $Compress,
        [switch] $SortKeys
    )

    $json = ConvertTo-AvmIssueTriageJson -InputObject $InputObject -Compress:$Compress -SortKeys:$SortKeys
    if ($PSCmdlet.ShouldProcess($Path, 'Write issue triage evidence')) {
        Write-AvmIssueTriageTextFile -Path $Path -Content "$json`n" -Confirm:$false
    }
}
