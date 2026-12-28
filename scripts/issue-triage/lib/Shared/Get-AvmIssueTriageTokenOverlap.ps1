#Requires -Version 7.4

function Get-AvmIssueTriageTokenOverlap {
    <#
    .SYNOPSIS
        Return the ordinal sorted tokens present in both lists.
    .PARAMETER Left
        First token list.
    .PARAMETER Right
        Second token list.
    .EXAMPLE
        Get-AvmIssueTriageTokenOverlap -Left @('blob', 'storage') -Right @('storage')
    .OUTPUTS
        String array.
    #>
    [CmdletBinding()]
    [OutputType([string[]], [object[]])]
    param(
        [AllowEmptyCollection()] [string[]] $Left = @(),
        [AllowEmptyCollection()] [string[]] $Right = @()
    )

    $rightSet = [Collections.Generic.HashSet[string]]::new([string[]]@($Right), [StringComparer]::Ordinal)
    return , (Get-AvmIssueTriageSortedUniqueString -InputObject @($Left | Where-Object { $rightSet.Contains($_) }))
}
