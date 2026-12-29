#Requires -Version 7.4

function Get-AvmIssueTriageStableSortedItem {
    <#
    .SYNOPSIS
        Sort items with a comparison while keeping equal items in input order, like jq sort_by.
    .PARAMETER InputObject
        Items to sort.
    .PARAMETER Comparison
        Script block that takes two items and returns a negative, zero, or positive integer.
    .EXAMPLE
        Get-AvmIssueTriageStableSortedItem -InputObject $candidates -Comparison { param($a, $b) Compare-AvmIssueTriageJsonScalar $a['number'] $b['number'] }
    .OUTPUTS
        Object array in sorted order.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [AllowEmptyCollection()] [object[]] $InputObject = @(),
        [Parameter(Mandatory)] [scriptblock] $Comparison
    )

    $indexed = [Collections.Generic.List[object]]::new()
    for ($index = 0; $index -lt $InputObject.Count; $index++) {
        $indexed.Add([pscustomobject]@{ Index = $index; Item = $InputObject[$index] })
    }
    $indexed.Sort([Comparison[object]] {
            param($left, $right)
            $result = [int](& $Comparison $left.Item $right.Item)
            if ($result -ne 0) { return $result }
            return $left.Index.CompareTo($right.Index)
        })
    return , [object[]]@($indexed | ForEach-Object { $_.Item })
}
