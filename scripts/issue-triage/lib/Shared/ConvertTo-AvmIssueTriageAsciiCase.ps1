#Requires -Version 7.4

function ConvertTo-AvmIssueTriageAsciiCase {
    <#
    .SYNOPSIS
        Apply jq's ascii_downcase or ascii_upcase, leaving non-ASCII characters unchanged.
    .PARAMETER Text
        Text to convert.
    .PARAMETER Upper
        Convert to upper case instead of lower case.
    .EXAMPLE
        ConvertTo-AvmIssueTriageAsciiCase -Text 'open' -Upper
    .OUTPUTS
        String.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Text,
        [switch] $Upper
    )

    $pattern = if ($Upper) { '[a-z]+' } else { '[A-Z]+' }
    if ($Upper) {
        return [regex]::Replace($Text, $pattern, { param($match) $match.Value.ToUpperInvariant() })
    }
    return [regex]::Replace($Text, $pattern, { param($match) $match.Value.ToLowerInvariant() })
}
