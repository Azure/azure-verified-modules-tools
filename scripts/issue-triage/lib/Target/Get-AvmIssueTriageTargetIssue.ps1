#Requires -Version 7.4

function Get-AvmIssueTriageTargetIssue {
    <#
    .SYNOPSIS
        Fetch the target issue once per run and replay the result or failure to later callers.
    .DESCRIPTION
        A failed or invalid response is cached as the error, so every section sees the same failure without refetching.
    .PARAMETER Repository
        Repository that owns the issue, in owner/name form.
    .PARAMETER IssueNumber
        Issue to fetch.
    .PARAMETER Cache
        Run-scoped dictionary that holds the fetched issue or the failure.
    .EXAMPLE
        Get-AvmIssueTriageTargetIssue -Repository Azure/bicep-registry-modules -IssueNumber 7593 -Cache $cache
    .OUTPUTS
        OrderedDictionary with the GitHub issue object.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary], [object[]])]
    param(
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [string] $IssueNumber,
        [Parameter(Mandatory)] [hashtable] $Cache
    )

    if (-not $Cache.ContainsKey('Issue') -and -not $Cache.ContainsKey('IssueError')) {
        try {
            $Cache['Issue'] = Invoke-AvmIssueTriageGitHubCli -ArgumentList @('api', "repos/$Repository/issues/$IssueNumber")
            if ($Cache['Issue'] -isnot [Collections.IDictionary]) {
                $Cache.Remove('Issue')
                throw [IO.InvalidDataException]::new("GitHub returned an invalid issue object for #$IssueNumber.")
            }
        }
        catch {
            $Cache['IssueError'] = $_
        }
    }
    if ($Cache.ContainsKey('IssueError')) { throw $Cache['IssueError'] }
    return , $Cache['Issue']
}
