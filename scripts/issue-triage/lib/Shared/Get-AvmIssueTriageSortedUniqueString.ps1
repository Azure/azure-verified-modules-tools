#Requires -Version 7.4

function Get-AvmIssueTriageSortedUniqueString {
    <#
    .SYNOPSIS
        Sort strings ordinally and remove duplicates, matching jq `unique` on strings.
    .PARAMETER InputObject
        Array of values; null items are skipped and others are converted to strings.
    .EXAMPLE
        Get-AvmIssueTriageSortedUniqueString -InputObject @('b', 'a', 'b')
    .OUTPUTS
        String array.
    #>
    [CmdletBinding()]
    [OutputType([string[]], [object[]])]
    param([AllowNull()] [object] $InputObject)

    $set = [Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    foreach ($item in @(Get-AvmIssueTriageJsonArrayItem -InputObject $InputObject)) {
        if ($null -ne $item) { [void]$set.Add([string]$item) }
    }
    return , [string[]]@($set)
}
