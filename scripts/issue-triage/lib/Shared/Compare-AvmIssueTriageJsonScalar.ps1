#Requires -Version 7.4

function Compare-AvmIssueTriageJsonScalar {
    <#
    .SYNOPSIS
        Order scalars the way jq sorts: null, false, true, numbers, then strings by code point.
    .PARAMETER Left
        First scalar.
    .PARAMETER Right
        Second scalar.
    .EXAMPLE
        Compare-AvmIssueTriageJsonScalar -Left 62 -Right 50
    .OUTPUTS
        Integer: negative when Left sorts first, 0 when equal, positive when Right sorts first.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param([AllowNull()] [object] $Left, [AllowNull()] [object] $Right)

    $rank = {
        param($Value)
        if ($null -eq $Value) { return 0 }
        if ($Value -is [bool]) { if ($Value) { return 2 } else { return 1 } }
        if ($Value -is [string]) { return 4 }
        return 3
    }
    $leftRank = & $rank $Left
    $rightRank = & $rank $Right
    if ($leftRank -ne $rightRank) { return [math]::Sign($leftRank - $rightRank) }
    if ($leftRank -eq 3) { return ([double]$Left).CompareTo([double]$Right) }
    if ($leftRank -eq 4) { return [math]::Sign([string]::CompareOrdinal($Left, $Right)) }
    return 0
}
