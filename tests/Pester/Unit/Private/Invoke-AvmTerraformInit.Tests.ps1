#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $script:moduleRoot = Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'Avm.Authoring')
    Import-Module (Join-Path $script:moduleRoot 'Avm.Authoring.psd1') -Force
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-AvmTerraformInit' {
    It 'locks a shared provider cache and forwards init arguments' {
        $probe = InModuleScope 'Avm.Authoring' -Parameters @{
            CachePath = Join-Path $TestDrive 'provider-cache'
        } {
            param($CachePath)

            $script:initLock = [System.IO.MemoryStream]::new()
            Mock Lock-AvmToolCache { $script:initLock }
            Mock Invoke-AvmProcess {
                [pscustomobject]@{ ExitCode = 0 }
            }

            $result = Invoke-AvmTerraformInit `
                -TerraformPath 'terraform' `
                -WorkingDirectory $TestDrive `
                -EnvVars @{ TF_PLUGIN_CACHE_DIR = $CachePath } `
                -Label 'fixture init' `
                -NoColor `
                -StreamOutput

            Should -Invoke Lock-AvmToolCache -Exactly 1 -ParameterFilter {
                $LockFile -eq (Join-Path $CachePath '.avm-terraform.lock') -and
                $TimeoutSec -eq 600
            }
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $FilePath -eq 'terraform' -and
                $WorkingDirectory -eq $TestDrive -and
                $Label -eq 'fixture init' -and
                $StreamOutput -and
                ($ArgumentList -join ' ') -eq 'init -upgrade -input=false -no-color'
            }

            [pscustomobject]@{
                ExitCode = $result.ExitCode
                Disposed = -not $script:initLock.CanRead
            }
        }

        $probe.ExitCode | Should -Be 0
        $probe.Disposed | Should -BeTrue
    }

    It 'releases the cache lock when terraform init fails' {
        $disposed = InModuleScope 'Avm.Authoring' -Parameters @{
            CachePath = Join-Path $TestDrive 'provider-cache'
        } {
            param($CachePath)

            $script:initLock = [System.IO.MemoryStream]::new()
            Mock Lock-AvmToolCache { $script:initLock }
            Mock Invoke-AvmProcess {
                throw [System.InvalidOperationException]::new('init failed')
            }

            {
                Invoke-AvmTerraformInit `
                    -TerraformPath 'terraform' `
                    -WorkingDirectory $TestDrive `
                    -EnvVars @{ TF_PLUGIN_CACHE_DIR = $CachePath }
            } | Should -Throw -ExceptionType ([System.InvalidOperationException])

            -not $script:initLock.CanRead
        }

        $disposed | Should -BeTrue
    }

    It 'supports backend-disabled initialization with caller-owned exit handling' {
        InModuleScope 'Avm.Authoring' {
            Mock Lock-AvmTerraformPluginCache {}
            Mock Invoke-AvmProcess {
                [pscustomobject]@{ ExitCode = 0 }
            }

            $null = Invoke-AvmTerraformInit `
                -TerraformPath 'terraform' `
                -WorkingDirectory $TestDrive `
                -EnvVars @{ TF_PLUGIN_CACHE_DIR = $null } `
                -BackendFalse `
                -NoColor `
                -IgnoreExitCode

            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $ArgumentList -contains '-backend=false' -and
                $ArgumentList -contains '-no-color' -and
                [bool]$IgnoreExitCode
            }
        }
    }

    It 'preserves compatible dependency selections without requesting upgrades' {
        InModuleScope 'Avm.Authoring' {
            Mock Lock-AvmTerraformPluginCache {}
            Mock Invoke-AvmProcess {
                [pscustomobject]@{ ExitCode = 0 }
            }

            $null = Invoke-AvmTerraformInit `
                -TerraformPath 'terraform' `
                -WorkingDirectory $TestDrive `
                -EnvVars @{ TF_PLUGIN_CACHE_DIR = $null } `
                -PreserveDependencySelections

            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $ArgumentList -notcontains '-lockfile=readonly' -and
                $ArgumentList -notcontains '-upgrade'
            }
        }
    }

    It 'uses an AVM-managed provider cache when none is configured' {
        InModuleScope 'Avm.Authoring' -Parameters @{
            CacheRoot = Join-Path $TestDrive 'avm-cache'
        } {
            param($CacheRoot)

            Mock Get-AvmFolder { $CacheRoot }
            Mock New-Item {}
            Mock Lock-AvmTerraformPluginCache {}
            Mock Invoke-AvmProcess {
                [pscustomobject]@{ ExitCode = 0 }
            }

            $null = Invoke-AvmTerraformInit `
                -TerraformPath 'terraform' `
                -WorkingDirectory $TestDrive

            $expected = Join-Path $CacheRoot 'terraform-plugin-cache'
            Should -Invoke New-Item -Exactly 1 -ParameterFilter {
                $Path -eq $expected -and $ItemType -eq 'Directory' -and $Force
            }
            Should -Invoke Lock-AvmTerraformPluginCache -Exactly 1 -ParameterFilter {
                $EnvVars.TF_PLUGIN_CACHE_DIR -eq $expected
            }
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $EnvVars.TF_PLUGIN_CACHE_DIR -eq $expected
            }
        }
    }

    It 'does not lock when the effective provider cache is disabled' {
        InModuleScope 'Avm.Authoring' {
            Mock Lock-AvmToolCache { throw 'unexpected lock' }
            Mock Invoke-AvmProcess {
                [pscustomobject]@{ ExitCode = 0 }
            }

            $null = Invoke-AvmTerraformInit `
                -TerraformPath 'terraform' `
                -WorkingDirectory $TestDrive `
                -EnvVars @{ TF_PLUGIN_CACHE_DIR = $null }

            Should -Invoke Lock-AvmToolCache -Exactly 0
            Should -Invoke Invoke-AvmProcess -Exactly 1
        }
    }

    It 'forwards an explicit timeout to process execution' {
        InModuleScope 'Avm.Authoring' {
            Mock Lock-AvmTerraformPluginCache {}
            Mock Invoke-AvmProcess {
                [pscustomobject]@{ ExitCode = 0 }
            }

            $null = Invoke-AvmTerraformInit `
                -TerraformPath 'terraform' `
                -WorkingDirectory $TestDrive `
                -EnvVars @{ TF_PLUGIN_CACHE_DIR = $null } `
                -TimeoutSec 300

            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $TimeoutSec -eq 300
            }
        }
    }
}
