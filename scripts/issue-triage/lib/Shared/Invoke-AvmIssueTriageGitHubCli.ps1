#Requires -Version 7.4

function Invoke-AvmIssueTriageGitHubCli {
    <#
    .SYNOPSIS
        Run a read-only gh command and parse its JSON standard output.
    .DESCRIPTION
        Invokes gh through Invoke-AvmProcess with an argument array and the shared
        network retry policy. A non-zero exit throws AvmGitHubException with gh's
        error text so callers can record it without failing the job.
        The shared Invoke-AvmGitHubApi helper forces GH_HOST=github.com.
        That would bypass the gh-aw DIFC proxy, which routes pre-agent gh calls.
        It also does not support GraphQL or `--paginate --slurp`.
        This wrapper keeps the caller's GH_HOST so the proxy still applies.
    .PARAMETER ArgumentList
        Arguments passed verbatim to gh.
    .PARAMETER TimeoutSec
        Optional per-invocation timeout; 0 disables it.
    .PARAMETER Raw
        Return standard output as text instead of parsing it as JSON.
    .EXAMPLE
        Invoke-AvmIssueTriageGitHubCli -ArgumentList @('api', 'repos/Azure/bicep-registry-modules/issues/7593')
    .OUTPUTS
        Parsed JSON from ConvertFrom-AvmIssueTriageJson, or a string when Raw is set.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary], [System.Collections.Generic.List[object]], [object[]], [string])]
    param(
        [Parameter(Mandatory)] [string[]] $ArgumentList,
        [ValidateRange(0, 3600)] [int] $TimeoutSec = 0,
        [switch] $Raw
    )

    $gh = Get-AvmApplicationPath -Name gh
    $result = Invoke-AvmProcess -FilePath $gh -ArgumentList $ArgumentList -IgnoreExitCode -RetryNetworkFailure `
        -TimeoutSec $TimeoutSec -Label "gh $($ArgumentList[0]) $($ArgumentList[1])" `
        -EnvVars @{ GH_PROMPT_DISABLED = '1'; GH_DEBUG = $null; NO_COLOR = '1'; GH_PAGER = $null }
    if ($result.ExitCode -ne 0) {
        $detail = ([string]$result.StdErr).Trim()
        if (-not $detail) { $detail = "gh exited with code $($result.ExitCode)" }
        $statusCode = 0
        $statusMatch = [regex]::Match($detail, '\(HTTP (?<code>\d{3})\)')
        if ($statusMatch.Success) { $statusCode = [int]$statusMatch.Groups['code'].Value }
        throw [AvmGitHubException]::new($detail, $statusCode)
    }
    if ($Raw) { return [string]$result.StdOut }
    return , (ConvertFrom-AvmIssueTriageJson -Json ([string]$result.StdOut))
}
