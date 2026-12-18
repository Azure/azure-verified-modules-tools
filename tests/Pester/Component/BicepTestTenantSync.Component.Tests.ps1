BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:entryPath = Join-Path $script:root 'repository-management' 'bicep-test-tenant-sync' 'scripts' 'Invoke-BicepTestTenantSync.ps1'
    Import-Module (Join-Path $script:root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force
    $workflow = (Get-Content -LiteralPath (Join-Path $script:root '.github' 'workflows' 'repository-management-monorepo-identities.yml') -Raw).Replace("`r`n", "`n")
    $run = [regex]::Match($workflow, '(?m)^        run: \|\n(?<body>(?: {10}[^\n]*\n?)+)')
    if (-not $run.Success) { throw 'The monorepo publication run script is missing.' }
    $script:workflowRun = [scriptblock]::Create(($run.Groups['body'].Value -replace '(?m)^ {10}', ''))
    $script:sourceValues = [ordered]@{
        TEST_BAMI_TENANT_ID = '11111111-1111-4111-8111-111111111111'
        TEST_BAMI_CONTROLLER_CLIENT_ID = '22222222-2222-4222-8222-222222222222'
        TEST_BAMI_ADMIN_SUBSCRIPTION_ID = '33333333-3333-4333-8333-333333333333'
        TEST_BAMI_SUBSCRIPTION_IDS = ConvertTo-Json -InputObject @(
            1..28 | ForEach-Object {
                $entry = @{ name = "bami-sub-$_"; id = ('66666666-6666-4666-8666-{0:d12}' -f $_) }
                if ($_ -eq 1) { $entry.tag = 'Azure Local' }
                $entry
            }
        ) -Depth 5 -Compress
        TEST_BAMI_MANAGEMENT_GROUP_ID = 'bami-test'
        TEST_BAMI_IDENTITY_RESOURCE_GROUP_NAME = 'rg-bami-test'
        TEST_BAMI_BICEP_CLIENT_ID = '44444444-4444-4444-8444-444444444444'
        TEST_BAMI_PERSISTENT_SUBSCRIPTION_ID = '55555555-5555-4555-8555-555555555555'
        TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_RESOURCE_ID = '/subscriptions/33333333-3333-4333-8333-333333333333/resourceGroups/rg-avm-managed-identities/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-avm-subscription-vending'
        TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_CLIENT_ID = '77777777-7777-4777-8777-777777777777'
        TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_PRINCIPAL_ID = '88888888-8888-4888-8888-888888888888'
        TEST_BAMI_SUBSCRIPTION_VENDING_MANAGEMENT_GROUP_ID = 'avm-subscription-vending'
        TEST_BAMI_SUBSCRIPTION_VENDING_BILLING_SCOPE = '/providers/Microsoft.Billing/billingAccounts/account:segment/billingProfiles/profile/invoiceSections/section'
    }
    $script:originalEnvironment = @{}
    $script:sourceByTarget = [ordered]@{
        VALIDATE_TENANT_ID = 'TEST_BAMI_TENANT_ID'
        VALIDATE_CLIENT_ID = 'TEST_BAMI_BICEP_CLIENT_ID'
        VALIDATE_SUBSCRIPTION_IDS = 'TEST_BAMI_SUBSCRIPTION_IDS'
        VALIDATE_MANAGEMENT_GROUP_ID = 'TEST_BAMI_MANAGEMENT_GROUP_ID'
        VALIDATE_PERSISTENT_SUBSCRIPTION_ID = 'TEST_BAMI_PERSISTENT_SUBSCRIPTION_ID'
    }
    foreach ($variableName in (@($script:sourceValues.Keys) + @(
        'GH_TOKEN', 'AVM_OFFLINE', 'AVM_APP_SLUG', 'GITHUB_WORKSPACE', 'BICEP_SYNC_PLAN_ONLY',
        'GITHUB_REPOSITORY', 'GITHUB_REF', 'GITHUB_EVENT_NAME',
        'AVM_BAMI_TEST_TENANT_SYNC_ENABLED', 'PLAN_ONLY'
    ))) {
        $script:originalEnvironment[$variableName] = [System.Environment]::GetEnvironmentVariable($variableName)
    }

    function New-BicepEntryVariable {
        param([string] $Name, [string] $Value, [int] $Revision = 0)

        @{
            name = $Name
            value = $Value
            created_at = '2026-09-01T00:00:00Z'
            updated_at = [datetime]::new(2026, 9, 15, 0, 0, 0, [System.DateTimeKind]::Utc).AddSeconds($Revision).ToString('O')
        }
    }
}

Describe 'Bicep module entry point contract' -Tag Component {
    It 'accepts the resolved environment bundle and never exposes shared writes' {
        $workflow = Get-Content -LiteralPath (Join-Path $script:root '.github' 'workflows' 'repository-management-monorepo-identities.yml') -Raw
        $entry = Get-Content -LiteralPath $script:entryPath -Raw
        $adapter = Get-Content -LiteralPath (Join-Path $script:root 'repository-management' 'bicep-test-tenant-sync' 'scripts' 'lib' 'GitHubVariables.ps1') -Raw

        $workflow | Should -Match 'Resolve-BamiSyncConfig.ps1'
        $workflow | Should -Not -Match 'vars\.TEST_BAMI_'
        $entry | Should -Match 'TEST_BAMI_CONTROLLER_CLIENT_ID = \$env:TEST_BAMI_CONTROLLER_CLIENT_ID'
        $adapter | Should -Not -Match "'VALIDATE_TENANT_ID'|'VALIDATE_SUBSCRIPTION_IDS'|'HCI_IMAGE_RECEIPT_STORAGE_ACCOUNT'"
        foreach ($name in @(
            'VALIDATE_MODULE_CLIENT_IDS',
            'VALIDATE_MODULE_SUBSCRIPTION_CLEANUP_MANAGEMENT_GROUP_IDS',
            'VALIDATE_MODULE_BILLING_SCOPES'
        )) {
            $adapter | Should -Match ([regex]::Escape("'$name'"))
        }
    }
}
Describe 'Bicep variable readback across a real process boundary' -Tag Component {
    BeforeAll {
        . (Join-Path $script:root 'repository-management' 'repository-sync' 'scripts' 'lib' 'RetryHelpers.ps1')
        . (Join-Path $script:root 'repository-management' 'bicep-test-tenant-sync' 'scripts' 'lib' 'GitHubVariables.ps1')
        . (Join-Path $script:root 'repository-management' 'bicep-test-tenant-sync' 'scripts' 'lib' 'TestTenantSync.ps1')
        $script:realRepositoryProcess = ${function:Invoke-RepositorySyncProcess}
        $script:pwsh = (Get-Command pwsh -CommandType Application | Select-Object -First 1).Source
    }

    BeforeEach {
        $env:GH_TOKEN = 'fixture-installation-token'
        $env:AVM_OFFLINE = '0'
        $script:boundaryWaits = [System.Collections.Generic.List[int]]::new()
        Mock Start-Sleep { param($Seconds) $script:boundaryWaits.Add($Seconds) }
        $script:boundaryStatePath = Join-Path $TestDrive 'variables.json'
        $fixturePath = Join-Path $TestDrive 'variables-process.ps1'
        Set-Content -LiteralPath $fixturePath -Encoding utf8NoBOM -Value @'
Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
$arguments = @($args)
if ($env:GH_TOKEN -cne 'fixture-installation-token' -or $arguments[0] -cne 'api' -or $arguments[2] -cne 'github.com') {
    throw 'Unexpected fixture process invocation.'
}
$statePath = $env:AVM_BICEP_VARIABLE_TEST_STATE
$state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json -AsHashtable
$endpoint = 'repos/Azure/bicep-registry-modules/actions/variables'
$method = $arguments[4]
if ($method -ceq 'GET') {
    if ($arguments.Count -ne 12 -or $arguments[11] -cne "${endpoint}?per_page=100&page=1") { throw 'Unexpected read.' }
    $state.Reads++
    $variable = $state.Variable
    if ($state.Writes -gt 0) {
        $state.Readbacks++
        if ($state.Readbacks -eq 1) { $variable = $state.Previous }
    }
    $variables = @(
        if ($null -ne $variable) { $variable }
    )
    $response = @{ total_count = $variables.Count; variables = $variables }
}
elseif ($method -cin @('POST', 'PATCH')) {
    if ($method -ceq 'PATCH') { $endpoint += '/VALIDATE_MODULE_CLIENT_IDS' }
    if ($arguments.Count -ne 14 -or $arguments[11] -cne $endpoint -or
        $arguments[12] -cne '--input') { throw 'Unexpected write.' }
    $request = Get-Content -LiteralPath $arguments[13] -Raw | ConvertFrom-Json -AsHashtable
    if ($request.name -cne 'VALIDATE_MODULE_CLIENT_IDS') { throw 'Unexpected variable name.' }
    $state.Writes++
    $state.Request = $arguments
    $state.RequestValue = $request.value
    $state.Previous = $state.Variable
    $state.Variable = @{
        name = 'VALIDATE_MODULE_CLIENT_IDS'
        value = $request.value
        created_at = if ($null -ne $state.Previous) { $state.Previous.created_at } else { '2026-09-24T00:00:00Z' }
        updated_at = '2026-09-24T00:00:00Z'
    }
}
else { throw 'Unexpected method.' }
[System.IO.File]::WriteAllText($statePath, ($state | ConvertTo-Json -Depth 10), [System.Text.UTF8Encoding]::new($false))
if ($method -ceq 'GET') { $response | ConvertTo-Json -Depth 10 -Compress }
'@
        $realProcess = $script:realRepositoryProcess
        $pwsh = $script:pwsh
        $statePath = $script:boundaryStatePath
        Mock Invoke-RepositorySyncProcess ({
            param($Command, $Arguments, $EnvVars, $TimeoutSec)
            if ($Command -cne 'gh') { throw 'Only the GitHub adapter may call the fixture.' }
            $environment = $EnvVars.Clone()
            $environment.AVM_BICEP_VARIABLE_TEST_STATE = $statePath
            & $realProcess -Command $pwsh -Arguments (@('-NoProfile', '-NonInteractive', '-File', $fixturePath) + $Arguments) `
                -EnvVars $environment -TimeoutSec $TimeoutSec
        }.GetNewClosure())
        Mock Get-Command ({
            param($Name)
            if ($Name -cne $pwsh) { throw 'Only the offline fixture executable may start.' }
            [pscustomobject]@{ Source = $pwsh }
        }.GetNewClosure()) -ParameterFilter { $CommandType -eq 'Application' }
    }

    AfterEach {
        foreach ($variableName in $script:originalEnvironment.Keys) {
            [System.Environment]::SetEnvironmentVariable($variableName, $script:originalEnvironment[$variableName])
        }
    }

    It 'preserves the complete module map through a real <Method> process and delayed collection readback' -ForEach @(
        @{ Method = 'POST' }
        @{ Method = 'PATCH' }
    ) {
        $value = '{"avm/res/fabric/capacity":"10000000-0000-4000-8000-000000000016"}'
        $state = @{
            Variable = if ($Method -ceq 'PATCH') { New-BicepEntryVariable -Name 'VALIDATE_MODULE_CLIENT_IDS' -Value '{"avm/res/fabric/capacity":"10000000-0000-4000-8000-000000000006"}' } else { $null }
            Previous = $null
            Writes = 0
            Reads = 0
            Readbacks = 0
            Request = @()
        }
        $state | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:boundaryStatePath -Encoding utf8NoBOM
        $expected = Get-AvmBicepTestTenantSnapshot
        $actual = Set-AvmBicepTestTenantVariable -Expected $expected -Name 'VALIDATE_MODULE_CLIENT_IDS' -Value $value
        $actual.VALIDATE_MODULE_CLIENT_IDS.Value | Should -BeExactly $value
        ($actual.VALIDATE_MODULE_CLIENT_IDS.Value | ConvertFrom-Json -AsHashtable).Count | Should -Be 1
        $actual.Count | Should -Be 3
        $actual.Contains('TEST_BAMI_MODULE_PATHS') | Should -BeFalse
        $state = Get-Content -LiteralPath $script:boundaryStatePath -Raw | ConvertFrom-Json -AsHashtable
        $state.Request[4] | Should -BeExactly $Method
        $state.RequestValue | Should -BeExactly $value
        $state.Writes | Should -Be 1
        $state.Reads | Should -Be 4
        $state.Readbacks | Should -Be 2
        $script:boundaryWaits | Should -Be @(5)
    }
}
