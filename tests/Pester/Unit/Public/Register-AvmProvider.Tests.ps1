#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $moduleRoot = Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'Avm.Authoring')
    Import-Module (Join-Path $moduleRoot 'Avm.Authoring.psd1') -Force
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

Describe 'Register-AvmProvider unit orchestration without Azure access' {
    BeforeEach {
        $env:ARM_SUBSCRIPTION_ID = $script:subscription
        $script:scenario = [pscustomobject]@{
            AccountId = $script:subscription
            Providers = @(
                [pscustomobject]@{
                    Namespace = 'Microsoft.Compute'
                    Name = ''
                    FullName = 'Microsoft.Compute'
                }
            )
            Registration = [pscustomobject]@{
                Registered = @('Microsoft.Compute')
                AlreadyRegistered = @()
            }
        }
        $scenario = $script:scenario

        Mock Test-AvmModuleVersion -ModuleName Avm.Authoring {}
        Mock Get-Item -ModuleName Avm.Authoring {
            [pscustomobject]@{
                PSProvider = [pscustomobject]@{ Name = 'FileSystem' }
                PSIsContainer = $true
                FullName = 'virtual-module-root'
            }
        }
        Mock Get-AvmModuleContextInternal -ModuleName Avm.Authoring {
            [pscustomobject]@{ Root = 'virtual-module-root'; Ecosystem = 'bicep' }
        }
        Mock Get-AvmContextRequiredRegistration -ModuleName Avm.Authoring -MockWith ({
                $scenario.Providers
            }.GetNewClosure())
        Mock Read-AvmRequiredRegistration -ModuleName Avm.Authoring -MockWith ({
                $scenario.Providers
            }.GetNewClosure())
        Mock Resolve-AvmAzureCli -ModuleName Avm.Authoring {
            [pscustomobject]@{
                Path = 'mock-az'; ArgumentPrefix = [string[]]@(); EnvVars = @{}
            }
        }
        Mock Invoke-AvmAzureCli -ModuleName Avm.Authoring -MockWith ({
                param($ArgumentList)
                if ($ArgumentList[0..1] -join ' ' -cne 'account show') {
                    throw 'Only the account identity check should run in this unit fixture.'
                }
                [pscustomobject]@{ StdOut = $scenario.AccountId; ExitCode = 0 }
            }.GetNewClosure())
        Mock Invoke-AvmSubscriptionRegistration -ModuleName Avm.Authoring -MockWith ({
                param($AssertIdentity)
                & $AssertIdentity
                $scenario.Registration
            }.GetNewClosure())
    }

    It 'registers exact-module providers through the shared engine and output contract' {
        $result = Register-AvmProvider -Path 'virtual-module-root' -SubscriptionId $script:subscription

        $result.Status | Should -BeExactly 'pass'
        $result.SubscriptionId | Should -BeExactly $script:subscription
        $result.ProvidersTotal | Should -Be 1
        $result.RegisteredProviders | Should -Be @('Microsoft.Compute')
        $result.AlreadyRegisteredProviders.Count | Should -Be 0
        Should -Invoke Invoke-AvmSubscriptionRegistration -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
            $Kind -ceq 'Provider' -and $Root -ceq 'virtual-module-root' -and
            $SubscriptionId -ceq $script:subscription -and $Requirement[0].Namespace -ceq 'Microsoft.Compute'
        }
        Should -Invoke Invoke-AvmAzureCli -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
            $ArgumentList -join ' ' -ceq 'account show --query id --output tsv --only-show-errors'
        }
    }

    It 'selects a repository-root provider map by exact ModulePath without classifying Path' {
        $result = Register-AvmProvider -Path 'virtual-module-root' `
            -ModulePath 'avm/res/azure-stack-hci/logical-network' -SubscriptionId $script:subscription

        $result.Status | Should -BeExactly 'pass'
        Should -Invoke Get-AvmModuleContextInternal -ModuleName Avm.Authoring -Exactly 0
        Should -Invoke Read-AvmRequiredRegistration -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
            $Root -ceq 'virtual-module-root' -and
            $ModulePath -ceq 'avm/res/azure-stack-hci/logical-network' -and
            $Kind -ceq 'Provider'
        }
    }

    It 'skips absent requirements before resolving Azure CLI' {
        $script:scenario.Providers = @()

        $result = Register-AvmProvider -Path 'virtual-module-root' -SubscriptionId $script:subscription

        $result.Status | Should -BeExactly 'skipped'
        $result.ProvidersTotal | Should -Be 0
        Should -Invoke Resolve-AvmAzureCli -ModuleName Avm.Authoring -Exactly 0
        Should -Invoke Invoke-AvmSubscriptionRegistration -ModuleName Avm.Authoring -Exactly 0
    }

    It 'validates a nonempty manifest offline under WhatIf' {
        $result = Register-AvmProvider -Path 'virtual-module-root' `
            -SubscriptionId $script:subscription -WhatIf

        $result.Status | Should -BeExactly 'skipped'
        $result.ProvidersTotal | Should -Be 1
        $result.Reason | Should -Match 'WhatIf'
        Should -Invoke Resolve-AvmAzureCli -ModuleName Avm.Authoring -Exactly 0
        Should -Invoke Invoke-AvmSubscriptionRegistration -ModuleName Avm.Authoring -Exactly 0
    }

    It 'rejects a mismatched ARM_SUBSCRIPTION_ID before Azure access' {
        $env:ARM_SUBSCRIPTION_ID = $script:otherSubscription

        { Register-AvmProvider -Path 'virtual-module-root' -SubscriptionId $script:subscription } |
            Should -Throw '*does not match*'
        Should -Invoke Resolve-AvmAzureCli -ModuleName Avm.Authoring -Exactly 0
    }

    It 'rejects Azure CLI selected to another subscription' {
        $script:scenario.AccountId = $script:otherSubscription

        { Register-AvmProvider -Path 'virtual-module-root' -SubscriptionId $script:subscription } |
            Should -Throw '*Azure CLI is not selected*'
    }

    It 'rejects a malformed subscription GUID before Azure access' {
        { Register-AvmProvider -Path 'virtual-module-root' -SubscriptionId 'production' } |
            Should -Throw '*explicit, nonempty subscription GUID*'
        Should -Invoke Resolve-AvmAzureCli -ModuleName Avm.Authoring -Exactly 0
    }
}
