$identityHelpers = Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'Avm.Authoring' 'Private' 'Objects'
. (Join-Path $identityHelpers 'ConvertFrom-AvmStrictJson.ps1')
. (Join-Path $identityHelpers 'Get-AvmWorkflowModuleIdentityMap.ps1')

function Publish-RepositoryMonorepoVariable {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $Value
    )

    $variables = 'repos/Azure/avm/actions/variables'
    $endpoint = "$variables/$name"
    $arguments = @('api', '--hostname', 'github.com', '--header', 'Accept: application/vnd.github+json',
        '--header', 'X-GitHub-Api-Version: 2022-11-28', '--header', 'Cache-Control: no-cache')
    $environment = @{ GH_TOKEN = $env:AVM_MONOREPO_VARIABLE_TOKEN }
    $readArguments = $arguments + @('--method', 'GET', $endpoint)
    $response = Invoke-RepositorySyncProcess -Command gh -Arguments $readArguments -EnvVars $environment -TimeoutSec 60
    $method = 'PATCH'
    $previousValue = $null
    if ($response.ExitCode -eq 0) {
        $variable = ConvertFrom-AvmStrictJson -Json $response.StdOut
        if ($variable['name'] -cne $name -or $variable['value'] -isnot [string]) {
            throw [InvalidOperationException]::new("GitHub returned a malformed $name variable.")
        }
        $previousValue = $variable['value']
    }
    elseif ($response.StdErr -match '\bHTTP 404\b') {
        $method = 'POST'
        $endpoint = $variables
    }
    else {
        throw [InvalidOperationException]::new("Reading $name failed (gh exit $($response.ExitCode)).")
    }
    if ($value -ceq $previousValue) { return }
    $request = [IO.Path]::GetTempFileName()
    try {
        [IO.File]::WriteAllText($request, (ConvertTo-Json -InputObject @{ name = $name; value = $value } -Compress))
        $response = Invoke-RepositorySyncProcess -Command gh `
            -Arguments ($arguments + @('--method', $method, $endpoint, '--input', $request)) `
            -EnvVars $environment -TimeoutSec 60
        if ($response.ExitCode -ne 0) {
            throw [InvalidOperationException]::new("Writing $name failed (gh exit $($response.ExitCode)); re-read before retrying.")
        }
    }
    finally {
        Remove-Item -LiteralPath $request -Force
    }
    for ($attempt = 0; $attempt -le 3; $attempt++) {
        $response = Invoke-RepositorySyncProcess -Command gh -Arguments $readArguments -EnvVars $environment -TimeoutSec 60
        $unchanged = $response.ExitCode -ne 0 -and $null -eq $previousValue -and $response.StdErr -match '\bHTTP 404\b'
        if ($response.ExitCode -eq 0) {
            $variable = ConvertFrom-AvmStrictJson -Json $response.StdOut
            if ($variable['name'] -ceq $name -and $variable['value'] -ceq $value) { return }
            $unchanged = $variable['name'] -ceq $name -and $variable['value'] -ceq $previousValue
        }
        if (-not $unchanged -or $attempt -eq 3) {
            throw [InvalidOperationException]::new("$name write was acknowledged but readback did not confirm it. Inspect the variable before retrying.")
        }
        Start-Sleep -Seconds (5 * ($attempt + 1))
    }
}

function Publish-RepositoryMonorepoTestConfiguration {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [System.Collections.IDictionary] $ModulePaths,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $IdentityFiles
    )

    $identities = @{}
    foreach ($file in $IdentityFiles) {
        $identity = ConvertFrom-AvmStrictJson -Json ([IO.File]::ReadAllText($file))
        $path = $identity['modulePath']
        if ($path -cnotin @($ModulePaths.Values) -or $identities.ContainsKey($path)) {
            throw [InvalidOperationException]::new("Unexpected or duplicate verified identity for '$path'; nothing was published.")
        }
        $identities[$path] = $identity
    }
    $missing = @($ModulePaths.Values | Where-Object { -not $identities.ContainsKey($_) } | Sort-Object -CaseSensitive)
    if ($missing.Count -gt 0) {
        throw [InvalidOperationException]::new("This run did not verify $($missing -join ', '); Azure/avm test variables keep their previous values.")
    }
    $tenants = @($identities.Values | ForEach-Object { $_['tenantId'] } | Sort-Object -Unique -CaseSensitive)
    $pools = @($identities.Values | ForEach-Object { $_['subscriptionIds'] } | Sort-Object -Unique -CaseSensitive)
    $tenant = [guid]::Empty
    if ($tenants.Count -ne 1 -or $pools.Count -ne 1 -or $pools[0] -isnot [string] -or $pools[0] -cnotmatch '^\[\{' -or
        -not [guid]::TryParseExact($tenants[0], 'D', [ref]$tenant) -or $tenant -eq [guid]::Empty) {
        throw [InvalidOperationException]::new('Verified module identities disagree on, or lack, the test tenant and subscription pool; nothing was published.')
    }
    $clients = [ordered]@{}
    foreach ($path in $identities.Keys | Sort-Object -CaseSensitive) { $clients[$path] = $identities[$path]['clientId'] }
    $values = [ordered]@{
        ARM_TENANT_ID         = $tenants[0]
        TEST_SUBSCRIPTION_IDS = $pools[0]
        TEST_CLIENT_IDS       = ConvertTo-Json -InputObject $clients -Compress
    }
    $null = Get-AvmWorkflowModuleIdentityMap -ModuleClientIds $values.TEST_CLIENT_IDS -Terraform
    foreach ($name in $values.Keys) {
        if ([Text.Encoding]::UTF8.GetByteCount($values[$name]) -gt 48KB) {
            throw [InvalidOperationException]::new("$name exceeds the 48 KB Actions variable limit; nothing was published.")
        }
    }
    if (-not $PSCmdlet.ShouldProcess('Azure/avm', 'Publish Terraform monorepo test variables')) { return }
    if ($env:AVM_OFFLINE -eq '1' -or [string]::IsNullOrWhiteSpace($env:AVM_MONOREPO_VARIABLE_TOKEN)) {
        throw [InvalidOperationException]::new('Monorepo identity publication requires an Azure/avm-scoped app token and online mode.')
    }
    foreach ($name in $values.Keys) { Publish-RepositoryMonorepoVariable -Name $name -Value $values[$name] }
}
