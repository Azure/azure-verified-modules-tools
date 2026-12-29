function Test-AvmRepositorySyncManaged {
    <#
    .SYNOPSIS
        Report whether repository sync already manages a repository.
    .DESCRIPTION
        Repository sync creates a stable branch ruleset, so its name shows
        whether sync owns the property.
    .PARAMETER Repository
        Repository as owner/name.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [string] $Repository
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $rulesets = @(Invoke-AvmGitHubApi -Endpoint "repos/$Repository/rulesets?includes_parents=false&per_page=100")
    return @($rulesets | Where-Object {
            $_ -is [System.Collections.IDictionary] -and
            $_['name'] -cin @('Azure Verified Modules', 'Publishing: only the AVM App can push')
        }).Count -gt 0
}
