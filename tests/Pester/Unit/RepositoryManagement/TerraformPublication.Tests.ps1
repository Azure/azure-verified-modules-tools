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

    It 'identifies historical tags only from a reobserved destination mapping' {
        Test-AvmTerraformHistoricalPublication -ScannedTags @() `
            -ObservedTags @('v1.2.3') | Should -BeFalse
        Test-AvmTerraformHistoricalPublication -ScannedTags @('v1.2.3') `
            -ObservedTags @('v1.2.3', '1.2.3') | Should -BeTrue
        {
            Test-AvmTerraformHistoricalPublication -ScannedTags @('v1.2.3') `
                -ObservedTags @()
        } | Should -Throw '*disappeared*'
    }

    It 'skips historical source validation and export before checking new publication work' {
        $workflow = Get-Content -LiteralPath (
            Join-Path $script:root '.github' 'workflows' 'terraform-publish.yml') -Raw
        $historical = $workflow.IndexOf(
            'Test-AvmTerraformHistoricalPublication', [StringComparison]::Ordinal)
        $sourceRelease = $workflow.IndexOf(
            '$sourceReleaseJson =', [StringComparison]::Ordinal)
        $export = $workflow.IndexOf(
            'Export-AvmTerraformModule', [StringComparison]::Ordinal)

        $historical | Should -BeGreaterThan -1
        $historical | Should -BeLessThan $sourceRelease
        $historical | Should -BeLessThan $export
    }

}
