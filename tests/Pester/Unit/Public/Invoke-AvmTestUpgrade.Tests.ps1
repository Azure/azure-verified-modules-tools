#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $script:moduleRoot = Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'Avm.Authoring')
    & (Join-Path $PSScriptRoot '..' '..' 'Import-AvmTestModule.ps1') `
        -SourceManifest (Join-Path $script:moduleRoot 'Avm.Authoring.psd1')
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-AvmTestUpgrade' {
    It 'routes Bicep modules to the Bicep engine' {
        InModuleScope 'Avm.Authoring' {
            Mock Test-AvmModuleVersion {}
            Mock Get-AvmModuleContextInternal { [pscustomobject]@{ Root = 'module'; Ecosystem = 'bicep' } }
            Mock Invoke-AvmTerraformTestUpgrade { throw 'The Terraform engine must not run.' }
            Mock Invoke-AvmBicepTestUpgrade { '["max"]' }
            Invoke-AvmTestUpgrade -Path 'module' -List | Should -BeExactly '["max"]'
            Invoke-AvmTestUpgrade -Path 'module' -Location 'westus2' -Confirm:$false
            Should -Invoke Invoke-AvmBicepTestUpgrade -Exactly 1 -ParameterFilter { $List }
            Should -Invoke Invoke-AvmBicepTestUpgrade -Exactly 1 -ParameterFilter { $Location -ceq 'westus2' -and -not $List }
        }
    }

    It 'rejects an option of the other ecosystem: <Case>' -ForEach @(
        @{ Case = '-Location for Terraform'; TargetEcosystem = 'terraform'; Arguments = @{ Location = 'westus2' }; Message = '*-Location applies to Bicep*' }
        @{ Case = '-MaxRetry for Bicep'; TargetEcosystem = 'bicep'; Arguments = @{ MaxRetry = 1 }; Message = '*-MaxRetry applies to Terraform*' }
    ) {
        {
            InModuleScope 'Avm.Authoring' -Parameters @{ TargetEcosystem = $TargetEcosystem; Arguments = $Arguments } {
                param($TargetEcosystem, $Arguments)
                Mock Test-AvmModuleVersion {}
                Mock Get-AvmModuleContextInternal { [pscustomobject]@{ Root = 'module'; Ecosystem = $TargetEcosystem } }
                Mock Invoke-AvmTerraformTestUpgrade { throw 'The engine must not run.' }
                Mock Invoke-AvmBicepTestUpgrade { throw 'The engine must not run.' }
                Invoke-AvmTestUpgrade -Path 'module' -Confirm:$false @Arguments
            }
        } | Should -Throw $Message
    }

    It 'refuses a cleanup it cannot run safely: <Case>' -ForEach @(
        @{ Case = 'with -List'; Arguments = @{ Cleanup = $true; List = $true; WorkspacePath = 'workspace' } }
        @{ Case = 'with -KeepResources'; Arguments = @{ Cleanup = $true; KeepResources = $true; WorkspacePath = 'workspace' } }
        @{ Case = 'without the interrupted run''s workspace'; Arguments = @{ Cleanup = $true } }
    ) {
        {
            InModuleScope 'Avm.Authoring' -Parameters @{ Arguments = $Arguments } {
                param($Arguments)
                Mock Test-AvmModuleVersion {}
                Mock Get-AvmModuleContextInternal { [pscustomobject]@{ Root = 'module'; Ecosystem = 'terraform' } }
                Mock Invoke-AvmTerraformTestUpgrade { throw 'The engine must not run.' }
                Invoke-AvmTestUpgrade -Path 'module' @Arguments
            }
        } | Should -Throw '*-Cleanup*'
    }

    It 'lists without the version check and deploys only when confirmed' {
        InModuleScope 'Avm.Authoring' {
            Mock Test-AvmModuleVersion {}
            Mock Get-AvmModuleContextInternal { [pscustomobject]@{ Root = 'module'; Ecosystem = 'terraform' } }
            Mock Invoke-AvmTerraformTestUpgrade { '["default"]' }
            Invoke-AvmTestUpgrade -Path 'module' -List | Should -BeExactly '["default"]'
            Should -Invoke Test-AvmModuleVersion -Exactly 0
            Should -Invoke Invoke-AvmTerraformTestUpgrade -Exactly 1 -ParameterFilter { $List }
            Invoke-AvmTestUpgrade -Path 'module' -WhatIf
            Should -Invoke Test-AvmModuleVersion -Exactly 1
            Should -Invoke Invoke-AvmTerraformTestUpgrade -Exactly 1
        }
    }
}
