#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $script:moduleRoot = Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..' '..' 'src' 'Avm.Authoring')
    Import-Module (Join-Path $script:moduleRoot 'Avm.Authoring.psd1') -Force
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Wait-AvmTerraformRepositoryAccess' {
    BeforeEach {
        $script:wait = @{ Repository = 'Azure/terraform-azure-avm-res-web-site' }
    }

    It 'returns immediately when the caller is already an administrator on a <Visibility> repository' -TestCases @(
        @{ Visibility = 'public' }
        @{ Visibility = 'private' }
        @{ Visibility = 'internal' }
    ) {
        param($Visibility)
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ Wait = $script:wait; Visibility = $Visibility } {
            param($Wait, $Visibility)
            Mock Invoke-AvmGitHubApi { @{ visibility = $Visibility; permissions = @{ admin = $true } } }
            Mock Read-Host { throw 'No prompt expected.' }
            Wait-AvmTerraformRepositoryAccess @Wait
        }
        $result['visibility'] | Should -Be $Visibility
    }

    It 'writes elevation guidance and returns nothing when it cannot prompt' {
        $captured = InModuleScope 'Avm.Authoring' -Parameters @{ Wait = $script:wait } {
            param($Wait)
            $script:logLines = [System.Collections.Generic.List[string]]::new()
            Mock Invoke-AvmGitHubApi { @{ visibility = 'private'; permissions = @{ admin = $false } } }
            Mock Test-AvmInteractiveHost { $false }
            Mock Read-Host { throw 'No prompt expected.' }
            Mock Write-AvmLog { $script:logLines.Add($Message) }
            $result = Wait-AvmTerraformRepositoryAccess @Wait
            [pscustomobject]@{ Result = $result; Lines = $script:logLines.ToArray() }
        }

        $captured.Result | Should -BeNullOrEmpty
        $captured.Lines | Should -Contain (
            "  Open https://repos.opensource.microsoft.com/orgs/Azure/repos/terraform-azure-avm-res-web-site and use the repository's shared JIT v2 rule to elevate to Administrator.")
        ($captured.Lines -join "`n") | Should -Not -Match 'Complete Setup|Classification:|Create tie'
    }

    It 're-checks GitHub after each confirmation until elevation on a <Visibility> repository is complete' -TestCases @(
        @{ Visibility = 'public' }
        @{ Visibility = 'private' }
        @{ Visibility = 'internal' }
    ) {
        param($Visibility)
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ Wait = $script:wait; Visibility = $Visibility } {
            param($Wait, $Visibility)
            $script:checks = 0
            $script:answers = [System.Collections.Generic.Queue[string]]::new([string[]]@('maybe', 'yes', 'y'))
            Mock Invoke-AvmGitHubApi {
                $script:checks++
                @{ visibility = $Visibility; permissions = @{ admin = ($script:checks -ge 3) } }
            }
            Mock Test-AvmInteractiveHost { $true }
            Mock Read-Host { $script:answers.Dequeue() }
            Mock Write-AvmLog {}
            Wait-AvmTerraformRepositoryAccess @Wait
            Should -Invoke Read-Host -Exactly 3
            Should -Invoke Invoke-AvmGitHubApi -Exactly 3
            Should -Invoke Write-AvmLog -Exactly 1 -ParameterFilter { $Level -eq 'Warning' -and $Message -like '*administrator access*' }
        }
        $result['permissions']['admin'] | Should -BeTrue
        $result['visibility'] | Should -Be $Visibility
    }

    It 'stops when the operator answers no' {
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ Wait = $script:wait } {
            param($Wait)
            Mock Invoke-AvmGitHubApi { @{ visibility = 'public'; permissions = @{ admin = $false } } }
            Mock Test-AvmInteractiveHost { $true }
            Mock Read-Host { 'no' }
            Mock Write-AvmLog {}
            Wait-AvmTerraformRepositoryAccess @Wait
        }
        $result | Should -BeNullOrEmpty
    }

    It 'does not accept administrator access after the repository becomes inaccessible' {
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ Wait = $script:wait } {
            param($Wait)
            Mock Invoke-AvmGitHubApi { $null }
            Mock Test-AvmInteractiveHost { $false }
            Mock Read-Host { throw 'No prompt expected.' }
            Mock Write-AvmLog {}
            Wait-AvmTerraformRepositoryAccess @Wait
        }
        $result | Should -BeNullOrEmpty
    }
}
