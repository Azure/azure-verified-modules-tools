#Requires -Version 7.4

function Get-AvmIssueTriageJsonArrayItem {
    <#
    .SYNOPSIS
        Enumerate a JSON array like jq `.[]?`: null and non-arrays yield nothing.
    .DESCRIPTION
        Each item is written with the unary comma, so nested arrays reach the pipeline intact.
    .PARAMETER InputObject
        Parsed JSON value to enumerate.
    .EXAMPLE
        Get-AvmIssueTriageJsonArrayItem -InputObject $labels
    .OUTPUTS
        Each array item, one at a time.
    #>
    [CmdletBinding()]
    [OutputType([object], [array])]
    param([AllowNull()] [object] $InputObject)

    if ($null -eq $InputObject -or $InputObject -is [string] -or $InputObject -is [Collections.IDictionary]) { return }
    if ($InputObject -is [Collections.IEnumerable]) {
        foreach ($item in $InputObject) { , $item }
    }
}
