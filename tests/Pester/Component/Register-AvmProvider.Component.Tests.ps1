#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    Import-Module (Join-Path $repoRoot 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force
    $script:subscription = '11111111-2222-4333-8444-555555555555'
    $script:otherSubscription = '99999999-2222-4333-8444-555555555555'
    $script:originalSubscription = $env:ARM_SUBSCRIPTION_ID
}

AfterAll {
    if ($null -eq $script:originalSubscription) {
        Remove-Item Env:\ARM_SUBSCRIPTION_ID -ErrorAction SilentlyContinue
    }
    else {
        $env:ARM_SUBSCRIPTION_ID = $script:originalSubscription
    }
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Register-AvmProvider with a Bicep registry manifest' -Tag Component {
    BeforeEach {
        $script:registry = Join-Path $TestDrive ('registry-' + [guid]::NewGuid().ToString('N'))
        $script:modulePath = 'avm/res/azure-stack-hci/logical-network'
        $script:moduleRoot = Join-Path $script:registry 'avm' 'res' 'azure-stack-hci' 'logical-network'
        $null = New-Item -ItemType Directory -Path $script:moduleRoot -Force
        Set-Content -LiteralPath (Join-Path $script:moduleRoot 'main.bicep') -Value 'output ok bool = true' -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $script:registry '.required-resource-providers.json') -Value (
            ConvertTo-Json -InputObject @{
                $script:modulePath = @('Microsoft.Compute')
            } -Compress
        ) -Encoding utf8NoBOM
        $env:ARM_SUBSCRIPTION_ID = $script:subscription

        $script:scenario = [pscustomobject]@{
            AccountId = $script:subscription
            States = [System.Collections.Generic.Queue[string]]::new()
            Calls = [System.Collections.Generic.List[object]]::new()
        }
        $scenario = $script:scenario
        $scenario.States.Enqueue('NotRegistered')
        $scenario.States.Enqueue('Registering')
        $scenario.States.Enqueue('Registered')

        Mock Test-AvmModuleVersion -ModuleName Avm.Authoring {}
        Mock Resolve-AvmAzureCli -ModuleName Avm.Authoring {
            [pscustomobject]@{
                Path = 'mock-az'; ArgumentPrefix = [string[]]@(); EnvVars = @{}
            }
        }
        Mock Invoke-AvmProcess -ModuleName Avm.Authoring -MockWith ({
                param($ArgumentList)
                $scenario.Calls.Add([string[]]@($ArgumentList))
                $command = "$($ArgumentList[0]) $($ArgumentList[1])"
                $stdout = switch ($command) {
                    'account show' { $scenario.AccountId; break }
                    'provider register' { ''; break }
                    'provider show' {
                        $state = if ($scenario.States.Count -gt 0) { $scenario.States.Dequeue() } else { 'Registered' }
                        @{
                            id = "/subscriptions/$($scenario.AccountId)/providers/Microsoft.Compute"
                            namespace = 'Microsoft.Compute'
                            registrationState = $state
                        } | ConvertTo-Json -Compress
                        break
                    }
                    default { throw "Unexpected Azure CLI call: $command" }
                }
                [pscustomobject]@{ StdOut = [string]$stdout; ExitCode = 0 }
            }.GetNewClosure())
        Mock Start-Sleep -ModuleName Avm.Authoring {}
    }

    It 'exports the cmdlet and routes avm register-providers to it' {
        Get-Command Register-AvmProvider -Module Avm.Authoring | Should -Not -BeNullOrEmpty
        (Get-Module Avm.Authoring).PrivateData.AvmCapabilities.PublicProviderRegistration |
            Should -Be 1
        $entry = InModuleScope Avm.Authoring {
            Get-AvmVerbRegistry | Where-Object { ($_.Path -join ' ') -ceq 'register-providers' }
        }
        $entry.Cmdlet | Should -BeExactly 'Register-AvmProvider'
    }

    It 'registers providers from the exact repository-root map with explicit subscription identity' {
        $result = Register-AvmProvider -Path $script:registry -ModulePath $script:modulePath `
            -SubscriptionId $script:subscription -PollIntervalSeconds 1

        $result.Status | Should -BeExactly 'pass'
        $result.ProvidersTotal | Should -Be 1
        $result.RegisteredProviders | Should -Be @('Microsoft.Compute')
        $script:scenario.Calls | Should -HaveCount 8
        ($script:scenario.Calls | ForEach-Object { $_[0..1] -join ' ' }) |
            Should -Be @(
                'account show', 'provider show',
                'account show', 'provider register',
                'account show', 'provider show',
                'account show', 'provider show'
            )
        foreach ($call in $script:scenario.Calls) {
            if ($call[0] -cne 'provider') { continue }
            $index = [array]::IndexOf($call, '--subscription')
            $call[$index + 1] | Should -BeExactly $script:subscription
        }
    }

    It 'supports module-root invocation and CLI-shaped flags under WhatIf' {
        $direct = Register-AvmProvider -Path $script:moduleRoot -SubscriptionId $script:subscription -WhatIf
        $direct.Status | Should -BeExactly 'skipped'
        $direct.ProvidersTotal | Should -Be 1

        $cli = avm register-providers --path $script:registry --module-path $script:modulePath `
            --subscription-id $script:subscription --what-if --passthru
        $cli.Status | Should -BeExactly 'skipped'
        $cli.ProvidersTotal | Should -Be 1
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
    }

    It 'skips when the selected module has no provider entry' {
        Set-Content -LiteralPath (Join-Path $script:registry '.required-resource-providers.json') `
            -Value '{"avm/res/other/module":["Microsoft.Compute"]}' -Encoding utf8NoBOM

        $result = Register-AvmProvider -Path $script:registry -ModulePath $script:modulePath `
            -SubscriptionId $script:subscription

        $result.Status | Should -BeExactly 'skipped'
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
    }

    It 'rejects a mismatched selected account before registration' {
        $script:scenario.AccountId = $script:otherSubscription

        { Register-AvmProvider -Path $script:registry -ModulePath $script:modulePath `
                -SubscriptionId $script:subscription } | Should -Throw '*Azure CLI is not selected*'
        $script:scenario.Calls.Count | Should -Be 1
    }
}
