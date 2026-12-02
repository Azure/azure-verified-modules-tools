#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $script:moduleRoot = Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..' '..' 'src' 'Avm.Authoring')
    Import-Module (Join-Path $script:moduleRoot 'Avm.Authoring.psd1') -Force
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Terraform E2E recovery state' {
    It 'persists only nonsecret source identity and example data' {
        $root = Join-Path $TestDrive 'repository'
        $module = Join-Path $root 'tf' 'ptn' 'example-repo'
        New-Item -ItemType Directory -Path $module -Force | Out-Null
        $state = Join-Path $TestDrive 'recovery.json'

        InModuleScope Avm.Authoring -Parameters @{
            Root = $root; ModuleRoot = $module; State = $state
        } {
            param($Root, $ModuleRoot, $State)
            Mock Invoke-AvmProcess {
                if ($ArgumentList -contains '--show-toplevel') {
                    [pscustomobject]@{ StdOut = "$Root`n"; ExitCode = 0 }
                }
                else {
                    [pscustomobject]@{ StdOut = "$('a' * 40)`n"; ExitCode = 0 }
                }
            }
            $env:GITHUB_REPOSITORY = 'Azure/avm'
            Write-AvmTerraformE2eRecoveryState -Path $State `
                -ModuleRoot $ModuleRoot -Example defaults -Confirm:$false
            $record = Read-AvmTerraformE2eRecoveryState -Path $State
            $record.Keys | Should -Be @(
                'schemaVersion', 'repository', 'commit', 'modulePath', 'example'
            )
            $record.repository | Should -BeExactly 'Azure/avm'
            $record.commit | Should -BeExactly ('a' * 40)
            $record.modulePath | Should -BeExactly 'tf/ptn/example-repo'
            $record.example | Should -BeExactly 'defaults'
            (Get-Content -LiteralPath $State -Raw) |
                Should -Not -Match 'ARM_|TOKEN|SECRET|SUBSCRIPTION'
        }
    }

    It 'destroys only an exact recorded commit and removes completed state' {
        $root = Join-Path $TestDrive 'repository'
        $module = Join-Path $root 'tf' 'ptn' 'example-repo'
        $example = Join-Path $module 'examples' 'defaults'
        New-Item -ItemType Directory -Path $example -Force | Out-Null
        $statePath = Join-Path $TestDrive 'recovery.json'
        @{
            schemaVersion = 1
            repository = 'Azure/avm'
            commit = 'a' * 40
            modulePath = 'tf/ptn/example-repo'
            example = 'defaults'
        } | ConvertTo-Json | Set-Content -LiteralPath $statePath

        InModuleScope Avm.Authoring -Parameters @{
            Root = $root; State = $statePath
        } {
            param($Root, $State)
            $script:commands = [System.Collections.Generic.List[object]]::new()
            Mock Invoke-AvmProcess {
                if ($FilePath -ceq 'git') {
                    [pscustomobject]@{ StdOut = "$('a' * 40)`n"; ExitCode = 0 }
                }
                else {
                    $script:commands.Add($ArgumentList)
                    [pscustomobject]@{ StdOut = ''; StdErr = ''; ExitCode = 0 }
                }
            }
            Mock Get-AvmModuleContextInternal {
                [pscustomobject]@{ Root = (Join-Path $Root 'tf' 'ptn' 'example-repo'); Ecosystem = 'terraform' }
            }
            Mock ConvertFrom-AvmDotEnv { @{} }
            Mock Get-AvmTerraformAuthenticationEnvironment { @{} }
            Mock Resolve-AvmTool { [pscustomobject]@{ Path = 'terraform'; Name = 'terraform'; Version = '1.0.0' } }

            $result = Invoke-AvmTerraformE2eRecoveryInternal `
                -RepositoryRoot $Root -StatePath $State -Confirm:$false

            $result.Status | Should -BeExactly 'pass'
            $script:commands | Where-Object { $_[0] -eq 'init' } | Should -HaveCount 1
            $script:commands | Where-Object { $_[0] -eq 'destroy' } | Should -HaveCount 1
            Test-Path -LiteralPath $State -PathType Leaf | Should -BeFalse
        }
    }

    It 'retains state and refuses a different checkout commit' {
        $statePath = Join-Path $TestDrive 'recovery.json'
        @{
            schemaVersion = 1
            repository = 'Azure/avm'
            commit = 'a' * 40
            modulePath = 'tf/ptn/example-repo'
            example = 'defaults'
        } | ConvertTo-Json | Set-Content -LiteralPath $statePath

        InModuleScope Avm.Authoring -Parameters @{
            Root = $TestDrive; State = $statePath
        } {
            param($Root, $State)
            Mock Invoke-AvmProcess {
                [pscustomobject]@{ StdOut = "$('b' * 40)`n"; ExitCode = 0 }
            }
            { Invoke-AvmTerraformE2eRecoveryInternal `
                    -RepositoryRoot $Root -StatePath $State -Confirm:$false } |
                Should -Throw '*exact state commit*'
            Test-Path -LiteralPath $State -PathType Leaf | Should -BeTrue
        }
    }
}
