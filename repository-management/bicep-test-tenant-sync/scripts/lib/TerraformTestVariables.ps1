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
        -EnvVars @{ GH_TOKEN = $env:GH_TOKEN }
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
    $environment = @{ GH_TOKEN = $env:GH_TOKEN }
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

function Get-AvmTerraformMonorepoVariableProjection {
    param([Parameter(Mandatory)] [System.Collections.IDictionary] $Settings)

    $settings = Get-AvmBamiSettings -Values $Settings
    if ([Text.Encoding]::UTF8.GetByteCount($settings.TEST_BAMI_SUBSCRIPTION_IDS) -gt 48KB) {
        throw [InvalidOperationException]::new('TEST_SUBSCRIPTION_IDS exceeds the 48 KB Actions variable limit.')
    }
    return [ordered]@{
        ARM_TENANT_ID = $settings.TEST_BAMI_TENANT_ID
        TEST_SUBSCRIPTION_IDS = $settings.TEST_BAMI_SUBSCRIPTION_IDS
    }
}

function Assert-AvmTerraformMonorepoVariableTarget {
    param(
        [Parameter(Mandatory)] [string] $TenantId,
        [Parameter(Mandatory)] [string] $SubscriptionIds
    )

    if ($env:AVM_OFFLINE -eq '1' -or [string]::IsNullOrWhiteSpace($env:GH_TOKEN)) {
        throw [InvalidOperationException]::new('Terraform monorepo publication requires an Azure/avm-scoped app token and online mode.')
    }
    $response = Invoke-RepositorySyncProcess -Command gh -TimeoutSec 60 `
        -Arguments ((Get-RepositoryMonorepoVariableArgument) + @('--method', 'GET', 'repos/Azure/avm/actions/variables?per_page=1')) `
        -EnvVars @{ GH_TOKEN = $env:GH_TOKEN }
    if ($response.ExitCode -ne 0) {
        throw [InvalidOperationException]::new("Cannot verify Azure/avm Variables access (gh exit $($response.ExitCode)).")
    }
    $currentTenant = Get-RepositoryMonorepoVariable -Name 'ARM_TENANT_ID'
    if ($null -eq $currentTenant -or $currentTenant -ine $TenantId) {
        throw [InvalidOperationException]::new('Azure/avm ARM_TENANT_ID does not confirm the configured BAMI tenant; verify target access and tenant before applying.')
    }
    $currentPool = Get-RepositoryMonorepoVariable -Name 'TEST_SUBSCRIPTION_IDS'
    if ($null -eq $currentPool -or $currentPool -cne $SubscriptionIds) {
        throw [InvalidOperationException]::new(
            'Azure/avm TEST_SUBSCRIPTION_IDS does not confirm the lifecycle-owned BAMI pool; verify publication before applying.'
        )
    }
}

function Publish-AvmTerraformMonorepoTestVariables {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Settings,
        [Parameter(Mandatory)] [string] $ModuleClientIds
    )

    $mapping = Get-AvmWorkflowModuleIdentityMap -ModuleClientIds $ModuleClientIds -Terraform
    if ($mapping.Count -eq 0) {
        throw [InvalidOperationException]::new('TEST_CLIENT_IDS must contain a nonempty verified module map.')
    }
    if ([Text.Encoding]::UTF8.GetByteCount($ModuleClientIds) -gt 48KB) {
        throw [InvalidOperationException]::new('TEST_CLIENT_IDS exceeds the 48 KB Actions variable limit; nothing was published.')
    }
    $projection = Get-AvmTerraformMonorepoVariableProjection -Settings $Settings
    if (-not $PSCmdlet.ShouldProcess('Azure/avm', 'Publish Terraform monorepo test variables')) { return }
    Assert-AvmTerraformMonorepoVariableTarget `
        -TenantId $projection.ARM_TENANT_ID -SubscriptionIds $projection.TEST_SUBSCRIPTION_IDS
    Publish-RepositoryMonorepoVariable -Name 'TEST_CLIENT_IDS' -Value $ModuleClientIds
    $drift = @('TEST_CLIENT_IDS' | Where-Object { (Get-RepositoryMonorepoVariable -Name $_) -cne $ModuleClientIds })
    if ($drift.Count -gt 0) {
        throw [InvalidOperationException]::new("Final readback does not match $($drift -join ', '); the next full sync reconverges.")
    }
}
