$identityHelpers = Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'Avm.Authoring' 'Private' 'Objects'
. (Join-Path $identityHelpers 'ConvertFrom-AvmStrictJson.ps1')
. (Join-Path $identityHelpers 'Get-AvmWorkflowModuleIdentityMap.ps1')

function Get-RepositoryMonorepoVariableArgument {
    @('api', '--hostname', 'github.com', '--header', 'Accept: application/vnd.github+json',
        '--header', 'X-GitHub-Api-Version: 2022-11-28', '--header', 'Cache-Control: no-cache')
}

function Get-RepositoryMonorepoVariable {
    param([Parameter(Mandatory)] [string] $Name)

    $response = Invoke-RepositorySyncProcess -Command gh -TimeoutSec 60 `
        -Arguments ((Get-RepositoryMonorepoVariableArgument) + @('--method', 'GET', "repos/Azure/avm/actions/variables/$Name")) `
        -EnvVars @{ GH_TOKEN = $env:AVM_MONOREPO_VARIABLE_TOKEN }
    if ($response.ExitCode -ne 0) {
        if ($response.StdErr -match '\bHTTP 404\b') { return $null }
        throw [InvalidOperationException]::new("Reading $Name failed (gh exit $($response.ExitCode)).")
    }
    $variable = ConvertFrom-AvmStrictJson -Json $response.StdOut
    if ($variable['name'] -cne $Name -or $variable['value'] -isnot [string]) {
        throw [InvalidOperationException]::new("GitHub returned a malformed $Name variable.")
    }
    return $variable['value']
}

function Publish-RepositoryMonorepoVariable {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $Value
    )

    $variables = 'repos/Azure/avm/actions/variables'
    $endpoint = "$variables/$name"
    $arguments = Get-RepositoryMonorepoVariableArgument
    $environment = @{ GH_TOKEN = $env:AVM_MONOREPO_VARIABLE_TOKEN }
    $readArguments = $arguments + @('--method', 'GET', $endpoint)
    $previousValue = Get-RepositoryMonorepoVariable -Name $Name
    $method = 'PATCH'
    if ($null -eq $previousValue) {
        $method = 'POST'
        $endpoint = $variables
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

function Test-RepositoryMonorepoPublicationSuperseded {
    param(
        [Parameter(Mandatory)] [long] $RunId,
        [Parameter(Mandatory)] [string[]] $RunModuleIds
    )

    $repository = 'Azure/azure-verified-modules-tools'
    $environment = @{ GH_TOKEN = $env:GH_TOKEN }
    $arguments = Get-RepositoryMonorepoVariableArgument
    $response = Invoke-RepositorySyncProcess -Command gh -Arguments ($arguments + @("repos/$repository/actions/runs/$RunId")) `
        -EnvVars $environment -TimeoutSec 60
    if ($response.ExitCode -ne 0) { throw [InvalidOperationException]::new("Reading workflow run $RunId failed (gh exit $($response.ExitCode)).") }
    $current = ConvertFrom-AvmStrictJson -Json $response.StdOut
    $response = Invoke-RepositorySyncProcess -Command gh -TimeoutSec 60 -EnvVars $environment -Arguments ($arguments + @(
            "repos/$repository/actions/workflows/$($current['workflow_id'])/runs?branch=main&per_page=100"))
    if ($response.ExitCode -ne 0) { throw [InvalidOperationException]::new("Listing sync runs failed (gh exit $($response.ExitCode)).") }
    $started = [datetimeoffset]$current['run_started_at']
    foreach ($run in (ConvertFrom-AvmStrictJson -Json $response.StdOut)['workflow_runs']) {
        # run-name records '<apply|plan>: <repositories>' because the runs API omits dispatch inputs.
        $title = [regex]::Match([string]$run['display_title'], '\((apply|plan): ([^)]*)\)\z')
        # Only a newer run that is still running or succeeded will publish (or has published).
        if ($run['id'] -eq $RunId -or ($run['status'] -ceq 'completed' -and $run['conclusion'] -cne 'success') -or
            [datetimeoffset]$run['run_started_at'] -le $started -or -not $title.Success -or $title.Groups[1].Value -cne 'apply') { continue }
        $selected = @($title.Groups[2].Value -split ',' | ForEach-Object Trim)
        if ($selected -ccontains 'All' -or @($RunModuleIds | Where-Object { $_ -cnotin $selected }).Count -eq 0) {
            return $run['html_url']
        }
    }
}

function Publish-RepositoryMonorepoTestConfiguration {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [System.Collections.IDictionary] $ModulePaths,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $RunModuleIds,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $IdentityFiles,
        [AllowEmptyCollection()] [string[]] $PausedModulePaths = @()
    )

    $required = @($RunModuleIds | Where-Object { $ModulePaths.Contains($_) } | ForEach-Object { $ModulePaths[$_] })
    $identities = @{}
    foreach ($file in $IdentityFiles) {
        $identity = ConvertFrom-AvmStrictJson -Json ([IO.File]::ReadAllText($file))
        $path = $identity['modulePath']
        if ($path -cnotin $required -or $identities.ContainsKey($path)) {
            throw [InvalidOperationException]::new("Unexpected or duplicate verified identity for '$path'; nothing was published.")
        }
        $identities[$path] = $identity
    }
    $missing = @($required | Where-Object { -not $identities.ContainsKey($_) } | Sort-Object -CaseSensitive)
    if ($required.Count -eq 0 -or $missing.Count -gt 0) {
        throw [InvalidOperationException]::new("This run did not verify $($missing -join ', '); Azure/avm test variables keep their previous values.")
    }
    $tenants = @($identities.Values | ForEach-Object { $_['tenantId'] } | Sort-Object -Unique -CaseSensitive)
    $pools = @($identities.Values | ForEach-Object { $_['subscriptionIds'] } | Sort-Object -Unique -CaseSensitive)
    $tenant = [guid]::Empty
    if ($tenants.Count -ne 1 -or $pools.Count -ne 1 -or $pools[0] -isnot [string] -or $pools[0] -cnotmatch '^\[\{' -or
        -not [guid]::TryParseExact($tenants[0], 'D', [ref]$tenant) -or $tenant -eq [guid]::Empty) {
        throw [InvalidOperationException]::new('Verified module identities disagree on, or lack, the test tenant and subscription pool; nothing was published.')
    }
    if (-not $PSCmdlet.ShouldProcess('Azure/avm', 'Publish Terraform monorepo test variables')) { return }
    if ($env:AVM_OFFLINE -eq '1' -or [string]::IsNullOrWhiteSpace($env:AVM_MONOREPO_VARIABLE_TOKEN)) {
        throw [InvalidOperationException]::new('Monorepo identity publication requires an Azure/avm-scoped app token and online mode.')
    }
    $full = @($ModulePaths.Values | Where-Object { $_ -cnotin $required }).Count -eq 0
    $clients = @{}
    if (-not $full) {
        $existing = Get-RepositoryMonorepoVariable -Name 'TEST_CLIENT_IDS'
        if ($null -ne $existing) { $clients = Get-AvmWorkflowModuleIdentityMap -ModuleClientIds $existing -Terraform }
        $absent = @($ModulePaths.Values | Where-Object {
                $_ -cnotin $required -and
                $_ -cnotin $PausedModulePaths -and
                -not $clients.Contains($_)
            } | Sort-Object -CaseSensitive)
        if ($absent.Count -gt 0) {
            throw [InvalidOperationException]::new("TEST_CLIENT_IDS has no entry for $($absent -join ', '); run a full sync of every configured test module. Nothing was published.")
        }
        if ((Get-RepositoryMonorepoVariable -Name 'ARM_TENANT_ID') -cne $tenants[0] -or
            (Get-RepositoryMonorepoVariable -Name 'TEST_SUBSCRIPTION_IDS') -cne $pools[0]) {
            throw [InvalidOperationException]::new('The test tenant or subscription pool changed; run a full sync of every configured test module to publish it. Nothing was published.')
        }
    }
    foreach ($path in $identities.Keys) { $clients[$path] = $identities[$path]['clientId'] }
    $ordered = [ordered]@{}
    foreach ($path in $clients.Keys | Sort-Object -CaseSensitive) { $ordered[$path] = $clients[$path] }
    # Tenant last: consumers keep the old tenant until the map and pool that match the new one are in place.
    $values = [ordered]@{
        TEST_CLIENT_IDS       = ConvertTo-Json -InputObject $ordered -Compress
        TEST_SUBSCRIPTION_IDS = $pools[0]
        ARM_TENANT_ID         = $tenants[0]
    }
    $null = Get-AvmWorkflowModuleIdentityMap -ModuleClientIds $values.TEST_CLIENT_IDS -Terraform
    if ([Text.Encoding]::UTF8.GetByteCount($values.TEST_CLIENT_IDS) -gt 48KB) {
        throw [InvalidOperationException]::new('TEST_CLIENT_IDS exceeds the 48 KB Actions variable limit; nothing was published.')
    }
    foreach ($name in $values.Keys) { Publish-RepositoryMonorepoVariable -Name $name -Value $values[$name] }
    $drift = @($values.Keys | Where-Object { (Get-RepositoryMonorepoVariable -Name $_) -cne $values[$_] })
    if ($drift.Count -gt 0) {
        throw [InvalidOperationException]::new("Final readback does not match $($drift -join ', '); the next full sync reconverges.")
    }
}
