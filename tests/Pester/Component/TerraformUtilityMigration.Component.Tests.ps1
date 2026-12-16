#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..' '..' '..' 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force
}
AfterAll { Remove-Module Avm.Authoring -Force }
Describe 'Terraform utility migration timeout guards' -Tag Component {
    BeforeEach {
        InModuleScope Avm.Authoring -Parameters @{ Root = "$TestDrive" } {
            param($Root)
            $script:utilityRoot = $Root
            $script:utilityOptions = [pscustomobject]@{
                ToolPath = 'mapotf'; TerraformPath = 'terraform'; EnvVars = @{}
                InspectionRoot = Join-Path $Root 'inspection'
                ProfileDirs    = @{ 'utility-module' = 'utility-profile' }
            }
            $null = New-Item -ItemType Directory -Path $script:utilityRoot -Force
        }
    }

    It 'short-circuits utility inspection when utility-module debug times out' {
        InModuleScope Avm.Authoring {
            Mock Invoke-AvmProcess {
                throw [System.TimeoutException]::new('utility inspection timed out')
            }
            Mock Write-AvmLog
            $inspection = Get-AvmTerraformUtilityInspection -Path $script:utilityRoot -Options $script:utilityOptions -Scope root
            $inspection.calls.Count | Should -Be 0
            $inspection.migration.review.Count | Should -Be 0
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $ArgumentList[0] -ceq 'debug' -and $TimeoutSec -eq 180
            }
            Should -Invoke Write-AvmLog -Exactly 1 -ParameterFilter {
                $Level -ceq 'Warning' -and $Message -like '*utility-module inspection timed out*'
            }
        }
    }

}
