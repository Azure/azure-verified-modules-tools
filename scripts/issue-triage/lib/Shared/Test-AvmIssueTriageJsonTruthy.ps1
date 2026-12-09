#Requires -Version 7.4

function Test-AvmIssueTriageJsonTruthy {
    <#
    .SYNOPSIS
        Test a value with jq truthiness: only null and false are false.
    .PARAMETER Value
        Parsed JSON value to test.
    .EXAMPLE
        Test-AvmIssueTriageJsonTruthy -Value 0
    .OUTPUTS
        Boolean.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()] [object] $Value)

    return -not ($null -eq $Value -or ($Value -is [bool] -and -not $Value))
}
