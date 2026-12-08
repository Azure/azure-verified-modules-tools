function Get-AvmTestResourceGroupTag {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $TestName
    )

    $tags = [ordered]@{
        'avm-created' = [datetime]::UtcNow.ToString('O', [Globalization.CultureInfo]::InvariantCulture)
    }
    $module = if ($env:AVM_TEST_MODULE_PATH) { $env:AVM_TEST_MODULE_PATH } else { $ModulePath }
    if (-not [string]::IsNullOrWhiteSpace([string]$module)) { $tags['avm-module'] = [string]$module }
    if (-not [string]::IsNullOrWhiteSpace($TestName)) { $tags['avm-test'] = $TestName }
    if ($env:GITHUB_ACTIONS -ceq 'true') {
        $required = @{
            'avm-source-repo' = $env:GITHUB_REPOSITORY
            'avm-run-id'      = $env:GITHUB_RUN_ID
            'avm-run-attempt' = $env:GITHUB_RUN_ATTEMPT
        }
        foreach ($name in $required.Keys) {
            if ([string]::IsNullOrWhiteSpace([string]$required[$name])) {
                Write-AvmLog -Level Warning -Message "GitHub Actions resource-group origin tag '$name' is unavailable."
                continue
            }
            $tags[$name] = [string]$required[$name]
        }
        if ([string]::IsNullOrWhiteSpace($env:GITHUB_SERVER_URL)) {
            Write-AvmLog -Level Warning -Message 'GitHub Actions run URL is unavailable for resource-group origin tags.'
        }
        else {
            $tags['avm-run-url'] = "$($env:GITHUB_SERVER_URL.TrimEnd('/'))/$env:GITHUB_REPOSITORY/actions/runs/$env:GITHUB_RUN_ID"
        }
        $pullRequest = [regex]::Match([string]$env:GITHUB_REF, '^refs/pull/([1-9][0-9]*)/merge$')
        if ($pullRequest.Success) {
            $tags['avm-pr'] = $pullRequest.Groups[1].Value
        }
    }
    foreach ($name in @($tags.Keys)) {
        if ($name.Length -gt 512 -or [string]$tags[$name] -match '[\u0000-\u001F]' -or
            ([string]$tags[$name]).Length -gt 256) {
            Write-AvmLog -Level Warning -Message "Resource-group origin tag '$name' is invalid and will not be written."
            $tags.Remove($name)
        }
    }
    return $tags
}
