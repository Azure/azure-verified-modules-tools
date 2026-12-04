BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    Import-Module (Join-Path $script:root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force
    . (Join-Path $script:root 'repository-management' 'repository-sync' 'scripts' 'lib' 'TerraformPublication.ps1')
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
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

    It 'enumerates metadata-authoritative modules before requiring operational mappings' {
        $config = [pscustomobject]@{
            repositoryGroups = @(
                [pscustomobject]@{
                    name = 'existing'
                    migration = @{ moduleId = 'avm-ptn-configured' }
                }
            )
        }
        $modules = @(
            [pscustomobject]@{ ModuleId = 'avm-ptn-metadata-only' }
        )

        Resolve-AvmTerraformPublicationModuleIds -RepositoryConfig $config `
            -TerraformModule $modules -Requested All |
            Should -Be @('avm-ptn-configured', 'avm-ptn-metadata-only')
        {
            Resolve-AvmTerraformPublicationModuleIds -RepositoryConfig $config `
                -TerraformModule $modules -Requested 'avm-ptn-missing'
        } | Should -Throw '*no trusted metadata or migration mapping*'
    }

    It 'requires annotations only for new source tags' {
        {
            Assert-AvmTerraformSourcePublicationTag -SourceTag 'tf/ptn/example/1.2.3' `
                -SourceType 'commit' -TargetTags @('v1.2.3')
        } | Should -Not -Throw
        {
            Assert-AvmTerraformSourcePublicationTag -SourceTag 'tf/ptn/example/1.2.3' `
                -SourceType 'commit'
        } | Should -Throw '*annotated provenance tag*'
    }

    It 'rejects differing policy overlays and accepts identical bytes' {
        $source = Join-Path $TestDrive 'source-LICENSE'
        $targetRoot = Join-Path $TestDrive 'target'
        $exportRoot = Join-Path $TestDrive 'export'
        $null = New-Item -ItemType Directory -Path $targetRoot
        $null = New-Item -ItemType Directory -Path $exportRoot
        Set-Content -LiteralPath $source -Value 'reviewed' -NoNewline
        Set-Content -LiteralPath (Join-Path $targetRoot 'LICENSE') -Value 'reviewed' -NoNewline
        Set-Content -LiteralPath (Join-Path $exportRoot 'LICENSE') -Value 'reviewed' -NoNewline

        {
            Assert-AvmTerraformPublicationPolicyFile -SourcePath $source `
                -TargetRoot $targetRoot -TargetPath 'LICENSE' -ExportRoot $exportRoot
        } | Should -Not -Throw
        foreach ($root in @($targetRoot, $exportRoot)) {
            Set-Content -LiteralPath (Join-Path $root 'LICENSE') -Value 'module-specific' -NoNewline
            {
                Assert-AvmTerraformPublicationPolicyFile -SourcePath $source `
                    -TargetRoot $targetRoot -TargetPath 'LICENSE' -ExportRoot $exportRoot
            } | Should -Throw '*differs*'
            Set-Content -LiteralPath (Join-Path $root 'LICENSE') -Value 'reviewed' -NoNewline
        }
    }

    It 'checks module-owned policy files before the workflow copies reviewed content' {
        $workflow = Get-Content -LiteralPath (
            Join-Path $script:root '.github' 'workflows' 'terraform-publish.yml') -Raw
        $validation = $workflow.IndexOf(
            '-TargetPath ([string]$file.target) -ExportRoot $export',
            [StringComparison]::Ordinal)
        $copy = $workflow.IndexOf('Copy-Item -LiteralPath $policyPath', [StringComparison]::Ordinal)

        $validation | Should -BeGreaterThan -1
        $validation | Should -BeLessThan $copy
    }

    It 'validates an isolated publication export with Terraform init and validate' {
        Mock Get-Command {
            [pscustomobject]@{ Source = 'terraform' }
        } -ParameterFilter { $Name -ceq 'terraform' }
        Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
            [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }

        Assert-AvmTerraformPublicationExport -Root $TestDrive

        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
            ($ArgumentList -join ' ') -ceq 'init -upgrade -backend=false -input=false'
        }
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
            ($ArgumentList -join ' ') -ceq 'validate -no-color'
        }
    }

}
