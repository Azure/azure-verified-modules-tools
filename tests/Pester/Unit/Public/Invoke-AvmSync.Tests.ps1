#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $script:moduleRoot = Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'Avm.Authoring')
    Import-Module (Join-Path $script:moduleRoot 'Avm.Authoring.psd1') -Force
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-AvmSync' {
    It 'is wired into the verb registry as "avm sync"' {
        $reg = InModuleScope 'Avm.Authoring' { Get-AvmVerbRegistry }
        $entry = $reg | Where-Object { $_.Path.Count -eq 1 -and $_.Path[0] -eq 'sync' }
        $entry        | Should -Not -BeNullOrEmpty
        $entry.Cmdlet | Should -Be 'Invoke-AvmSync'
    }

    It 'accepts every managed-files sync option the engine exposes' {
        # Derived from the engine rather than hardcoded, so a new engine option
        # cannot be added without also surfacing it on the CLI.
        $engineOptions = InModuleScope 'Avm.Authoring' {
            (Get-Command Sync-AvmManagedFile).Parameters.Values |
                Where-Object { $_.ParameterType -eq [string] } |
                    Select-Object -ExpandProperty Name
        }

        $engineOptions | Should -Not -BeNullOrEmpty

        $command = Get-Command Invoke-AvmSync -Module Avm.Authoring
        foreach ($parameterName in $engineOptions) {
            $command.Parameters.ContainsKey($parameterName) | Should -BeTrue -Because "Invoke-AvmSync should forward -$parameterName"
            $command.Parameters[$parameterName].ParameterType | Should -Be ([string])
        }
    }

    It 'forwards the managed-files source options to the engine' {
        $dir = Join-Path $TestDrive ("fgc-sync-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null

        InModuleScope 'Avm.Authoring' -Parameters @{ D = $dir } {
            param($D)
            $ctx = [pscustomobject]@{
                Kind = 'terraform-module-repo'; Root = $D; Ecosystem = 'terraform'; Source = 'path-heuristic'
            }
            Mock Get-AvmModuleContextInternal { $ctx }
            Mock Sync-AvmManagedFile {
                [pscustomobject]@{ Engine = 'terraform'; Tool = 'managed-files'; Status = 'pass'; FilesProcessed = 0; Issues = @() }
            }
            Invoke-AvmSync -Path $D `
                -ManagedFilesPath 'custom/terraform' `
                -ManagedFilesLocalPath 'D:\gov\terraform' | Out-Null

            Should -Invoke Sync-AvmManagedFile -Exactly 1 -ParameterFilter {
                $ManagedFilesPath -eq 'custom/terraform' -and
                $ManagedFilesLocalPath -eq 'D:\gov\terraform'
            }
        }
    }

    It 'dispatches a terraform context to Sync-AvmManagedFile' {
        $dir = Join-Path $TestDrive ("tf-sync-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ D = $dir } {
            param($D)
            $ctx = [pscustomobject]@{
                Kind = 'terraform-module-repo'; Root = $D; Ecosystem = 'terraform'; Source = 'path-heuristic'
            }
            Mock Get-AvmModuleContextInternal { $ctx }
            Mock Sync-AvmManagedFile {
                [pscustomobject]@{ Engine = 'terraform'; Tool = 'managed-files'; Status = 'pass'; FilesProcessed = 1; Issues = @() }
            }
            Invoke-AvmSync -Path $D
        }
        $result.Engine | Should -Be 'terraform'
        $result.Status | Should -Be 'pass'

        InModuleScope 'Avm.Authoring' {
            Should -Invoke Sync-AvmManagedFile -Exactly 1
        }
    }

    It 'forwards -AllowPathFallback to the engine' {
        $dir = Join-Path $TestDrive ("apf-sync-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null

        InModuleScope 'Avm.Authoring' -Parameters @{ D = $dir } {
            param($D)
            $ctx = [pscustomobject]@{
                Kind = 'terraform-module-repo'; Root = $D; Ecosystem = 'terraform'; Source = 'path-heuristic'
            }
            Mock Get-AvmModuleContextInternal { $ctx }
            Mock Sync-AvmManagedFile {
                [pscustomobject]@{ Engine = 'terraform'; Tool = 'managed-files'; Status = 'pass'; FilesProcessed = 0; Issues = @() }
            }
            Invoke-AvmSync -Path $D -AllowPathFallback | Out-Null

            Should -Invoke Sync-AvmManagedFile -Exactly 1 -ParameterFilter { $AllowPathFallback.IsPresent }
        }
    }

    It 'forwards -CheckDrift to the engine' {
        $dir = Join-Path $TestDrive ("drift-sync-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null

        InModuleScope 'Avm.Authoring' -Parameters @{ D = $dir } {
            param($D)
            $ctx = [pscustomobject]@{
                Kind = 'terraform-module-repo'; Root = $D; Ecosystem = 'terraform'; Source = 'path-heuristic'
            }
            Mock Get-AvmModuleContextInternal { $ctx }
            Mock Sync-AvmManagedFile {
                [pscustomobject]@{ Engine = 'terraform'; Tool = 'managed-files'; Status = 'pass'; FilesProcessed = 0; Issues = @() }
            }
            Invoke-AvmSync -Path $D -CheckDrift | Out-Null

            Should -Invoke Sync-AvmManagedFile -Exactly 1 -ParameterFilter { $CheckDrift.IsPresent }
        }
    }

    It 'rejects <Kind> sync before calling the managed-file engine' -ForEach @(
        @{ Kind = 'terraform-monorepo' }
        @{ Kind = 'terraform-monorepo-module' }
    ) {
        InModuleScope 'Avm.Authoring' -Parameters @{ D = $TestDrive; ContextKind = $Kind } {
            param($D, $ContextKind)
            Mock Get-AvmModuleContextInternal {
                [pscustomobject]@{
                    Kind = $ContextKind; Root = $D; Ecosystem = 'terraform'
                }
            }
            Mock Sync-AvmManagedFile { throw 'should not be called' }

            { Invoke-AvmSync -Path $D } |
                Should -Throw '*do not use legacy managed files*'
            Should -Invoke Sync-AvmManagedFile -Exactly 0
        }
    }

    It 'rejects a bicep context with AvmNotSupportedException' {
        $dir = Join-Path $TestDrive ("bicep-sync-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null

        $err = $null
        try {
            InModuleScope 'Avm.Authoring' -Parameters @{ D = $dir } {
                param($D)
                $ctx = [pscustomobject]@{
                    Kind = 'bicep-module'; Root = $D; Ecosystem = 'bicep'; Source = 'path-heuristic'
                }
                Mock Get-AvmModuleContextInternal { $ctx }
                Mock Sync-AvmManagedFile { throw 'should not be called' }
                Invoke-AvmSync -Path $D
            }
        }
        catch {
            $err = $_.Exception
        }
        $err                | Should -Not -BeNullOrEmpty
        $err.GetType().Name | Should -Be 'AvmNotSupportedException'
        $err.GetType().BaseType.Name | Should -Be 'AvmConfigurationException'

        InModuleScope 'Avm.Authoring' {
            Should -Invoke Sync-AvmManagedFile -Times 0 -Exactly
        }
    }

    It 'forwards -Ecosystem to Get-AvmModuleContextInternal' {
        $dir = Join-Path $TestDrive ("eco-fwd-sync-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        InModuleScope 'Avm.Authoring' -Parameters @{ D = $dir } {
            param($D)
            $script:eco = $null
            Mock Get-AvmModuleContextInternal {
                param($Path, $Ecosystem)
                $script:eco = $Ecosystem
                [pscustomobject]@{
                    Kind = 'terraform-module-repo'; Root = $D; Ecosystem = 'terraform'; Source = 'path-heuristic'
                }
            }
            Mock Sync-AvmManagedFile {
                [pscustomobject]@{ Engine = 'terraform'; Tool = 'managed-files'; Status = 'pass'; FilesProcessed = 0; Issues = @() }
            }
            Invoke-AvmSync -Path $D -Ecosystem 'terraform' | Out-Null
            $script:eco | Should -Be 'terraform'
        }
    }
}
