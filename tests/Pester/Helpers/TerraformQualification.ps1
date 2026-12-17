function Invoke-MockedTerraformQualification {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $TerraformPath,
        [Parameter(Mandatory)] [string] $MapotfPath,
        [Parameter(Mandatory)] [string] $ProfilesRoot,
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string[]] $ArgumentList,
        [Parameter(Mandatory)] [hashtable] $Environment,
        [object[]] $ModuleTargets = @(),
        [switch] $InspectOnly
    )

    $directories = @($ArgumentList | Where-Object { $_ -clike '-test-directory*' })
    if ($ArgumentList[0] -cne 'test' -or $directories.Count -ne 1 -or
        $directories[0] -cne '-test-directory=tests/unit') {
        throw [System.InvalidOperationException]::new('Native qualification requires the inspected tests/unit directory.')
    }

    $rootTests = @(Get-ChildItem -LiteralPath $Root -File -Force |
            Where-Object { $_.Name -like '*.tftest.hcl' -or $_.Name -like '*.tftest.json' })
    if ($rootTests.Count -gt 0) {
        throw [System.InvalidOperationException]::new('Native qualification rejects uninspected root test files.')
    }

    $unit = Join-Path $Root 'tests' 'unit'
    $files = @(Get-ChildItem -LiteralPath $unit -File -Force)
    if (@($files | Where-Object Name -Like '*.tftest.json').Count -gt 0) {
        throw [System.InvalidOperationException]::new('Native qualification cannot establish mock coverage for JSON tests.')
    }
    $files = @($files | Where-Object Name -Like '*.tftest.hcl')
    if ($files.Count -eq 0) {
        throw [System.InvalidOperationException]::new('Native qualification found no test files to inspect.')
    }
    foreach ($file in $files) {
        $source = [IO.File]::ReadAllText($file.FullName)
        if ($source -match '(?m)^[ \t]*provider[ \t]+"') {
            throw [System.InvalidOperationException]::new(
                "Native qualification rejects real provider configurations in '$($file.Name)'.")
        }
        if ($source -notmatch '(?m)^[ \t]*mock_provider[ \t]+"') {
            throw [System.InvalidOperationException]::new(
                "Native qualification requires a mock provider in '$($file.Name)'.")
        }
        if ($source -notmatch '(?m)^[ \t]*run[ \t]+"') {
            throw [System.InvalidOperationException]::new(
                "Native qualification requires inspectable runs in '$($file.Name)'.")
        }
    }

    $runtimeEnvironment = [hashtable]::new([System.StringComparer]::Ordinal)
    foreach ($entry in $Environment.GetEnumerator()) { $runtimeEnvironment[$entry.Key] = $entry.Value }
    foreach ($name in @([Environment]::GetEnvironmentVariables('Process').Keys) + @($runtimeEnvironment.Keys)) {
        if ($name -match '^(ARM_|AZURE_|ACTIONS_ID_TOKEN_|TF_CLI_ARGS|SYSTEM_ACCESSTOKEN$|SYSTEM_OIDCREQUESTURI$)') {
            $runtimeEnvironment[$name] = $null
        }
    }
    foreach ($name in @('ARM_USE_CLI', 'ARM_USE_MSI', 'ARM_USE_OIDC', 'ARM_USE_AKS_WORKLOAD_IDENTITY')) {
        $runtimeEnvironment[$name] = 'false'
    }
    $runtimeEnvironment.MODTM_ENDPOINT = 'http://127.0.0.1:1/never-production'
    $runtimeEnvironment.CHECKPOINT_DISABLE = '1'
    $runtimeEnvironment.HTTP_PROXY = 'http://127.0.0.1:1'
    $runtimeEnvironment.HTTPS_PROXY = 'http://127.0.0.1:1'
    $runtimeEnvironment.ALL_PROXY = 'http://127.0.0.1:1'
    $runtimeEnvironment.http_proxy = 'http://127.0.0.1:1'
    $runtimeEnvironment.https_proxy = 'http://127.0.0.1:1'
    $runtimeEnvironment.all_proxy = 'http://127.0.0.1:1'
    foreach ($name in @('NO_PROXY', 'no_proxy')) { $runtimeEnvironment[$name] = '' }

    if ($InspectOnly) { return $runtimeEnvironment }
    & (Get-Module Avm.Authoring) {
        param($Terraform, $Arguments, $WorkingDirectory, $ProcessEnvironment)
        Invoke-AvmProcess -FilePath $Terraform -ArgumentList $Arguments `
            -WorkingDirectory $WorkingDirectory -EnvVars $ProcessEnvironment
    } $TerraformPath $ArgumentList $Root $runtimeEnvironment
}
