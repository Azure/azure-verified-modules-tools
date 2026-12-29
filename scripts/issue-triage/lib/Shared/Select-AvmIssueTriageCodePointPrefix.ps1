#Requires -Version 7.4

function Select-AvmIssueTriageCodePointPrefix {
    <#
    .SYNOPSIS
        Return the first Count code points, matching jq `.[0:Count]` on strings.
    .DESCRIPTION
        Never splits a surrogate pair, so the result stays valid UTF-16.
    .PARAMETER Text
        Text to shorten.
    .PARAMETER Count
        Maximum number of code points to keep.
    .EXAMPLE
        Select-AvmIssueTriageCodePointPrefix -Text $body -Count 280
    .OUTPUTS
        String.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Text,
        [Parameter(Mandatory)] [int] $Count
    )

    if ($Text.Length -le $Count) { return $Text }
    $index = 0
    $taken = 0
    while ($index -lt $Text.Length -and $taken -lt $Count) {
        if ([char]::IsHighSurrogate($Text[$index]) -and $index + 1 -lt $Text.Length -and [char]::IsLowSurrogate($Text[$index + 1])) {
            $index += 2
        }
        else { $index++ }
        $taken++
    }
    return $Text.Substring(0, $index)
}
