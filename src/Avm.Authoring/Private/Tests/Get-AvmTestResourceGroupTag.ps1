function Get-AvmTestResourceGroupTag {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $TestName
    )

    if ([string]::IsNullOrWhiteSpace($ModulePath) -or [string]::IsNullOrWhiteSpace($TestName)) {
        throw [System.ArgumentException]::new('Resource-group origin tags require a module path and test name.')
    }
    $tags = [ordered]@{
        'avm-module'  = if ($env:AVM_TEST_MODULE_PATH) { $env:AVM_TEST_MODULE_PATH } else { $ModulePath }
        'avm-test'    = $TestName
        'avm-created' = [datetime]::UtcNow.ToString('O', [Globalization.CultureInfo]::InvariantCulture)
    }
    if ($env:GITHUB_ACTIONS -ceq 'true') {
        $required = @{
            'avm-source-repo' = $env:GITHUB_REPOSITORY
            'avm-run-id'      = $env:GITHUB_RUN_ID
            'avm-run-attempt' = $env:GITHUB_RUN_ATTEMPT
        }
        foreach ($name in $required.Keys) {
            if ([string]::IsNullOrWhiteSpace([string]$required[$name])) {
                throw [System.InvalidOperationException]::new(
                    "GitHub Actions resource-group origin tag '$name' is unavailable."
                )
            }
            $tags[$name] = [string]$required[$name]
        }
        if ([string]::IsNullOrWhiteSpace($env:GITHUB_SERVER_URL)) {
            throw [System.InvalidOperationException]::new('GitHub Actions run URL cannot be constructed without GITHUB_SERVER_URL.')
        }
        $tags['avm-run-url'] = "$($env:GITHUB_SERVER_URL.TrimEnd('/'))/$env:GITHUB_REPOSITORY/actions/runs/$env:GITHUB_RUN_ID"
        $pullRequest = [regex]::Match([string]$env:GITHUB_REF, '^refs/pull/([1-9][0-9]*)/merge$')
        if ($pullRequest.Success) {
            $tags['avm-pr'] = $pullRequest.Groups[1].Value
        }
    }
    foreach ($name in $tags.Keys) {
        if ($name.Length -gt 512 -or [string]$tags[$name] -match '[\u0000-\u001F]' -or
            ([string]$tags[$name]).Length -gt 256) {
            throw [System.InvalidOperationException]::new(
                "Resource-group origin tag '$name' exceeds Azure tag limits or contains a control character."
            )
        }
    }
    return $tags
}
