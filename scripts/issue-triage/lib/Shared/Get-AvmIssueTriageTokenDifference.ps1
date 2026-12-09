#Requires -Version 7.4

function Get-AvmIssueTriageTokenDifference {
    <#
    .SYNOPSIS
        Apply jq array subtraction to token lists, preserving order.
    .PARAMETER Left
        Tokens to keep unless they appear in Right.
    .PARAMETER Right
        Tokens to remove.
    .EXAMPLE
        Get-AvmIssueTriageTokenDifference -Left @('account', 'blob') -Right @('account')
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
    return , [string[]]@($Left | Where-Object { -not $rightSet.Contains($_) })
}
