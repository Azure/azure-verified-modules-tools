BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    . (Join-Path $script:root 'repository-management' 'shared' 'BamiSyncSettings.ps1')

    function New-BamiSyncFixture {
        $subscriptions = foreach ($number in 1..28) {
            $entry = @{
                name = "test-$number"
                id = '00000000-0000-4000-8000-{0:000000000000}' -f ($number + 10)
            }
            if ($number -eq 1) { $entry.tag = 'Azure Local' }
            $entry
        }
        $control = [ordered]@{
            TEST_BAMI_TENANT_ID = '10000000-0000-4000-8000-000000000001'
            TEST_BAMI_CONTROLLER_CLIENT_ID = '10000000-0000-4000-8000-000000000002'
            TEST_BAMI_ADMIN_SUBSCRIPTION_ID = '10000000-0000-4000-8000-000000000003'
            TEST_BAMI_MANAGEMENT_GROUP_ID = 'mg-bami-test'
            TEST_BAMI_IDENTITY_RESOURCE_GROUP_NAME = 'rg-bami-test'
            TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_RESOURCE_ID = '/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-avm-managed-identities/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-avm-subscription-vending'
            TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_CLIENT_ID = '10000000-0000-4000-8000-000000000006'
            TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_PRINCIPAL_ID = '10000000-0000-4000-8000-000000000007'
            TEST_BAMI_SUBSCRIPTION_VENDING_MANAGEMENT_GROUP_ID = 'mg-bami-vending'
            TEST_BAMI_SUBSCRIPTION_VENDING_BILLING_SCOPE = '/providers/Microsoft.Billing/billingAccounts/account:segment/billingProfiles/profile/invoiceSections/section'
        }
        $settings = Get-AvmBamiSettings -Values (@{} + $control + @{
                TEST_BAMI_SUBSCRIPTION_IDS = $subscriptions
                TEST_BAMI_BICEP_CLIENT_ID = '10000000-0000-4000-8000-000000000004'
                TEST_BAMI_PERSISTENT_SUBSCRIPTION_ID = '10000000-0000-4000-8000-000000000005'
            })
        [ordered]@{
            ControlJson = ConvertTo-Json -InputObject $control -Depth 5 -Compress
            Avm = [ordered]@{
                ARM_TENANT_ID = $settings.TEST_BAMI_TENANT_ID
                TEST_SUBSCRIPTION_IDS = $settings.TEST_BAMI_SUBSCRIPTION_IDS
            }
            Bicep = [ordered]@{
                VALIDATE_TENANT_ID = $settings.TEST_BAMI_TENANT_ID
                VALIDATE_CLIENT_ID = $settings.TEST_BAMI_BICEP_CLIENT_ID
                VALIDATE_PERSISTENT_SUBSCRIPTION_ID = $settings.TEST_BAMI_PERSISTENT_SUBSCRIPTION_ID
                VALIDATE_MANAGEMENT_GROUP_ID = $settings.TEST_BAMI_MANAGEMENT_GROUP_ID
                VALIDATE_SUBSCRIPTION_IDS = $settings.TEST_BAMI_SUBSCRIPTION_IDS
                HCI_IMAGE_RECEIPT_STORAGE_ACCOUNT = Get-AvmHciImageReceiptStorageAccount -Settings $settings
            }
        }
    }
}

Describe 'BAMI sync configuration contract' {
    BeforeEach {
        $script:fixture = New-BamiSyncFixture
    }

    It 'combines and validates the flat control variable with both shared projections' {
        $result = Resolve-AvmBamiSyncSettings `
            -ControlJson $script:fixture.ControlJson `
            -AvmVariables $script:fixture.Avm `
            -BicepVariables $script:fixture.Bicep

        $result.TEST_BAMI_CONTROLLER_CLIENT_ID | Should -BeExactly '10000000-0000-4000-8000-000000000002'
        $result.TEST_BAMI_SUBSCRIPTION_IDS | Should -BeExactly $script:fixture.Avm.TEST_SUBSCRIPTION_IDS
        $result.TEST_BAMI_BICEP_CLIENT_ID | Should -BeExactly $script:fixture.Bicep.VALIDATE_CLIENT_ID
        $result.TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_PRINCIPAL_ID |
            Should -BeExactly '10000000-0000-4000-8000-000000000007'
    }

    It 'rejects unexpected or missing control fields' {
        $control = ConvertFrom-Json -InputObject $script:fixture.ControlJson -AsHashtable
        $control.extra = 'not-owned'
        { Resolve-AvmBamiSyncSettings -ControlJson ($control | ConvertTo-Json -Compress) `
                -AvmVariables $script:fixture.Avm -BicepVariables $script:fixture.Bicep } |
            Should -Throw '*exactly the controller and subscription-vending contract fields*'
        $control.Remove('extra')
        $control.Remove('TEST_BAMI_IDENTITY_RESOURCE_GROUP_NAME')
        { Resolve-AvmBamiSyncSettings -ControlJson ($control | ConvertTo-Json -Compress) `
                -AvmVariables $script:fixture.Avm -BicepVariables $script:fixture.Bicep } |
            Should -Throw '*exactly the controller and subscription-vending contract fields*'
    }

    It 'rejects lifecycle projection disagreement before Azure access: <Field>' -ForEach @(
        @{ Field = 'tenant'; Target = 'Avm'; Name = 'ARM_TENANT_ID'; Value = '77777777-7777-4777-8777-777777777777' }
        @{ Field = 'management group'; Target = 'Bicep'; Name = 'VALIDATE_MANAGEMENT_GROUP_ID'; Value = 'other' }
        @{ Field = 'subscription pool'; Target = 'Bicep'; Name = 'VALIDATE_SUBSCRIPTION_IDS'; Value = '[{"name":"other","id":"77777777-7777-4777-8777-777777777777"}]' }
        @{ Field = 'HCI binding'; Target = 'Bicep'; Name = 'HCI_IMAGE_RECEIPT_STORAGE_ACCOUNT'; Value = 'wrong' }
    ) {
        $script:fixture[$Target][$Name] = $Value
        { Resolve-AvmBamiSyncSettings -ControlJson $script:fixture.ControlJson `
                -AvmVariables $script:fixture.Avm -BicepVariables $script:fixture.Bicep } |
            Should -Throw
    }
}

Describe 'BAMI sync configuration reads' {
    BeforeEach {
        $script:fixture = New-BamiSyncFixture
        $script:variables = @{} + $script:fixture.Avm + $script:fixture.Bicep
        $script:variables.TEST_BAMI_SYNC_CONFIG = $script:fixture.ControlJson
        Mock Invoke-RepositorySyncProcess {
            param($Arguments, $EnvVars)
            $repository = if ($Arguments[-1] -like 'repos/Azure/avm/*') { 'Azure/avm' } else { 'Azure/bicep-registry-modules' }
            $name = ($Arguments[-1] -split '/')[-1]
            [pscustomobject]@{
                ExitCode = 0
                StdOut = ConvertTo-Json -InputObject @{ name = $name; value = $script:variables[$name] } -Compress
                StdErr = ''
            }
        }
    }

    It 'reads only the allowlisted variables through the matching repo-scoped token' {
        Get-AvmBamiSyncSettingsFromGitHub -AvmToken 'avm-read-token' -BicepToken 'bicep-read-token'

        Should -Invoke Invoke-RepositorySyncProcess -Times 3 -Exactly -ParameterFilter {
            $Arguments[-1] -like 'repos/Azure/avm/*' -and $EnvVars.GH_TOKEN -ceq 'avm-read-token'
        }
        Should -Invoke Invoke-RepositorySyncProcess -Times 6 -Exactly -ParameterFilter {
            $Arguments[-1] -like 'repos/Azure/bicep-registry-modules/*' -and $EnvVars.GH_TOKEN -ceq 'bicep-read-token'
        }
    }

    It 'rejects a response with the wrong variable name' {
        Mock Invoke-RepositorySyncProcess {
            [pscustomobject]@{
                ExitCode = 0
                StdOut = '{"name":"OTHER","value":"value"}'
                StdErr = ''
            }
        }
        { Get-AvmBamiSyncSettingsFromGitHub -AvmToken 'avm' -BicepToken 'bicep' } |
            Should -Throw '*malformed ARM_TENANT_ID variable*'
    }

    It 'retries only transient read failures' {
        $script:attempt = 0
        Mock Start-Sleep {}
        Mock Invoke-RepositorySyncProcess {
            $script:attempt++
            if ($script:attempt -le 2) {
                return [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'HTTP 503: unavailable' }
            }
            [pscustomobject]@{
                ExitCode = 0
                StdOut = '{"name":"ARM_TENANT_ID","value":"10000000-0000-4000-8000-000000000001"}'
                StdErr = ''
            }
        }

        Get-AvmBamiSyncRepositoryVariable `
            -Repository 'Azure/avm' -Name 'ARM_TENANT_ID' -Token 'avm-read-token' |
            Should -BeExactly '10000000-0000-4000-8000-000000000001'
        Should -Invoke Invoke-RepositorySyncProcess -Times 3 -Exactly
        Should -Invoke Start-Sleep -Times 2 -Exactly
    }

    It 'loads the shared process boundary before the workflow entry point can read variables' {
        $entry = Get-Content -LiteralPath (
            Join-Path $script:root 'repository-management' 'shared' 'Resolve-BamiSyncConfig.ps1'
        ) -Raw
        $entry.IndexOf('Import-Module') | Should -BeGreaterThan -1
        $entry.IndexOf('Import-Module') |
            Should -BeLessThan $entry.IndexOf('Get-AvmBamiSyncSettingsFromGitHub')
    }
}
