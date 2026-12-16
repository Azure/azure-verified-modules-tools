#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $script:repoRoot = (Resolve-Path (
        Join-Path $PSScriptRoot '..' '..' '..' '..'
    )).Path
    $script:scriptPath = Join-Path $script:repoRoot (
        'repository-management/terraform-monorepo-migration/Copy-AvmLegacyTagsAndReleases.ps1'
    )
    . $script:scriptPath -LegacyRepo 'Azure/terraform-azurerm-avm-utl-network-ip-addresses' `
        -ModulePath 'tf/utl/network-ip-addresses' `
        -TagMap ([ordered]@{})
}

Describe 'Legacy Terraform tag and release body copy' {
    It 'preserves multiline release notes and changes only the Full Changelog link' {
        $legacyBody = @(
            '## 0.1.0'
            ''
            'Added network support.'
            '**Full Changelog**: https://github.com/Azure/terraform-azurerm-avm-utl-network-ip-addresses/compare/v0.0.1...v0.1.0'
            'Keep this line.'
        ) -join "`n"

        $expected = ConvertTo-AvmMigrationReleaseBody `
            -LegacyBody $legacyBody `
            -ModulePath 'tf/utl/network-ip-addresses' `
            -Version '0.1.0' `
            -PreviousVersion $null

        $expected | Should -Match '## 0\.1\.0'
        ([regex]::Split($expected, "`n")).Count | Should -Be ([regex]::Split($legacyBody, "`n")).Count
        $expected | Should -Match 'Added network support\.'
        $expected | Should -Match 'Keep this line\.'
        $expectedLines = [regex]::Split($expected, "`n")
        $expectedLines | Should -Contain '**Full Changelog**: https://github.com/Azure/avm/commits/tf/utl/network-ip-addresses/0.1.0'
        $expected | Should -Not -Match 'terraform-azurerm-avm-utl-network-ip-addresses/compare'
    }
}
