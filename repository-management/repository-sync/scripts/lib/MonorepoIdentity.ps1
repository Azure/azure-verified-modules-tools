$identityHelpers = Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'Avm.Authoring' 'Private' 'Objects'
. (Join-Path $identityHelpers 'ConvertFrom-AvmStrictJson.ps1')
. (Join-Path $identityHelpers 'Get-AvmWorkflowModuleIdentityMap.ps1')

function Publish-RepositoryMonorepoVariable {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $Value,
        [string] $ModulePath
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
    if ($ModulePath) {
        $mapping = if ($null -eq $previousValue) { @{} }
        else { Get-AvmWorkflowModuleIdentityMap -ModuleClientIds $previousValue -Terraform }
        if ($mapping[$ModulePath] -ceq $value) { return }
        $mapping[$ModulePath] = $value
        $ordered = [ordered]@{}
        foreach ($path in $mapping.Keys | Sort-Object -CaseSensitive) { $ordered[$path] = $mapping[$path] }
        $value = ConvertTo-Json -InputObject $ordered -Compress
        $null = Get-AvmWorkflowModuleIdentityMap -ModuleClientIds $value -Terraform
    }
    if ($value -ceq $previousValue) { return }
    if ([Text.Encoding]::UTF8.GetByteCount($value) -gt 48KB) {
        throw [InvalidOperationException]::new("$name exceeds the 48 KB Actions variable limit.")
    }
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
    param(
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $TestSettings
    )

    if ($env:AVM_OFFLINE -eq '1' -or [string]::IsNullOrWhiteSpace($env:AVM_MONOREPO_VARIABLE_TOKEN)) {
        throw [InvalidOperationException]::new('Monorepo identity publication requires an Azure/avm-scoped app token and online mode.')
    }
    Publish-RepositoryMonorepoVariable -Name 'ARM_TENANT_ID' -Value $TestSettings.tenantId
    $subscriptions = ConvertTo-Json -InputObject $TestSettings.subscriptions -Compress
    Publish-RepositoryMonorepoVariable -Name 'TEST_SUBSCRIPTION_IDS' -Value $subscriptions
    Publish-RepositoryMonorepoVariable -Name 'TEST_CLIENT_IDS' -Value $TestSettings.clientId -ModulePath $ModulePath
}
