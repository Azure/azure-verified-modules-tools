BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    $script:syncScripts = Join-Path $script:root 'repository-management' 'bicep-test-tenant-sync' 'scripts'
    Import-Module (Join-Path $script:root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force
    . (Join-Path $script:root 'repository-management' 'shared' 'TestTenant.ps1')
    . (Join-Path $script:root 'repository-management' 'repository-sync' 'scripts' 'lib' 'RetryHelpers.ps1')
    . (Join-Path $script:syncScripts 'lib' 'GitHubVariables.ps1')
    . (Join-Path $script:syncScripts 'lib' 'TestTenantSync.ps1')
    $script:executionNames = @(
        'VALIDATE_TENANT_ID', 'VALIDATE_CLIENT_ID', 'VALIDATE_SUBSCRIPTION_IDS',
        'VALIDATE_MANAGEMENT_GROUP_ID', 'VALIDATE_PERSISTENT_SUBSCRIPTION_ID',
        'HCI_IMAGE_RECEIPT_STORAGE_ACCOUNT'
    )

    function New-BicepSyncTestBundle {
        [ordered]@{
            TEST_BAMI_TENANT_ID = '11111111-1111-4111-8111-111111111111'
            TEST_BAMI_CONTROLLER_CLIENT_ID = '22222222-2222-4222-8222-222222222222'
            TEST_BAMI_ADMIN_SUBSCRIPTION_ID = '33333333-3333-4333-8333-333333333333'
            TEST_BAMI_SUBSCRIPTION_IDS = @(
                1..28 | ForEach-Object {
                    @{ name = "bami-sub-$_"; id = ('66666666-6666-4666-8666-{0:d12}' -f $_) }
                }
            )
            TEST_BAMI_MANAGEMENT_GROUP_ID = 'bami-test'
            TEST_BAMI_IDENTITY_RESOURCE_GROUP_NAME = 'rg-bami-test'
            TEST_BAMI_BICEP_CLIENT_ID = '44444444-4444-4444-8444-444444444444'
            TEST_BAMI_PERSISTENT_SUBSCRIPTION_ID = '55555555-5555-4555-8555-555555555555'
        }
    }

    function Copy-BicepSyncTestSnapshot {
        param([System.Collections.IDictionary] $Snapshot)

        $copy = [ordered]@{}
        foreach ($name in $Snapshot.Keys) {
            $copy[$name] = if ($null -eq $Snapshot[$name]) { $null } else {
                [pscustomobject]@{
                    Name = $Snapshot[$name].Name
                    Value = $Snapshot[$name].Value
                    CreatedAt = $Snapshot[$name].CreatedAt
                    UpdatedAt = $Snapshot[$name].UpdatedAt
                }
            }
        }
        return $copy
    }

    function Set-BicepSyncTestValue {
        param([string] $Name, [AllowEmptyString()] [string] $Value, [string] $Revision = 'initial')

        $created = if ($null -ne $script:consumer[$Name]) { $script:consumer[$Name].CreatedAt } else { 'created' }
        $script:consumer[$Name] = [pscustomobject]@{
            Name = $Name
            Value = $Value
            CreatedAt = $created
            UpdatedAt = $Revision
        }
    }

    function Initialize-BicepSyncTestCandidate {
        foreach ($name in $script:projection.Keys) {
            Set-BicepSyncTestValue -Name $name -Value $script:projection[$name]
        }
    }

    function New-BicepSyncApiResponse {
        param([object] $Data, [int] $ExitCode = 0, [string] $StdErr = '')

        [pscustomobject]@{ ExitCode = $ExitCode; StdOut = ConvertTo-Json -InputObject $Data -Depth 10 -Compress; StdErr = $StdErr }
    }

    function New-BicepSyncApiVariable {
        param([string] $Name = 'VALIDATE_TENANT_ID', [string] $Value = 'fixture-value')

        @{
            name = $Name
            value = $Value
            created_at = '2026-09-01T00:00:00Z'
            updated_at = '2026-09-15T00:00:00Z'
        }
    }
}

Describe 'HCI receipt storage binding' {
    It 'derives the deterministic account from canonical tenant and one Azure Local subscription' {
        $values = New-BicepSyncTestBundle
        $values.TEST_BAMI_TENANT_ID = '84f851fb-fdde-4254-b2a1-3b08f13a61be'
        $values.TEST_BAMI_SUBSCRIPTION_IDS[0]['id'] = '8e73bb84-b83b-4310-a3aa-e46f5fe96c4b'
        $values.TEST_BAMI_SUBSCRIPTION_IDS[0]['tag'] = 'Azure Local'

        Get-AvmHciImageReceiptStorageAccount -Settings $values |
            Should -BeExactly 'sthcircp6a162a459b310'
    }

    It 'requires exactly one Azure Local subscription' -ForEach @(
        @{ Case = 'missing'; Count = 0 }
        @{ Case = 'duplicate'; Count = 2 }
    ) {
        $values = New-BicepSyncTestBundle
        if ($Count -eq 2) {
            $values.TEST_BAMI_SUBSCRIPTION_IDS[0]['tag'] = 'Azure Local'
            $values.TEST_BAMI_SUBSCRIPTION_IDS[1]['tag'] = 'Azure Local'
        }

        { Get-AvmHciImageReceiptStorageAccount -Settings $values } |
            Should -Throw '*exactly one subscription tagged Azure Local*'
    }
}

Describe 'Bicep module variable publication' {
    BeforeEach {
        $script:values = New-BicepSyncTestBundle
        $execution = Get-AvmBamiSettings -Values $script:values -BicepOnly
        $script:projection = [ordered]@{
            VALIDATE_TENANT_ID = $execution.TEST_BAMI_TENANT_ID
            VALIDATE_CLIENT_ID = $execution.TEST_BAMI_BICEP_CLIENT_ID
            VALIDATE_PERSISTENT_SUBSCRIPTION_ID = $execution.TEST_BAMI_PERSISTENT_SUBSCRIPTION_ID
            VALIDATE_MANAGEMENT_GROUP_ID = $execution.TEST_BAMI_MANAGEMENT_GROUP_ID
            VALIDATE_SUBSCRIPTION_IDS = $execution.TEST_BAMI_SUBSCRIPTION_IDS
            HCI_IMAGE_RECEIPT_STORAGE_ACCOUNT = 'sthcircpfixture123'
        }
        $script:consumer = [ordered]@{}
        foreach ($variableName in ($script:projection.Keys + (Get-AvmBicepTestTenantVariableNames))) {
            $script:consumer[$variableName] = $null
        }
        foreach ($name in $script:projection.Keys) {
            $script:consumer[$name] = [pscustomobject]@{ Name = $name; Value = $script:projection[$name]; CreatedAt = 'created'; UpdatedAt = 'initial' }
        }
        $script:events = [System.Collections.Generic.List[string]]::new()
        $script:attempts = [System.Collections.Generic.List[object]]::new()
        $script:reads = 0
        $script:onRead = $null
        $script:beforeWrite = $null
        $script:afterWrite = $null
        $script:waits = [System.Collections.Generic.List[int]]::new()
        Mock Start-Sleep { param($Seconds) $script:waits.Add($Seconds) }
        Mock Write-Information {}
        Mock Get-AvmBicepTestTenantSnapshot {
            $script:reads++
            $script:events.Add("read:$script:reads")
            if ($script:onRead) { & $script:onRead $script:reads }
            Copy-BicepSyncTestSnapshot -Snapshot $script:consumer
        }
        Mock Invoke-AvmBicepTestTenantVariableApi {
            param($Method, $Name, $Value)
            if ($Method -cnotin @('POST', 'PATCH')) { throw 'Unexpected API call in the publication test.' }
            $script:events.Add("write:$Name")
            $script:attempts.Add([pscustomobject]@{ Method = $Method; Name = $Name; Value = $Value })
            if ($script:beforeWrite) { & $script:beforeWrite $Name $Value }
            Set-BicepSyncTestValue -Name $Name -Value $Value -Revision "write-$($script:attempts.Count)"
            if ($script:afterWrite) { & $script:afterWrite $Name $Value }
        }
        Mock Invoke-RepositorySyncProcess { throw 'Publication tests must not launch processes.' }
    }

    It 'validates the full BAMI source bundle before reading or writing module variables' {
        $script:values.TEST_BAMI_CONTROLLER_CLIENT_ID = $script:values.TEST_BAMI_BICEP_CLIENT_ID
        { Invoke-AvmBicepTestTenantSync -Values $script:values -ModuleClientIds @{} -Apply } | Should -Throw
        Should -Invoke Get-AvmBicepTestTenantSnapshot -Exactly 0
        Should -Invoke Invoke-AvmBicepTestTenantVariableApi -Exactly 0
    }
    Context 'Module client-ID publication' {
        BeforeEach {
            Initialize-BicepSyncTestCandidate
            $script:consumer['VALIDATE_MODULE_CLIENT_IDS'] = $null
            $script:clientIds = [ordered]@{
                'avm/res/fabric/capacity' = '10000000-0000-4000-8000-000000000006'
                'avm/res/storage/storage-account' = '10000000-0000-4000-8000-000000000016'
            }
        }

        It 'publishes and extends the compact mapping without changing the six existing execution values' {
            $result = Invoke-AvmBicepTestTenantSync -Values $script:values -ModuleClientIds $script:clientIds -Apply
            $result.ChangedNames | Should -Be @('VALIDATE_MODULE_CLIENT_IDS')
            $script:attempts | Should -HaveCount 1
            $script:attempts[0].Method | Should -BeExactly 'POST'
            $script:consumer.VALIDATE_MODULE_CLIENT_IDS.Value | Should -BeExactly (ConvertTo-AvmBicepModuleClientIdJson -ClientIds $script:clientIds)
            $script:clientIds['avm/res/new/service'] = '10000000-0000-4000-8000-000000000026'
            $result = Invoke-AvmBicepTestTenantSync -Values $script:values -ModuleClientIds $script:clientIds -Apply
            $result.Status | Should -BeExactly 'Published'
            $script:attempts | Should -HaveCount 2
            $script:attempts[1].Method | Should -BeExactly 'PATCH'
            foreach ($name in $script:executionNames) {
                $script:consumer[$name].Value | Should -BeExactly $script:projection[$name]
            }
            $result = Invoke-AvmBicepTestTenantSync -Values $script:values -ModuleClientIds $script:clientIds -Apply
            $result.Status | Should -BeExactly 'NoChange'
            $script:attempts | Should -HaveCount 2
        }

        It 'does not write mappings in a plan or WhatIf preview' {
            (Invoke-AvmBicepTestTenantSync -Values $script:values -ModuleClientIds $script:clientIds).Status |
                Should -BeExactly 'Planned'
            (Invoke-AvmBicepTestTenantSync -Values $script:values -ModuleClientIds $script:clientIds -Apply -WhatIf).Status |
                Should -BeExactly 'Preview'
            Should -Invoke Invoke-AvmBicepTestTenantVariableApi -Exactly 0
        }

        It 'rejects shared and controller client IDs before reading GitHub' -ForEach @('TEST_BAMI_CONTROLLER_CLIENT_ID', 'TEST_BAMI_BICEP_CLIENT_ID') {
            $script:clientIds['avm/res/fabric/capacity'] = $script:values[$_]
            { Invoke-AvmBicepTestTenantSync -Values $script:values -ModuleClientIds $script:clientIds -Apply } | Should -Throw
            Should -Invoke Get-AvmBicepTestTenantSnapshot -Exactly 0
            Should -Invoke Invoke-AvmBicepTestTenantVariableApi -Exactly 0
        }

        It 'will not retarget or delete an existing module binding' -ForEach @('remove', 'replace') {
            Set-BicepSyncTestValue -Name 'VALIDATE_MODULE_CLIENT_IDS' -Value (ConvertTo-AvmBicepModuleClientIdJson -ClientIds $script:clientIds)
            if ($_ -ceq 'remove') { $script:clientIds.Remove('avm/res/fabric/capacity') }
            else {
                $oldClient = $script:clientIds['avm/res/fabric/capacity']
                $newClient = '90000000-0000-4000-8000-000000000006'
                $script:clientIds['avm/res/fabric/capacity'] = $newClient
                Mock Get-AvmBicepCurrentTenantClientIds { @($oldClient, $newClient) }.GetNewClosure()
            }
            { Invoke-AvmBicepTestTenantSync -Values $script:values -ModuleClientIds $script:clientIds -Apply } |
                Should -Throw '*removed or retargeted*'
            Should -Invoke Invoke-AvmBicepTestTenantVariableApi -Exactly 0
        }

        It 'publishes a complete tenant-rotation mapping only after old IDs are absent from the tenant' {
            $oldClientIds = [ordered]@{}
            foreach ($path in $script:clientIds.Keys) {
                $oldClientIds[$path] = $script:clientIds[$path].Replace('10000000', '90000000')
            }
            Set-BicepSyncTestValue -Name 'VALIDATE_MODULE_CLIENT_IDS' `
                -Value (ConvertTo-AvmBicepModuleClientIdJson -ClientIds $oldClientIds)
            $newClientIds = @($script:clientIds.Values)
            Mock Get-AvmBicepCurrentTenantClientIds { $newClientIds }.GetNewClosure()

            $result = Invoke-AvmBicepTestTenantSync `
                -Values $script:values -ModuleClientIds $script:clientIds -Apply

            $result.Status | Should -BeExactly 'Published'
            $script:attempts | Should -HaveCount 1
            $script:consumer.VALIDATE_MODULE_CLIENT_IDS.Value |
                Should -BeExactly (ConvertTo-AvmBicepModuleClientIdJson -ClientIds $script:clientIds)
            Should -Invoke Get-AvmBicepCurrentTenantClientIds -Exactly 1
        }

        It 'does not observe or write lifecycle-owned shared values during mapping publication' {
            $script:afterWrite = {
                Set-BicepSyncTestValue -Name 'VALIDATE_CLIENT_ID' -Value 'outside-value' -Revision 'outside'
            }
            $result = Invoke-AvmBicepTestTenantSync -Values $script:values -ModuleClientIds $script:clientIds -Apply
            $result.Status | Should -BeExactly 'Published'
            $script:attempts | Should -HaveCount 1
            @($script:attempts.Name) | Should -Be @('VALIDATE_MODULE_CLIENT_IDS')
        }

        It 'reads back an unacknowledged mapping write but never retries it or reports success' {
            $script:afterWrite = { throw [System.IO.IOException]::new('Mapping response lost.') }
            { Invoke-AvmBicepTestTenantSync -Values $script:values -ModuleClientIds $script:clientIds -Apply } |
                Should -Throw '*not acknowledged*No write retry or rollback*'
            $script:attempts | Should -HaveCount 1
            Should -Invoke Start-Sleep -Exactly 0
        }
    }

    Context 'Subscription-vending billing-scope variable publication' {
        BeforeEach {
            Initialize-BicepSyncTestCandidate
            $script:billingScopes = [ordered]@{
                'avm/ptn/lz/sub-vending' =
                    '/providers/Microsoft.Billing/billingAccounts/account:segment/billingProfiles/profile/invoiceSections/section'
            }
            $script:billingJson = '{"avm/ptn/lz/sub-vending":"/providers/Microsoft.Billing/billingAccounts/account:segment/billingProfiles/profile/invoiceSections/section"}'
        }

        It 'plans and publishes the billing-scope map as a repository variable' {
            $plan = Invoke-AvmBicepTestTenantSync -Values $script:values -BillingScopes $script:billingScopes
            $plan.Status | Should -BeExactly 'Planned'
            $plan.ChangedNames | Should -Contain 'VALIDATE_MODULE_BILLING_SCOPES'
            Should -Invoke Invoke-AvmBicepTestTenantVariableApi -Exactly 0

            $published = Invoke-AvmBicepTestTenantSync -Values $script:values -BillingScopes $script:billingScopes -Apply
            $published.Status | Should -BeExactly 'Published'
            $script:consumer['VALIDATE_MODULE_BILLING_SCOPES'].Value | Should -BeExactly $script:billingJson
        }

        It 'publishes an empty map when no selector remains' {
            $result = Invoke-AvmBicepTestTenantSync -Values $script:values -BillingScopes @{} -Apply
            $result.Status | Should -BeExactly 'Published'
            $script:consumer['VALIDATE_MODULE_BILLING_SCOPES'].Value | Should -BeExactly '{}'
        }

        It 'rejects unexpected map entries before GitHub reads or writes' {
            { Invoke-AvmBicepTestTenantSync -Values $script:values -BillingScopes @{
                    'avm/res/storage/storage-account' = '/providers/Microsoft.Billing/billingAccounts/account/billingProfiles/profile/invoiceSections/section'
                } -Apply } | Should -Throw '*canonical subscription-vending root*'
            Should -Invoke Get-AvmBicepTestTenantSnapshot -Exactly 0
            Should -Invoke Invoke-AvmBicepTestTenantVariableApi -Exactly 0
        }
    }

    Context 'Subscription-vending cleanup-target publication' {
        BeforeEach {
            Initialize-BicepSyncTestCandidate
            $script:cleanupManagementGroups = [ordered]@{
                'avm/ptn/lz/sub-vending' = 'avm-subscription-vending'
            }
        }

        It 'publishes the canonical isolated cleanup target as a nonsecret variable' {
            $result = Invoke-AvmBicepTestTenantSync -Values $script:values `
                -SubscriptionCleanupManagementGroups $script:cleanupManagementGroups -Apply
            $result.Status | Should -BeExactly 'Published'
            $result.ChangedNames | Should -Be @('VALIDATE_MODULE_SUBSCRIPTION_CLEANUP_MANAGEMENT_GROUP_IDS')
            $script:consumer['VALIDATE_MODULE_SUBSCRIPTION_CLEANUP_MANAGEMENT_GROUP_IDS'].Value |
                Should -BeExactly '{"avm/ptn/lz/sub-vending":"avm-subscription-vending"}'
        }

        It 'rejects noncanonical cleanup-target mappings before GitHub reads or writes' {
            { Invoke-AvmBicepTestTenantSync -Values $script:values -SubscriptionCleanupManagementGroups @{
                    'avm/res/storage/storage-account' = 'avm-subscription-vending'
                } -Apply } | Should -Throw '*canonical subscription-vending root*'
            Should -Invoke Get-AvmBicepTestTenantSnapshot -Exactly 0
            Should -Invoke Invoke-AvmBicepTestTenantVariableApi -Exactly 0
        }

        It 'does not retarget an established isolated cleanup destination' {
            $null = Invoke-AvmBicepTestTenantSync -Values $script:values `
                -SubscriptionCleanupManagementGroups $script:cleanupManagementGroups -Apply
            { Invoke-AvmBicepTestTenantSync -Values $script:values -SubscriptionCleanupManagementGroups @{
                    'avm/ptn/lz/sub-vending' = 'other-vending-group'
                } -Apply } | Should -Throw '*cannot be retargeted*'
        }
    }
}

Describe 'Narrow GitHub nonsecret variable adapter' {
    BeforeEach {
        $script:oldToken = $env:GH_TOKEN
        $script:oldOffline = $env:AVM_OFFLINE
        $env:GH_TOKEN = 'fixture-installation-token'
        $env:AVM_OFFLINE = '0'
        $script:response = New-BicepSyncApiResponse -Data @{ total_count = 0; variables = @() }
        Mock Invoke-RepositorySyncProcess { $script:response }
    }

    AfterEach {
        $env:GH_TOKEN = $script:oldToken
        $env:AVM_OFFLINE = $script:oldOffline
    }

    It 'uses the existing argv process adapter, fixed host and target, and an environment token' {
        $result = Invoke-AvmBicepTestTenantVariableApi -Page 2
        $result.total_count | Should -Be 0
        Should -Invoke Invoke-RepositorySyncProcess -Exactly 1 -ParameterFilter {
            $Command -ceq 'gh' -and $TimeoutSec -eq 60 -and $Arguments -is [string[]] -and
            ($Arguments -join '|') -ceq 'api|--hostname|github.com|--method|GET|--header|Accept: application/vnd.github+json|--header|X-GitHub-Api-Version: 2022-11-28|--header|Cache-Control: no-cache|repos/Azure/bicep-registry-modules/actions/variables?per_page=100&page=2' -and
            $EnvVars.GH_TOKEN -ceq 'fixture-installation-token' -and
            $null -eq $EnvVars.GH_ENTERPRISE_TOKEN -and $null -eq $EnvVars.GITHUB_ENTERPRISE_TOKEN
        }
    }

    It 'uses POST for creation and PATCH for updates without shell interpolation or extra scopes' -ForEach @('POST', 'PATCH') {
        $payload = 'fixture-group'
        $null = Invoke-AvmBicepTestTenantVariableApi -Method $_ -Name 'VALIDATE_MODULE_BILLING_SCOPES' -Value $payload
        $script:expectedMethod = $_
        $script:expectedEndpoint = 'repos/Azure/bicep-registry-modules/actions/variables'
        if ($_ -ceq 'PATCH') { $script:expectedEndpoint += '/VALIDATE_MODULE_BILLING_SCOPES' }
        Should -Invoke Invoke-RepositorySyncProcess -Exactly 1 -ParameterFilter {
            $Arguments[4] -ceq $script:expectedMethod -and $Arguments[11] -ceq $script:expectedEndpoint -and
            $Arguments[12] -ceq '--raw-field' -and $Arguments[13] -ceq 'name=VALIDATE_MODULE_BILLING_SCOPES' -and
            $Arguments[14] -ceq '--raw-field' -and $Arguments[15] -ceq 'value=fixture-group' -and
            $Arguments.Count -eq 16 -and ($Arguments -join '|') -cnotmatch 'fixture-installation-token|/secrets'
        }
    }

    It 'never falls back or retries when GitHub refuses access or returns a transient failure' -ForEach @(403, 404, 500) {
        $script:response = New-BicepSyncApiResponse -Data @{} -ExitCode 1 -StdErr "sensitive-diagnostic-sentinel (HTTP $_)"
        { Get-AvmBicepTestTenantSnapshot } | Should -Throw "*HTTP $_*"
        Should -Invoke Invoke-RepositorySyncProcess -Exactly 1
        $caught = $null
        try { Invoke-AvmBicepTestTenantVariableApi -Method 'PATCH' -Name 'VALIDATE_MODULE_CLIENT_IDS' -Value 'fixture-value' }
        catch { $caught = $_.Exception.Message }
        $caught | Should -Not -BeNullOrEmpty
        $caught | Should -Not -Match 'sensitive-diagnostic-sentinel'
        Should -Invoke Invoke-RepositorySyncProcess -Exactly 2
    }

    It 'rejects retired selector, legacy, controller, administration, secret, and noncanonical names' -ForEach @(
        'TEST_BAMI_MODULE_PATHS',
        'ARM_TENANT_ID', 'TEST_BAMI_CONTROLLER_CLIENT_ID', 'TEST_BAMI_ADMIN_SUBSCRIPTION_ID',
        'TEST_BAMI_IDENTITY_RESOURCE_GROUP_NAME', 'GH_TOKEN', 'validate_tenant_id', '../secrets/ANY',
        'TEST_BAMI_TENANT_ID', 'TEST_BAMI_BICEP_CLIENT_ID', 'TEST_BAMI_SUBSCRIPTION_IDS',
        'TEST_BAMI_MANAGEMENT_GROUP_ID', 'TEST_BAMI_PERSISTENT_SUBSCRIPTION_ID',
        'TEST_SUBSCRIPTION_IDS', 'VALIDATE_SUBSCRIPTION_ID', 'ARM_MGMTGROUP_ID',
        'VALIDATE_TENANT_ID', 'VALIDATE_CLIENT_ID', 'VALIDATE_SUBSCRIPTION_IDS',
        'VALIDATE_MANAGEMENT_GROUP_ID', 'VALIDATE_PERSISTENT_SUBSCRIPTION_ID',
        'HCI_IMAGE_RECEIPT_STORAGE_ACCOUNT'
    ) {
        { Invoke-AvmBicepTestTenantVariableApi -Method 'POST' -Name $_ -Value 'fixture-value' } | Should -Throw
        Should -Invoke Invoke-RepositorySyncProcess -Exactly 0
    }

    It 'refuses invalid request combinations and never deletes variables' {
        { Invoke-AvmBicepTestTenantVariableApi -Method 'DELETE' -Name 'VALIDATE_MODULE_CLIENT_IDS' } | Should -Throw
        { Invoke-AvmBicepTestTenantVariableApi -Method 'POST' -Name 'VALIDATE_MODULE_CLIENT_IDS' } | Should -Throw '*explicit value*'
        { Invoke-AvmBicepTestTenantVariableApi -Method 'POST' -Name 'VALIDATE_MODULE_CLIENT_IDS' -Value 'value' -Page 1 } | Should -Throw '*pagination*'
        { Invoke-AvmBicepTestTenantVariableApi -Name 'VALIDATE_MODULE_CLIENT_IDS' } | Should -Throw '*collection*'
        Should -Invoke Invoke-RepositorySyncProcess -Exactly 0
    }

    It 'requires an explicit installation token and honors offline mode and WhatIf' {
        $env:GH_TOKEN = ''
        { Invoke-AvmBicepTestTenantVariableApi } | Should -Throw '*explicit target-scoped*'
        $env:GH_TOKEN = 'fixture-installation-token'
        $env:AVM_OFFLINE = '1'
        { Invoke-AvmBicepTestTenantVariableApi } | Should -Throw '*AVM_OFFLINE=1*'
        $env:AVM_OFFLINE = '0'
        { Invoke-AvmBicepTestTenantVariableApi -Method 'POST' -Name 'VALIDATE_MODULE_CLIENT_IDS' -Value 'value' -WhatIf } |
            Should -Throw '*not approved*'
        Should -Invoke Invoke-RepositorySyncProcess -Exactly 0
    }

    It 'snapshots only module mappings while ignoring shared and legacy values' {
        $unmanaged = @(
            'ARM_TENANT_ID', 'TEST_BAMI_CONTROLLER_CLIENT_ID', 'TEST_BAMI_MODULE_PATHS',
            'TEST_BAMI_TENANT_ID', 'TEST_BAMI_BICEP_CLIENT_ID', 'TEST_BAMI_SUBSCRIPTION_IDS',
            'TEST_BAMI_MANAGEMENT_GROUP_ID', 'TEST_BAMI_PERSISTENT_SUBSCRIPTION_ID',
            'TEST_SUBSCRIPTION_IDS', 'VALIDATE_SUBSCRIPTION_ID', 'ARM_MGMTGROUP_ID'
        )
        $script:response = New-BicepSyncApiResponse -Data @{
            total_count = 1 + $unmanaged.Count
            variables = @(
                New-BicepSyncApiVariable -Name 'VALIDATE_MODULE_CLIENT_IDS'
                foreach ($name in $unmanaged) { New-BicepSyncApiVariable -Name $name -Value 'unmanaged-invalid-value' }
            )
        }
        $snapshot = Get-AvmBicepTestTenantSnapshot
        $snapshot.Count | Should -Be 3
        @($snapshot.Keys | Sort-Object) | Should -Be @(@(
                'VALIDATE_MODULE_CLIENT_IDS', 'VALIDATE_MODULE_SUBSCRIPTION_CLEANUP_MANAGEMENT_GROUP_IDS',
                'VALIDATE_MODULE_BILLING_SCOPES'
            ) | Sort-Object)
        $snapshot.VALIDATE_MODULE_CLIENT_IDS.Value | Should -BeExactly 'fixture-value'
        $snapshot.VALIDATE_MODULE_CLIENT_IDS.CreatedAt | Should -BeExactly '2026-09-01T00:00:00.0000000Z'
        $snapshot.VALIDATE_MODULE_CLIENT_IDS.UpdatedAt | Should -BeExactly '2026-09-15T00:00:00.0000000Z'
        foreach ($name in $unmanaged) { $snapshot.Contains($name) | Should -BeFalse }
    }

    It 'distinguishes genuinely absent variables from unreadable collection responses' {
        $snapshot = Get-AvmBicepTestTenantSnapshot
        $snapshot.Count | Should -Be 3
        @($snapshot.Values | Where-Object { $null -ne $_ }) | Should -HaveCount 0
        $script:response.StdOut = ''
        { Get-AvmBicepTestTenantSnapshot } | Should -Throw '*empty variable collection*'
        $script:response.StdOut = '{'
        { Get-AvmBicepTestTenantSnapshot } | Should -Throw '*invalid variable collection JSON*'
    }

    It 'refuses malformed, incomplete, or ambiguous variable snapshots: <Case>' -ForEach @(
        @{ Case = 'missing schema'; Data = @{} }
        @{ Case = 'missing entries'; Data = @{ total_count = 1; variables = @() } }
        @{ Case = 'string count'; Data = @{ total_count = '0'; variables = @() } }
        @{ Case = 'negative count'; Data = @{ total_count = -1; variables = @() } }
        @{ Case = 'wrong collection type'; Data = @{ total_count = 0; variables = @{} } }
        @{ Case = 'duplicate names'; Data = @{ total_count = 2; variables = @(@{ name = 'LEGACY' }, @{ name = 'legacy' }) } }
        @{ Case = 'missing name'; Data = @{ total_count = 1; variables = @(@{ value = 'value' }) } }
        @{ Case = 'missing candidate value'; Data = @{ total_count = 1; variables = @(@{ name = 'VALIDATE_MODULE_CLIENT_IDS' }) } }
        @{ Case = 'missing timestamp'; Data = @{ total_count = 1; variables = @(@{ name = 'VALIDATE_MODULE_CLIENT_IDS'; value = 'value' }) } }
        @{ Case = 'invalid timestamp'; Data = @{ total_count = 1; variables = @(@{ name = 'VALIDATE_MODULE_CLIENT_IDS'; value = 'value'; created_at = 'not-a-date'; updated_at = 'not-a-date' }) } }
    ) {
        $script:response = New-BicepSyncApiResponse -Data $Data
        { Get-AvmBicepTestTenantSnapshot } | Should -Throw
    }

    It 'reads every page before treating an execution variable as absent' {
        $script:firstPage = @(1..99 | ForEach-Object { @{ name = "LEGACY_$_" } })
        $script:firstPage += New-BicepSyncApiVariable -Name 'VALIDATE_MODULE_CLIENT_IDS'
        Mock Invoke-RepositorySyncProcess {
            param($Arguments)
            if ($Arguments[11] -clike '*page=1') {
                return New-BicepSyncApiResponse -Data @{ total_count = 101; variables = $script:firstPage }
            }
            New-BicepSyncApiResponse -Data @{
                total_count = 101
                variables = @((New-BicepSyncApiVariable -Name 'VALIDATE_MODULE_BILLING_SCOPES' -Value 'fixture-group'))
            }
        }
        $snapshot = Get-AvmBicepTestTenantSnapshot
        $snapshot.VALIDATE_MODULE_CLIENT_IDS.Value | Should -BeExactly 'fixture-value'
        $snapshot.VALIDATE_MODULE_BILLING_SCOPES.Value | Should -BeExactly 'fixture-group'
        Should -Invoke Invoke-RepositorySyncProcess -Exactly 2
    }

    It 'rejects pagination drift instead of treating an inconsistent list as a safe snapshot' -ForEach @('count', 'duplicate', 'truncated') {
        $script:paginationFailure = $_
        Mock Invoke-RepositorySyncProcess {
            param($Arguments)
            if ($Arguments[11] -clike '*page=1') {
                return New-BicepSyncApiResponse -Data @{
                    total_count = 101
                    variables = @(1..100 | ForEach-Object { @{ name = "LEGACY_$_" } })
                }
            }
            $count = if ($script:paginationFailure -ceq 'count') { 102 } else { 101 }
            $entries = if ($script:paginationFailure -ceq 'truncated') { @() } else { @(@{ name = 'LEGACY_1' }) }
            New-BicepSyncApiResponse -Data @{ total_count = $count; variables = $entries }
        }
        { Get-AvmBicepTestTenantSnapshot } | Should -Throw
        Should -Invoke Invoke-RepositorySyncProcess -Exactly 2
    }

}

Describe 'Bicep variable adapter uses Invoke-AvmProcess without exposing credentials' {
    BeforeEach {
        $script:oldToken = $env:GH_TOKEN
        $script:oldOffline = $env:AVM_OFFLINE
        $env:GH_TOKEN = 'fixture-installation-token'
        $env:AVM_OFFLINE = '0'
        Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
            param($FilePath, $ArgumentList, $EnvVars, $IgnoreExitCode, $StreamOutput, $TimeoutSec)
            $script:processCall = [pscustomobject]@{
                FilePath = $FilePath
                ArgumentList = @($ArgumentList)
                EnvVars = $EnvVars
                IgnoreExitCode = $IgnoreExitCode
                StreamOutput = $StreamOutput
                TimeoutSec = $TimeoutSec
                Request = if ($ArgumentList[12] -ceq '--input') {
                    Get-Content -LiteralPath $ArgumentList[13] -Raw | ConvertFrom-Json -AsHashtable
                }
            }
            [pscustomobject]@{ ExitCode = 0; StdOut = '{"total_count":0,"variables":[]}'; StdErr = '' }
        }
    }

    AfterEach {
        $env:GH_TOKEN = $script:oldToken
        $env:AVM_OFFLINE = $script:oldOffline
    }

    It 'reaches the shared process boundary once with argv and no streaming or write retry' {
        $null = Invoke-AvmBicepTestTenantVariableApi -Method 'PATCH' `
            -Name 'VALIDATE_MODULE_CLIENT_IDS' -Value 'fixture-group'
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1
        [IO.Path]::IsPathRooted($script:processCall.FilePath) | Should -BeTrue
        @($script:processCall.ArgumentList) | Should -HaveCount 14
        $script:processCall.ArgumentList[12] | Should -BeExactly '--input'
        $script:processCall.Request.value | Should -BeExactly 'fixture-group'
        $script:processCall.EnvVars.GH_TOKEN | Should -BeExactly 'fixture-installation-token'
        $script:processCall.EnvVars.GH_HOST | Should -BeExactly 'github.com'
        $script:processCall.EnvVars.GITHUB_TOKEN | Should -BeNullOrEmpty
        $script:processCall.EnvVars.GH_DEBUG | Should -BeNullOrEmpty
        $script:processCall.EnvVars.GH_PROMPT_DISABLED | Should -BeExactly '1'
        $script:processCall.IgnoreExitCode | Should -BeTrue
        $script:processCall.StreamOutput | Should -BeFalse
        $script:processCall.TimeoutSec | Should -Be 60
    }

}

Describe 'Monorepo workflow isolation and trusted input boundary' {
    BeforeAll {
        $script:workflow = (Get-Content -LiteralPath (Join-Path $script:root '.github' 'workflows' 'repository-management-monorepo-identities.yml') -Raw).Replace("`r`n", "`n")
        $script:identitiesJob = [regex]::Match($script:workflow, '(?ms)^  sync-module-identities:\n.*\z').Value
        $script:entry = Get-Content -LiteralPath (Join-Path $script:syncScripts 'Invoke-BicepTestTenantSync.ps1') -Raw
    }

    It 'uses the shared identity workflow for both ecosystems and retires the shared-variable writer' {
        @([regex]::Matches($script:workflow, '(?m)^  ([a-z][a-z-]+):\n    name:') |
            ForEach-Object { $_.Groups[1].Value }) | Should -Be @('sync-module-identities')
        Test-Path -LiteralPath (Join-Path $script:root '.github' 'workflows' 'repository-management-bicep-sync.yml') |
            Should -BeFalse
        $script:workflow | Should -Match '"repository":"bicep-registry-modules"'
        $script:workflow | Should -Match '"repository":"avm"'
        $script:workflow | Should -Not -Match 'vars\.TEST_BAMI_|Publish-TerraformMonorepoTestVariables.ps1.*@options'
    }

    It 'reads and validates BAMI configuration before OIDC with two repo-scoped read tokens' {
        $script:workflow | Should -Match 'id: bami-avm-variables-token'
        $script:workflow | Should -Match 'id: bami-bicep-variables-token'
        $script:workflow | Should -Match 'id: bami-config'
        $tokens = @([regex]::Matches($script:workflow, '(?m)^          INPUT_PERMISSION-ACTIONS-VARIABLES: (read|write)$') |
            ForEach-Object { $_.Groups[1].Value })
        $tokens | Should -Be @('read', 'read', 'write', 'write')
        $script:workflow | Should -Match '(?m)^          repositories: avm$'
        $script:workflow | Should -Match '(?m)^          repositories: bicep-registry-modules$'
        $script:workflow.IndexOf('Resolve BAMI sync configuration') |
            Should -BeLessThan $script:workflow.IndexOf('Sign in with the state backend identity')
        $script:workflow.IndexOf('Resolve BAMI sync configuration') |
            Should -BeLessThan $script:workflow.IndexOf('Sign in with the BAMI controller')
    }

    It 'uses write tokens only for Terraform preflight and module map publication' {
        $script:workflow | Should -Match "(?m)^        if: matrix.ecosystem == 'Terraform' && env.APPLY_IDENTITIES == 'true'$"
        $script:workflow | Should -Match 'Publish-TerraformMonorepoTestVariables.ps1'
        $script:workflow | Should -Match '\) -VerifyTarget'
        $script:workflow | Should -Not -Match "Invoke-BicepTestTenantSync.ps1'\) -PlanOnly"
        $implementation = Get-Content -LiteralPath (Join-Path $script:syncScripts 'lib' 'GitHubVariables.ps1') -Raw
        foreach ($name in @(
            'VALIDATE_MODULE_CLIENT_IDS',
            'VALIDATE_MODULE_SUBSCRIPTION_CLEANUP_MANAGEMENT_GROUP_IDS',
            'VALIDATE_MODULE_BILLING_SCOPES'
        )) {
            $implementation | Should -Match ([regex]::Escape("'$name'"))
        }
        $implementation | Should -Not -Match "'VALIDATE_TENANT_ID'|'VALIDATE_CLIENT_ID'|'VALIDATE_SUBSCRIPTION_IDS'|'HCI_IMAGE_RECEIPT_STORAGE_ACCOUNT'"
    }

    It 'uses resolved controller inputs for Bicep mapping validation after identity apply' {
        $mappingLogin = [regex]::Match(
            $script:identitiesJob,
            '(?ms)^      - name: Sign in with the BAMI controller for mapping validation\n.*?(?=^      - |\z)'
        ).Value
        $mappingLogin | Should -Match 'tenant-id: \$\{\{ steps\.bami-config\.outputs\.tenant-id \}\}'
        $mappingLogin | Should -Match 'subscription-id: \$\{\{ steps\.bami-config\.outputs\.subscription-id \}\}'
        $mappingLogin | Should -Match 'client-id: \$\{\{ steps\.bami-config\.outputs\.client-id \}\}'
        $script:identitiesJob.IndexOf('Provision dedicated module identities') |
            Should -BeLessThan $script:identitiesJob.IndexOf('Create fresh target-scoped Variables token')
        $script:identitiesJob | Should -Match 'steps\.publish-token\.outputs\.token'
        $mappingLogin | Should -Match 'uses: azure/login@7ddb5af1ef8758cf1353cf3b42f940aee27ba21c'
        $mappingLogin | Should -Match "(?m)^        if: matrix.ecosystem == 'Bicep' && env.APPLY_IDENTITIES == 'true'$"
        $script:identitiesJob | Should -Match "(?m)^            \(matrix.ecosystem == 'Terraform' && github.ref == 'refs/heads/main' && github.ref_protected &&$"
        $script:identitiesJob | Should -Match "(?m)^              \(\(github.event_name == 'workflow_dispatch' && !inputs.plan_only\) \|\|\n               github.event_name == 'schedule'\)\) \}\}$"
        $script:identitiesJob | Should -Match '(?m)^      - name: Publish nonsecret module client IDs\n        if: env.APPLY_IDENTITIES == ''true''$'
        @([regex]::Matches($script:identitiesJob, '(?m)^\s+uses: azure/login@')) | Should -HaveCount 2
        foreach ($field in @('TENANT_ID', 'SUBSCRIPTION_ID', 'CLIENT_ID', 'STORAGE_ACCOUNT_NAME', 'STORAGE_CONTAINER_NAME')) {
            $script:identitiesJob | Should -Match "ARM_BACKEND_${field}:"
        }
        foreach ($reference in [regex]::Matches($script:identitiesJob, '(?m)^\s+uses: ([^@\s]+)@([^\s]+)')) {
            $reference.Groups[2].Value | Should -Match '^[0-9a-f]{40}$'
        }
    }

    It 'keeps the canonical selector, shared validation, and process boundaries' {
        $script:entry | Should -Match "'repository-management' 'repository-config' 'config.json'"
        $script:entry | Should -Match 'Resolve-AvmBicepSubscriptionVendingBillingScopes'
        $script:entry | Should -Not -Match 'TEST_BAMI_MODULE_PATHS|/contents/|/secrets|gh secret|Invoke-WebRequest|Invoke-RestMethod'
        $implementation = Get-Content -LiteralPath (Join-Path $script:syncScripts 'lib' 'TestTenantSync.ps1') -Raw
        $implementation | Should -Match 'Get-AvmBamiSettings -Values \$Values'
        $implementation | Should -Not -Match 'Get-AvmHciImageReceiptStorageAccount|VALIDATE_TENANT_ID|VALIDATE_CLIENT_ID|VALIDATE_SUBSCRIPTION_IDS'
    }

    It 'retains serialized writers and parses changed scripts as LF UTF-8' {
        $script:workflow | Should -Match '(?m)^concurrency:\n  group: bicep-sync\n  cancel-in-progress: false$'
        foreach ($path in @(
            (Join-Path $script:syncScripts 'Invoke-BicepTestTenantSync.ps1'),
            (Join-Path $script:syncScripts 'lib' 'GitHubVariables.ps1'),
            (Join-Path $script:syncScripts 'lib' 'TestTenantSync.ps1'),
            (Join-Path $script:syncScripts 'Publish-TerraformMonorepoTestVariables.ps1'),
            (Join-Path $script:syncScripts 'lib' 'TerraformTestVariables.ps1'),
            (Join-Path $script:root 'repository-management' 'shared' 'TestTenant.ps1'),
            (Join-Path $script:root 'repository-management' 'shared' 'BamiSyncSettings.ps1'),
            (Join-Path $script:root 'repository-management' 'shared' 'Resolve-BamiSyncConfig.ps1'),
            (Join-Path $PSScriptRoot 'BamiSyncSettings.Tests.ps1'),
            (Join-Path $PSScriptRoot 'BicepTestTenantSync.Tests.ps1')
        )) {
            $bytes = [IO.File]::ReadAllBytes($path)
            @($bytes | Where-Object { $_ -eq 13 }) | Should -HaveCount 0
            [Convert]::ToHexString($bytes[0..2]) | Should -Not -BeExactly 'EFBBBF'
            $tokens = $null
            $parseErrors = $null
            $null = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$parseErrors)
            @($parseErrors) | Should -HaveCount 0
        }
    }
}