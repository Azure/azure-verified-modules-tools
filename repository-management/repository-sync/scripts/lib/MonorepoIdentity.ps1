$identityHelpers = Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'Avm.Authoring' 'Private' 'Objects'
. (Join-Path $identityHelpers 'ConvertFrom-AvmStrictJson.ps1')
. (Join-Path $identityHelpers 'Get-AvmWorkflowModuleIdentityMap.ps1')

function Publish-RepositoryMonorepoClientId {
    param(
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $ClientId
    )

    if ($env:AVM_OFFLINE -eq '1' -or [string]::IsNullOrWhiteSpace($env:AVM_MONOREPO_VARIABLE_TOKEN)) {
        throw [InvalidOperationException]::new('Monorepo identity publication requires an Azure/avm-scoped app token and online mode.')
    }
    $variables = 'repos/Azure/avm/actions/variables'
    $name = 'TEST_CLIENT_IDS'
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
            throw [InvalidOperationException]::new('GitHub returned a malformed TEST_CLIENT_IDS variable.')
        }
        $previousValue = $variable['value']
        $mapping = Get-AvmWorkflowModuleIdentityMap -ModuleClientIds $previousValue -Terraform
    }
    elseif ($response.StdErr -match '\bHTTP 404\b') {
        $method = 'POST'
        $endpoint = $variables
        $mapping = @{}
    }
    else {
        throw [InvalidOperationException]::new("Reading TEST_CLIENT_IDS failed (gh exit $($response.ExitCode)).")
    }
    if ($mapping[$ModulePath] -ceq $ClientId) { return }
    $mapping[$ModulePath] = $ClientId
    $ordered = [ordered]@{}
    foreach ($path in $mapping.Keys | Sort-Object -CaseSensitive) { $ordered[$path] = $mapping[$path] }
    $value = ConvertTo-Json -InputObject $ordered -Compress
    $null = Get-AvmWorkflowModuleIdentityMap -ModuleClientIds $value -Terraform
    if ([Text.Encoding]::UTF8.GetByteCount($value) -gt 48KB) {
        throw [InvalidOperationException]::new('TEST_CLIENT_IDS exceeds the 48 KB Actions variable limit.')
    }
    $request = [IO.Path]::GetTempFileName()
    try {
        [IO.File]::WriteAllText($request, (ConvertTo-Json -InputObject @{ name = $name; value = $value } -Compress))
        $response = Invoke-RepositorySyncProcess -Command gh `
            -Arguments ($arguments + @('--method', $method, $endpoint, '--input', $request)) `
            -EnvVars $environment -TimeoutSec 60
        if ($response.ExitCode -ne 0) {
            throw [InvalidOperationException]::new("Writing TEST_CLIENT_IDS failed (gh exit $($response.ExitCode)); re-read before retrying.")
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
            throw [InvalidOperationException]::new('TEST_CLIENT_IDS write was acknowledged but readback did not confirm it. Inspect the variable before retrying.')
        }
        Start-Sleep -Seconds (5 * ($attempt + 1))
    }
}
