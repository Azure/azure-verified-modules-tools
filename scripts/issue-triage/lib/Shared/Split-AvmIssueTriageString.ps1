#Requires -Version 7.4

function Split-AvmIssueTriageString {
    <#
    .SYNOPSIS
        Split text on a literal separator, keeping empty parts, like jq split.
    .PARAMETER Text
        Text to split.
    .PARAMETER Separator
        Literal separator string.
    .EXAMPLE
        Split-AvmIssueTriageString -Text $body -Separator '### Description'
    .OUTPUTS
        String array.
    #>
    [CmdletBinding()]
    [OutputType([string[]], [object[]])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Text,
        [Parameter(Mandatory)] [string] $Separator
    )

    return , $Text.Split([string[]]@($Separator), [StringSplitOptions]::None)
}
