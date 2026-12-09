#Requires -Version 7.4

function Get-AvmIssueTriagePaginatedItem {
    <#
    .SYNOPSIS
        Flatten `gh api --paginate --slurp` output for array endpoints.
    .DESCRIPTION
        Throws when any page is not an array, so a malformed response is never read as an empty result.
    .PARAMETER PaginatedResponse
        Slurped pages: an array whose items are the arrays returned by each page.
    .EXAMPLE
        Get-AvmIssueTriagePaginatedItem -PaginatedResponse (Invoke-AvmIssueTriageGitHubCli -ArgumentList @('api', '--paginate', '--slurp', 'repos/Azure/bicep-registry-modules/issues/7593/events'))
    .OUTPUTS
        Each item of every page, one at a time.
    #>
    [CmdletBinding()]
    [OutputType([object], [array])]
    param([AllowNull()] [object] $PaginatedResponse)

    foreach ($page in @(Get-AvmIssueTriageJsonArrayItem -InputObject $PaginatedResponse)) {
        if ($page -is [Collections.IDictionary] -or $page -is [string] -or $null -eq $page) {
            throw [IO.InvalidDataException]::new('Expected every page of a paginated collection to be an array.')
        }
        foreach ($item in $page) { , $item }
    }
}
