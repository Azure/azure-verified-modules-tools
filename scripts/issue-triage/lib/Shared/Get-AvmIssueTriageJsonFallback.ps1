#Requires -Version 7.4

function Get-AvmIssueTriageJsonFallback {
    <#
    .SYNOPSIS
        Apply jq's `//` operator: return Fallback when Value is null or false.
    .PARAMETER Value
        Value to return when it is truthy.
    .PARAMETER Fallback
        Value to return when Value is null or false.
    .EXAMPLE
        Get-AvmIssueTriageJsonFallback -Value $issue['title'] -Fallback ''
    .OUTPUTS
        Value or Fallback, unchanged.
    #>
    [CmdletBinding()]
    [OutputType([object], [object[]])]
    param([AllowNull()] [object] $Value, [AllowNull()] [object] $Fallback)

    if (Test-AvmIssueTriageJsonTruthy -Value $Value) { return , $Value }
    return , $Fallback
}
