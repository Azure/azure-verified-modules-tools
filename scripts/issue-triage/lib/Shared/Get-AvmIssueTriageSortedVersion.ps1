#Requires -Version 7.4

function Get-AvmIssueTriageSortedVersion {
    <#
    .SYNOPSIS
        Sort strings like GNU `sort -V`, optionally removing duplicates like `sort -uV`.
    .PARAMETER InputObject
        Strings to sort.
    .PARAMETER Unique
        Drop exact duplicates before sorting.
    .EXAMPLE
        Get-AvmIssueTriageSortedVersion -InputObject @('0.10.0', '0.9.1') -Unique
    .OUTPUTS
        String array.
    #>
    [CmdletBinding()]
    [OutputType([string[]], [object[]])]
    param(
        [AllowEmptyCollection()] [string[]] $InputObject = @(),
        [switch] $Unique
    )

    $list = [Collections.Generic.List[string]]::new()
    foreach ($item in $InputObject) {
        if ($Unique -and $list.Contains($item)) { continue }
        $list.Add($item)
    }
    $comparison = [Comparison[string]] { param($a, $b) Compare-AvmIssueTriageVersionString -Left $a -Right $b }
    $list.Sort($comparison)
    return , $list.ToArray()
}

function Compare-AvmIssueTriageVersionString {
    <#
    .SYNOPSIS
        Compare strings like GNU `sort -V`, breaking ties ordinally.
    .PARAMETER Left
        First version string.
    .PARAMETER Right
        Second version string.
    .EXAMPLE
        Compare-AvmIssueTriageVersionString -Left '0.9.1' -Right '0.10.0'
    .OUTPUTS
        Integer: -1 when Left sorts first, 0 when equal, 1 when Right sorts first.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Left,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Right
    )

    $order = {
        param([int] $Character)
        if ($Character -ge 0x30 -and $Character -le 0x39) { return 0 }
        if (($Character -ge 0x41 -and $Character -le 0x5a) -or ($Character -ge 0x61 -and $Character -le 0x7a)) { return $Character }
        if ($Character -eq 0x7e) { return -1 }
        if ($Character -gt 0) { return $Character + 256 }
        return 0
    }
    $isDigit = { param([string] $Text, [int] $Index) $Index -lt $Text.Length -and [char]::IsAsciiDigit($Text[$Index]) }
    $i = 0
    $j = 0
    while ($i -lt $Left.Length -or $j -lt $Right.Length) {
        while (($i -lt $Left.Length -and -not (& $isDigit $Left $i)) -or ($j -lt $Right.Length -and -not (& $isDigit $Right $j))) {
            $a = if ($i -lt $Left.Length) { & $order ([int]$Left[$i]) } else { 0 }
            $b = if ($j -lt $Right.Length) { & $order ([int]$Right[$j]) } else { 0 }
            if ($a -ne $b) { return [math]::Sign($a - $b) }
            $i++
            $j++
        }
        while ($i -lt $Left.Length -and $Left[$i] -eq [char]'0') { $i++ }
        while ($j -lt $Right.Length -and $Right[$j] -eq [char]'0') { $j++ }
        $firstDifference = 0
        while ((& $isDigit $Left $i) -and (& $isDigit $Right $j)) {
            if ($firstDifference -eq 0) { $firstDifference = [int]$Left[$i] - [int]$Right[$j] }
            $i++
            $j++
        }
        if (& $isDigit $Left $i) { return 1 }
        if (& $isDigit $Right $j) { return -1 }
        if ($firstDifference -ne 0) { return [math]::Sign($firstDifference) }
    }
    return [math]::Sign([string]::CompareOrdinal($Left, $Right))
}
