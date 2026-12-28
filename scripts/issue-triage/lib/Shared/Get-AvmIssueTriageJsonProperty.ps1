#Requires -Version 7.4

function Get-AvmIssueTriageJsonProperty {
    <#
    .SYNOPSIS
        Navigate a parsed JSON value with jq null propagation (`.a.b.c`).
    .DESCRIPTION
        Missing keys and null parents yield $null. Indexing a non-object value throws,
        as jq does.
    .PARAMETER InputObject
        Parsed JSON value to navigate.
    .PARAMETER Path
        Property names to follow, outermost first.
    .EXAMPLE
        Get-AvmIssueTriageJsonProperty -InputObject $issue -Path 'closed_by', 'login'
    .OUTPUTS
        The value at Path, or $null.
    #>
    [CmdletBinding()]
    [OutputType([object], [object[]])]
    param(
        [AllowNull()] [object] $InputObject,
        [Parameter(Mandatory)] [string[]] $Path
    )

    $value = $InputObject
    foreach ($name in $Path) {
        if ($null -eq $value) { return $null }
        if ($value -isnot [Collections.IDictionary]) {
            throw [IO.InvalidDataException]::new("Cannot index $($value.GetType().Name) with '$name'.")
        }
        if ($value.Contains($name)) { $value = $value[$name] } else { $value = $null }
    }
    return , $value
}
