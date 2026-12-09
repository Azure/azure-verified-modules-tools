#Requires -Version 7.4

function Test-AvmIssueTriageJsonTrue {
    <#
    .SYNOPSIS
        Test whether a value is the JSON boolean true, like jq `== true`.
    .PARAMETER Value
        Parsed JSON value to test.
    .EXAMPLE
        Test-AvmIssueTriageJsonTrue -Value $status['complete']
    .OUTPUTS
        Boolean.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()] [object] $Value)

    return $Value -is [bool] -and $Value
}
