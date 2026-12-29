#Requires -Version 7.4

function ConvertTo-AvmIssueTriageSortedNumberJson {
    <#
    .SYNOPSIS
        Return jq `unique | sort` of the numbers in an array, failing on any non-number.
    .PARAMETER InputObject
        Array of scalars to sort and deduplicate.
    .EXAMPLE
        ConvertTo-AvmIssueTriageSortedNumberJson -InputObject @(62, 50, 62)
    .OUTPUTS
        String with the compact JSON array.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()] [object] $InputObject)

    $sorted = Get-AvmIssueTriageStableSortedItem -InputObject @(Get-AvmIssueTriageJsonArrayItem -InputObject $InputObject) -Comparison { param($a, $b) Compare-AvmIssueTriageJsonScalar $a $b }
    $unique = [Collections.Generic.List[object]]::new()
    foreach ($value in $sorted) {
        if ($value -is [Collections.ICollection] -and $value -isnot [string]) { throw [IO.InvalidDataException]::new('Expected scalar values.') }
        if ($unique.Count -eq 0 -or (Compare-AvmIssueTriageJsonScalar $unique[$unique.Count - 1] $value) -ne 0) { $unique.Add($value) }
    }
    return ConvertTo-AvmIssueTriageJson -InputObject $unique -Compress
}
