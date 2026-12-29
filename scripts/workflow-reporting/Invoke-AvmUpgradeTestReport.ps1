#Requires -Version 7.4

function ConvertTo-AvmUpgradeTestComment {
    <#
    .SYNOPSIS
        Build one pull request comment from downloaded upgrade test artifacts.
    .DESCRIPTION
        Each module has a folder named by its ID, with examples.json listing
        its examples and one <example>.md report per example. A module or
        example without its file is named, so a missing result never looks
        like a pass. Reports come from jobs that ran pull request code, so
        mentions in them are neutralized. Reports too long for a comment are
        cut to their result lines.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [object[]] $Module,
        [Parameter(Mandatory)] [string] $ArtifactPath,
        [Parameter(Mandatory)] [string] $HeadSha,
        [Parameter(Mandatory)] [string] $RunUrl
    )

    $namePattern = '\A[A-Za-z0-9][A-Za-z0-9._-]*\z'
    $reports = [Collections.Generic.List[string]]::new()
    foreach ($entry in $Module) {
        $id = [string]$entry['moduleId']
        if ($id -cnotmatch $namePattern) { throw [IO.InvalidDataException]::new('An upgrade test module ID is invalid.') }
        $path = [string]$entry['modulePath']
        $title = if ($path) { "### ``$path`` upgrade test" } else { '### Upgrade test' }
        $results = Join-Path $ArtifactPath $id
        $list = Join-Path $results 'examples.json'
        if (-not (Test-Path -LiteralPath $list -PathType Leaf)) {
            $reports.Add("${title}: NOT RUN`n`nThe examples to test could not be determined; see the run.")
            continue
        }
        $examples = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($list)) -NoEnumerate
        if ($examples -isnot [array] -or @($examples | Where-Object { $_ -isnot [string] -or $_ -cnotmatch $namePattern }).Count -gt 0) {
            throw [IO.InvalidDataException]::new("The upgrade test list for '$id' is invalid.")
        }
        if ($examples.Count -eq 0) {
            $reports.Add("${title}: NOT RUN`n`nThere is nothing to test: the module has no release, or its ``.avm/upgrade-test.json`` skips the test.")
        }
        foreach ($example in $examples) {
            $file = Join-Path $results "$example.md"
            $reports.Add($(if (Test-Path -LiteralPath $file -PathType Leaf) {
                        [regex]::Replace([IO.File]::ReadAllText($file).Trim(), '\A### Upgrade test', { $title })
                    }
                    else { "$title ``$example``: NO REPORT`n`nThe job ended before it could upload a report; see the run." }))
        }
    }
    $heading = "## Upgrade test results for ``$($HeadSha.Substring(0, 7))``"
    $footer = "[View the run]($RunUrl)"
    $body = (@($heading) + $reports + $footer) -join "`n`n"
    if ($body.Length -gt 60000) {
        $results = $reports | ForEach-Object { '- ' + ($_ -split "`n", 2)[0].TrimStart('#', ' ') }
        $body = @($heading, 'The reports are too long for a comment. They are in the job summaries.', ($results -join "`n"), $footer) -join "`n`n"
    }
    $body = [regex]::Replace($body, '(?i)&(?:commat|#0*64|#x0*40);?', '@')
    return [regex]::Replace($body, '(?<![A-Za-z0-9])@(?=[A-Za-z0-9])', "@$([char]0x200B)")
}

function Invoke-AvmUpgradeTestReport {
    <#
    .SYNOPSIS
        Publish Terraform upgrade test reports in one pull request comment.
    .DESCRIPTION
        Runs in the trusted Tools action's Avm.Authoring module scope with
        Invoke-AvmWorkflowReport.ps1 loaded, and reads the run and pull
        request from the GitHub Actions environment. Replaces the comment of
        an earlier attempt. Results for a commit that is no longer the pull
        request head are left out.
    .PARAMETER ModulesJson
        Matrix of the tested modules: { "include": [ { "moduleId", "modulePath" } ] }.
    .PARAMETER ArtifactPath
        Directory holding the merged upgrade test artifacts, one folder per module.
    .PARAMETER WhatIf
        Build the comment without publishing it.
    .PARAMETER Confirm
        Request confirmation before publishing the comment.
    .EXAMPLE
        Invoke-AvmUpgradeTestReport -ModulesJson $env:REPORT_MODULES -ArtifactPath $env:REPORT_ARTIFACTS
    .OUTPUTS
        Boolean: whether this attempt's comment is the one on the pull request.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [string] $ModulesJson,
        [Parameter(Mandatory)] [string] $ArtifactPath
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'
    $pullRequest = (ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($env:GITHUB_EVENT_PATH)) -AsHashtable)['pull_request']
    $number = [int]${pullRequest}?['number']
    $head = [string]${pullRequest}?['head']?['sha']
    if ($number -lt 1 -or $head -cnotmatch '\A[0-9a-f]{40}\z') {
        throw [IO.InvalidDataException]::new('Upgrade test results need the pull request that requested them.')
    }
    $repository = $env:GITHUB_REPOSITORY
    $modules = @((ConvertFrom-Json -InputObject $ModulesJson -AsHashtable)['include'])
    $body = ConvertTo-AvmUpgradeTestComment -Module $modules -ArtifactPath $ArtifactPath -HeadSha $head `
        -RunUrl "$env:GITHUB_SERVER_URL/$repository/actions/runs/$env:GITHUB_RUN_ID"
    $current = [string](Invoke-AvmGitHubApi -Endpoint "repos/$repository/pulls/$number")['head']['sha']
    if ($current -cne $head) {
        [IO.File]::AppendAllText($env:GITHUB_STEP_SUMMARY, "The pull request moved on from ``$($head.Substring(0, 7))``, so its upgrade test results were not posted.`n")
        return $false
    }
    if (-not $PSCmdlet.ShouldProcess("$repository PR $number", 'Publish upgrade test results')) { return $false }
    return Publish-AvmMonorepoFeedback -Repository $repository -PullRequest $number -Body $body `
        -RunNumber $env:GITHUB_RUN_NUMBER -RunAttempt $env:GITHUB_RUN_ATTEMPT -Marker 'avm-terraform-upgrade-test'
}
