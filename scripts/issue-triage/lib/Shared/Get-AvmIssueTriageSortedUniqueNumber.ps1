#Requires -Version 7.4

function Get-AvmIssueTriageSortedUniqueNumber {
    <#
    .SYNOPSIS
        Sort numbers ascending and remove duplicates, matching jq `unique` on numbers.
    .PARAMETER InputObject
        Array of numbers; null items are skipped.
    .EXAMPLE
        Get-AvmIssueTriageSortedUniqueNumber -InputObject @(62, 50, 62)
    .OUTPUTS
        Long array.
    #>
    [CmdletBinding()]
    [OutputType([long[]], [object[]])]
    param([AllowNull()] [object] $InputObject)

    $set = [Collections.Generic.SortedSet[long]]::new()
    foreach ($item in @(Get-AvmIssueTriageJsonArrayItem -InputObject $InputObject)) {
        if ($null -ne $item) { [void]$set.Add([long]$item) }
    }
    return , [long[]]@($set)
}
