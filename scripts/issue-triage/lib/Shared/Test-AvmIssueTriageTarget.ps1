#Requires -Version 7.4

function Test-AvmIssueTriageTarget {
    <#
    .SYNOPSIS
        Test that the repository is in owner/name form and the issue number is a positive integer.
    .PARAMETER Repository
        Repository to validate.
    .PARAMETER IssueNumber
        Issue number to validate.
    .EXAMPLE
        Test-AvmIssueTriageTarget -Repository Azure/bicep-registry-modules -IssueNumber 7593
    .OUTPUTS
        Boolean.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyString()] [string] $Repository, [AllowEmptyString()] [string] $IssueNumber)

    return $Repository -cmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' -and $IssueNumber -cmatch '^[1-9][0-9]*$'
}
