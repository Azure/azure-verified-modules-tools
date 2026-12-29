#Requires -Version 7.4

$repositoryRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..'))
. (Join-Path $PSScriptRoot 'TestTenant.ps1')
. (Join-Path $repositoryRoot 'repository-management' 'repository-sync' 'scripts' 'lib' 'RetryHelpers.ps1')
. (Join-Path $repositoryRoot 'src' 'Avm.Authoring' 'Private' 'Objects' 'ConvertFrom-AvmStrictJson.ps1')

function Get-AvmBamiSyncRepositoryVariable {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [ValidateSet('Azure/avm', 'Azure/bicep-registry-modules')] [string] $Repository,
        [Parameter(Mandatory)] [ValidateSet(
            'TEST_BAMI_SYNC_CONFIG', 'ARM_TENANT_ID', 'TEST_SUBSCRIPTION_IDS',
            'VALIDATE_TENANT_ID', 'VALIDATE_CLIENT_ID', 'VALIDATE_PERSISTENT_SUBSCRIPTION_ID',
            'VALIDATE_MANAGEMENT_GROUP_ID', 'VALIDATE_SUBSCRIPTION_IDS',
            'HCI_IMAGE_RECEIPT_STORAGE_ACCOUNT', IgnoreCase = $false
        )] [string] $Name,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $Token
    )

    $allowed = if ($Repository -ceq 'Azure/avm') {
        @('TEST_BAMI_SYNC_CONFIG', 'ARM_TENANT_ID', 'TEST_SUBSCRIPTION_IDS')
    }
    else {
        @(
            'VALIDATE_TENANT_ID', 'VALIDATE_CLIENT_ID', 'VALIDATE_PERSISTENT_SUBSCRIPTION_ID',
            'VALIDATE_MANAGEMENT_GROUP_ID', 'VALIDATE_SUBSCRIPTION_IDS',
            'HCI_IMAGE_RECEIPT_STORAGE_ACCOUNT'
        )
    }
    if ($Name -cnotin $allowed) {
        throw [System.ArgumentException]::new("$Name is not an allowed BAMI input from $Repository.")
    }
    if ([string]::IsNullOrWhiteSpace($Token)) {
        throw [System.ArgumentException]::new('The repository variable token must not be blank.')
    }

    $arguments = @(
        'api', '--hostname', 'github.com', '--method', 'GET',
        '--header', 'Accept: application/vnd.github+json',
        '--header', 'X-GitHub-Api-Version: 2022-11-28',
        '--header', 'Cache-Control: no-cache',
        "repos/$Repository/actions/variables/$Name"
    )
    $environment = @{
        GH_TOKEN = $Token
        GH_ENTERPRISE_TOKEN = $null
        GITHUB_ENTERPRISE_TOKEN = $null
    }
    $response = $null
    for ($attempt = 0; $attempt -le 4; $attempt++) {
        $response = Invoke-RepositorySyncProcess -Command gh -TimeoutSec 60 `
            -Arguments $arguments -EnvVars $environment
        if ($response.ExitCode -eq 0) { break }
        $transient = @(
            Get-GitHubTransientRetryPatterns -ReadOnly | Where-Object {
                $response.StdErr.Contains($_)
            }
        )
        if ($transient.Count -eq 0 -or $attempt -eq 4) { break }
        Start-Sleep -Seconds (5 * ($attempt + 1))
    }
    if ($response.ExitCode -ne 0) {
        throw [System.InvalidOperationException]::new(
            "Reading $Repository Actions variable $Name failed (gh exit $($response.ExitCode))."
        )
    }
    $variable = ConvertFrom-AvmStrictJson -Json $response.StdOut
    if ($variable['name'] -cne $Name -or $variable['value'] -isnot [string]) {
        throw [System.InvalidOperationException]::new("$Repository returned a malformed $Name variable.")
    }
    return $variable['value']
}

function Resolve-AvmBamiSyncSettings {
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param(
        [Parameter(Mandatory)] [string] $ControlJson,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $AvmVariables,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $BicepVariables
    )

    $control = ConvertFrom-AvmTestTenantJson -Json $ControlJson
    $controlNames = @(
        'TEST_BAMI_TENANT_ID',
        'TEST_BAMI_CONTROLLER_CLIENT_ID',
        'TEST_BAMI_ADMIN_SUBSCRIPTION_ID',
        'TEST_BAMI_MANAGEMENT_GROUP_ID',
        'TEST_BAMI_IDENTITY_RESOURCE_GROUP_NAME',
        'TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_RESOURCE_ID',
        'TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_CLIENT_ID',
        'TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_PRINCIPAL_ID',
        'TEST_BAMI_SUBSCRIPTION_VENDING_MANAGEMENT_GROUP_ID',
        'TEST_BAMI_SUBSCRIPTION_VENDING_BILLING_SCOPE'
    )
    $avmNames = @('ARM_TENANT_ID', 'TEST_SUBSCRIPTION_IDS')
    $bicepNames = @(
        'VALIDATE_TENANT_ID', 'VALIDATE_CLIENT_ID', 'VALIDATE_PERSISTENT_SUBSCRIPTION_ID',
        'VALIDATE_MANAGEMENT_GROUP_ID', 'VALIDATE_SUBSCRIPTION_IDS',
        'HCI_IMAGE_RECEIPT_STORAGE_ACCOUNT'
    )
    if ($control.Count -ne $controlNames.Count -or
        @(Compare-Object @($control.Keys | Sort-Object) @($controlNames | Sort-Object) -CaseSensitive).Count -ne 0) {
        throw [System.ArgumentException]::new(
            'TEST_BAMI_SYNC_CONFIG must contain exactly the controller and subscription-vending contract fields.'
        )
    }
    foreach ($contract in @(
            @{ Name = 'Azure/avm'; Values = $AvmVariables; Required = $avmNames },
            @{ Name = 'Azure/bicep-registry-modules'; Values = $BicepVariables; Required = $bicepNames }
        )) {
        if ($contract.Values.Count -ne $contract.Required.Count -or
            @(Compare-Object @($contract.Values.Keys | Sort-Object) @($contract.Required | Sort-Object) -CaseSensitive).Count -ne 0) {
            throw [System.ArgumentException]::new("$($contract.Name) BAMI shared inputs are incomplete or unexpected.")
        }
    }

    $values = [ordered]@{}
    foreach ($name in $controlNames) { $values[$name] = $control[$name] }
    $values.TEST_BAMI_SUBSCRIPTION_IDS = $AvmVariables.TEST_SUBSCRIPTION_IDS
    $values.TEST_BAMI_BICEP_CLIENT_ID = $BicepVariables.VALIDATE_CLIENT_ID
    $values.TEST_BAMI_PERSISTENT_SUBSCRIPTION_ID = $BicepVariables.VALIDATE_PERSISTENT_SUBSCRIPTION_ID
    $settings = Get-AvmBamiSettings -Values $values

    if ($AvmVariables.ARM_TENANT_ID -cne $settings.TEST_BAMI_TENANT_ID -or
        $BicepVariables.VALIDATE_TENANT_ID -cne $settings.TEST_BAMI_TENANT_ID -or
        $BicepVariables.VALIDATE_MANAGEMENT_GROUP_ID -cne $settings.TEST_BAMI_MANAGEMENT_GROUP_ID) {
        throw [System.InvalidOperationException]::new(
            'The BAMI control tenant or management group disagrees with lifecycle-owned shared variables.'
        )
    }

    $bicepPool = [ordered]@{}
    foreach ($name in $settings.Keys) { $bicepPool[$name] = $settings[$name] }
    $bicepPool.TEST_BAMI_SUBSCRIPTION_IDS = $BicepVariables.VALIDATE_SUBSCRIPTION_IDS
    $normalizedBicepPool = (Get-AvmBamiSettings -Values $bicepPool).TEST_BAMI_SUBSCRIPTION_IDS
    if ($normalizedBicepPool -cne $settings.TEST_BAMI_SUBSCRIPTION_IDS) {
        throw [System.InvalidOperationException]::new(
            'Azure/avm TEST_SUBSCRIPTION_IDS and Azure/bicep-registry-modules VALIDATE_SUBSCRIPTION_IDS disagree.'
        )
    }
    $expectedHci = Get-AvmHciImageReceiptStorageAccount -Settings $settings
    if ($BicepVariables.HCI_IMAGE_RECEIPT_STORAGE_ACCOUNT -cne $expectedHci) {
        throw [System.InvalidOperationException]::new(
            'The lifecycle-owned HCI_IMAGE_RECEIPT_STORAGE_ACCOUNT does not match the shared tenant and subscription pool.'
        )
    }
    $null = Resolve-AvmSubscriptionVendingIdentity -ExistingIdentity @{
        name = 'id-avm-subscription-vending'
        resourceGroupName = 'rg-avm-managed-identities'
        manageEntraGroups = $false
    } -Values $values
    $resolved = [ordered]@{}
    foreach ($name in $values.Keys) {
        $resolved[$name] = if ($settings.Contains($name)) { $settings[$name] } else { $values[$name] }
    }
    return $resolved
}

function Get-AvmBamiSyncSettingsFromGitHub {
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $AvmToken,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $BicepToken
    )

    if ([string]::IsNullOrWhiteSpace($AvmToken) -or [string]::IsNullOrWhiteSpace($BicepToken)) {
        throw [System.ArgumentException]::new('Both repository variable tokens must not be blank.')
    }
    $avm = [ordered]@{}
    foreach ($name in @('ARM_TENANT_ID', 'TEST_SUBSCRIPTION_IDS')) {
        $avm[$name] = Get-AvmBamiSyncRepositoryVariable -Repository 'Azure/avm' -Name $name -Token $AvmToken
    }
    $bicep = [ordered]@{}
    foreach ($name in @(
            'VALIDATE_TENANT_ID', 'VALIDATE_CLIENT_ID', 'VALIDATE_PERSISTENT_SUBSCRIPTION_ID',
            'VALIDATE_MANAGEMENT_GROUP_ID', 'VALIDATE_SUBSCRIPTION_IDS',
            'HCI_IMAGE_RECEIPT_STORAGE_ACCOUNT'
        )) {
        $bicep[$name] = Get-AvmBamiSyncRepositoryVariable `
            -Repository 'Azure/bicep-registry-modules' -Name $name -Token $BicepToken
    }
    $control = Get-AvmBamiSyncRepositoryVariable `
        -Repository 'Azure/avm' -Name 'TEST_BAMI_SYNC_CONFIG' -Token $AvmToken
    return Resolve-AvmBamiSyncSettings -ControlJson $control -AvmVariables $avm -BicepVariables $bicep
}
