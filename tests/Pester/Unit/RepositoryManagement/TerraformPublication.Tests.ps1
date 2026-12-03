BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    . (Join-Path $script:root 'repository-management' 'repository-sync' 'scripts' 'lib' 'TerraformPublication.ps1')
}

Describe 'Terraform publication resume state' {
    It 'classifies <Expected> publication state' -ForEach @(
        @{
            Case = 'new version'
            Expected = 'pending'
            Tag = $null
            TreeMatches = $false
            ReleaseExists = $false
            DefaultBranchMatches = $false
            RegistryExists = $false
            RegistryInstall = $false
        }
        @{
            Case = 'completed historical version'
            Expected = 'historical'
            Tag = 'v1.2.3'
            TreeMatches = $true
            ReleaseExists = $true
            DefaultBranchMatches = $false
            RegistryExists = $true
            RegistryInstall = $true
        }
        @{
            Case = 'tag created but release unfinished'
            Expected = 'resumable'
            Tag = 'v1.2.3'
            TreeMatches = $true
            ReleaseExists = $false
            DefaultBranchMatches = $false
            RegistryExists = $false
            RegistryInstall = $false
        }
        @{
            Case = 'tag tree conflict'
            Expected = 'conflicting'
            Tag = 'v1.2.3'
            TreeMatches = $false
            ReleaseExists = $true
            DefaultBranchMatches = $true
            RegistryExists = $true
            RegistryInstall = $true
        }
    ) {
        $state = Get-AvmTerraformPublicationState -Tag $Tag `
            -TreeMatches $TreeMatches -ReleaseExists $ReleaseExists `
            -DefaultBranchRequired $false `
            -DefaultBranchMatches $DefaultBranchMatches `
            -RegistryVersionExists $RegistryExists `
            -RegistryInstallVerified $RegistryInstall

        $state.State | Should -BeExactly $Expected
    }

    It 'retains the latest tag when the default branch update is unfinished' {
        $state = Get-AvmTerraformPublicationState -Tag 'v1.2.3' `
            -TreeMatches $true -ReleaseExists $true `
            -DefaultBranchRequired $true -DefaultBranchMatches $false `
            -RegistryVersionExists $true -RegistryInstallVerified $true

        $state.State | Should -BeExactly 'resumable'
        $state.Reasons | Should -Contain 'default branch does not match the latest published projection'
    }

    It 'compares complete path and hash snapshots' {
        $expected = @(
            [pscustomobject]@{ Path = 'main.tf'; Sha256 = 'A' }
            [pscustomobject]@{ Path = 'README.md'; Sha256 = 'B' }
        )
        Test-AvmTerraformPublicationTree -Expected $expected -Actual $expected |
            Should -BeTrue
        Test-AvmTerraformPublicationTree -Expected $expected -Actual @(
            [pscustomobject]@{ Path = 'main.tf'; Sha256 = 'A' }
            [pscustomobject]@{ Path = 'README.md'; Sha256 = 'C' }
        ) | Should -BeFalse
    }

    It 'prefers the canonical v tag when normalized aliases share a commit' {
        $resolved = Resolve-AvmTerraformPublicationTag -Version '1.2.3' `
            -CommitByTag @{
                '1.2.3' = 'a' * 40
                'v1.2.3' = 'a' * 40
            }

        $resolved.Tag | Should -BeExactly 'v1.2.3'
        $resolved.Aliases | Should -Be @('v1.2.3', '1.2.3')
    }

    It 'rejects colliding normalized tag aliases' {
        { Resolve-AvmTerraformPublicationTag -Version '1.2.3' `
                -CommitByTag @{
                    '1.2.3' = 'a' * 40
                    'v1.2.3' = 'b' * 40
                } } | Should -Throw '*different or invalid commits*'
    }
}
