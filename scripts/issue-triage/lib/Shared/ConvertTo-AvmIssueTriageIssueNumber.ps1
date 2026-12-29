#Requires -Version 7.4

function ConvertTo-AvmIssueTriageIssueNumber {
    <#
    .SYNOPSIS
        Apply jq's `tonumber? // .` to an issue number string.
    .DESCRIPTION
        Failure contracts echo the issue number as jq would, so an invalid value stays a string.
    .PARAMETER Value
        Issue number exactly as the workflow received it.
    .EXAMPLE
        ConvertTo-AvmIssueTriageIssueNumber -Value '7593'
    .OUTPUTS
        Long or double when Value is numeric; otherwise the original string.
    #>
    [CmdletBinding()]
    [OutputType([long], [double], [string])]
    param([AllowNull()] [string] $Value)

    $number = [long]0
    if ($null -ne $Value -and $Value -cmatch '^-?[0-9]+$' -and [long]::TryParse($Value, [ref]$number)) { return $number }
    $real = [double]0
    if ($null -ne $Value -and $Value -cmatch '^-?[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?$' -and
        [double]::TryParse($Value, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$real)) {
        return $real
    }
    return [string]$Value
}
