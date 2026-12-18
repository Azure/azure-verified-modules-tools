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

    It 'preserves CRLF line count and rewrites only the Full Changelog line' {
        $legacyBody = "## 0.1.1`r`n`r`nAdded support.`r`n**Full Changelog**: https://github.com/Azure/terraform-azurerm-avm-utl-network-ip-addresses/compare/v0.1.0...v0.1.1"

        $expected = ConvertTo-AvmMigrationReleaseBody `
            -LegacyBody $legacyBody `
            -ModulePath 'tf/utl/network-ip-addresses' `
            -Version '0.1.1' `
            -PreviousVersion '0.1.0'

        ([regex]::Split($expected, "`n")).Count |
            Should -Be ([regex]::Split($legacyBody.Replace("`r`n", "`n").Replace("`r", "`n"), "`n")).Count
        ([regex]::Split($expected, "`n")) | Should -Contain (
            '**Full Changelog**: https://github.com/Azure/avm/compare/tf/utl/network-ip-addresses/0.1.0...tf/utl/network-ip-addresses/0.1.1'
        )
    }

    It 'uses the first-version commits link when there is no previous version' {
        $legacyBody = "## 0.1.0`n**Full Changelog**: https://github.com/Azure/old/compare/v0.0.1...v0.1.0"

        $expected = ConvertTo-AvmMigrationReleaseBody `
            -LegacyBody $legacyBody `
            -ModulePath 'tf/utl/network-ip-addresses' `
            -Version '0.1.0' `
            -PreviousVersion $null

        $expected | Should -Be (
            "## 0.1.0`n**Full Changelog**: https://github.com/Azure/avm/commits/tf/utl/network-ip-addresses/0.1.0"
        )
    }

    It 'copies an empty legacy body unchanged and flags it in the existing workflow' {
        ConvertTo-AvmMigrationReleaseBody `
            -LegacyBody '' `
            -ModulePath 'tf/utl/network-ip-addresses' `
            -Version '0.2.1' `
            -PreviousVersion '0.2.0' |
            Should -Be ''
    }

    It 'copies a nonempty body without a Full Changelog line unchanged' {
        $legacyBody = "## 0.2.3`n`nNo changelog link."

        ConvertTo-AvmMigrationReleaseBody `
            -LegacyBody $legacyBody `
            -ModulePath 'tf/utl/network-ip-addresses' `
            -Version '0.2.3' `
            -PreviousVersion '0.2.2' |
            Should -BeExactly $legacyBody
    }

    It 'reads a multiline release body as one JSON string' {
        Mock Invoke-MigrationProcess {
            [pscustomobject]@{
                ExitCode = 0
                StdOut = '{"body":"first line\n\nthird line"}'
                StdErr = ''
            }
        }

        Get-MigrationReleaseBody -Repo 'Azure/terraform-example' -Tag 'v0.1.0' |
            Should -BeExactly "first line`n`nthird line"
    }

    It 'sorts TagMap entries by semantic version regardless of hashtable order' {
        $tagMap = @{
            'v0.2.0' = '89ae242d7b6f56e46eb107f67f88a3f52540d7cb'
            '0.1.0' = 'f04a1e8bd0337ff7828ed6939c69bba50929cc6c'
            'v0.1.1' = 'ed1eb5d694e54217e6baffdcd334d62fa7b642be'
        }

        @((Resolve-MigrationTagEntries -TagMap $tagMap).Key) |
            Should -Be @('0.1.0', 'v0.1.1', 'v0.2.0')
    }

    It 'rejects duplicate semantic versions and short or uppercase SHAs' {
        $duplicate = @{
            '0.1.0' = 'f04a1e8bd0337ff7828ed6939c69bba50929cc6c'
            'v0.1.0' = 'ed1eb5d694e54217e6baffdcd334d62fa7b642be'
        }
        { Resolve-MigrationTagEntries -TagMap $duplicate } |
            Should -Throw '*duplicate version*'

        $shortSha = @{ 'v0.1.0' = 'abc123' }
        { Resolve-MigrationTagEntries -TagMap $shortSha } |
            Should -Throw '*full lowercase 40-character SHA-1*'

        $uppercaseSha = @{ 'v0.1.0' = 'F04A1E8BD0337FF7828ED6939C69BBA50929CC6C' }
        { Resolve-MigrationTagEntries -TagMap $uppercaseSha } |
            Should -Throw '*full lowercase 40-character SHA-1*'

        $newlineSha = @{ 'v0.1.0' = ("f04a1e8bd0337ff7828ed6939c69bba50929cc6c`n") }
        { Resolve-MigrationTagEntries -TagMap $newlineSha } |
            Should -Throw '*full lowercase 40-character SHA-1*'
    }

    It 'restores Latest only for tags created by this migration run' {
        $createdTags = @(
            'tf/utl/network-ip-addresses/0.1.0'
            'tf/utl/network-ip-addresses/0.1.1'
        )

        Test-MigrationLatestRestorationRequired `
            -OriginalLatest 'tf/ptn/example-repo/0.2.0' `
            -LatestAfter 'tf/utl/network-ip-addresses/0.1.1' `
            -CreatedReleaseTags $createdTags |
            Should -BeTrue

        Test-MigrationLatestRestorationRequired `
            -OriginalLatest 'tf/ptn/example-repo/0.2.0' `
            -LatestAfter 'tf/ptn/writer-release/1.0.0' `
            -CreatedReleaseTags $createdTags |
            Should -BeFalse
    }
}
