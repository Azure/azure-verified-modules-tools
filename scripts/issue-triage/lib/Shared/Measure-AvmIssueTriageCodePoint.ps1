#Requires -Version 7.4

function Measure-AvmIssueTriageCodePoint {
    <#
    .SYNOPSIS
        Count Unicode code points, matching jq string length.
    .PARAMETER Text
        Text to measure.
    .EXAMPLE
        Measure-AvmIssueTriageCodePoint -Text $entry['body_excerpt']
    .OUTPUTS
        Integer count of code points.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Text)

    $count = 0
    for ($index = 0; $index -lt $Text.Length; $index++) {
        if ([char]::IsHighSurrogate($Text[$index]) -and $index + 1 -lt $Text.Length -and [char]::IsLowSurrogate($Text[$index + 1])) {
            $index++
        }
        $count++
    }
    return $count
}
