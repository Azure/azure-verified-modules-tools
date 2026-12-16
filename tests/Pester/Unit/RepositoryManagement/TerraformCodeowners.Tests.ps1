BeforeAll {
    $script:repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    $script:syncRoot = Join-Path $script:repoRoot 'repository-management' 'repository-sync'
    . (Join-Path $script:syncRoot 'scripts' 'lib' 'TerraformCodeowners.ps1')
    . (Join-Path $script:syncRoot 'scripts' 'lib' 'RepositoryConfig.ps1')
    $script:template = Get-Content -LiteralPath (Join-Path $script:syncRoot 'CODEOWNERS.template') -Raw
    $script:header = @(
        '# This file is managed by azure-verified-modules-tools. Do not edit manually.'
        '# Template: https://github.com/Azure/azure-verified-modules-tools/blob/main/repository-management/repository-sync/CODEOWNERS.template'
    ) -join "`n"
    $script:metadataRule = 'metadata.json @Azure/azure-verified-modules-engineering-owners @Azure/azure-verified-modules-module-owners'
}

Describe 'Terraform CODEOWNERS rendering' {
    It 'renders only administrative protection before mandatory metadata protection for <Scenario>' -ForEach @(
        @{ Scenario = 'protection team'; ProtectionTeams = @('engineering-owners'); Rules = @('.github/CODEOWNERS @Azure/engineering-owners') }
        @{ Scenario = 'explicitly empty teams'; ProtectionTeams = @(); Rules = @() }
        @{ Scenario = 'multiple and duplicate teams'; ProtectionTeams = @('three', 'four', 'three'); Rules = @('.github/CODEOWNERS @Azure/three @Azure/four') }
    ) {
        $content = ConvertTo-TerraformCodeowners -Organization Azure `
            -DefaultTeams @() -FileProtectionTeams $ProtectionTeams -Template $script:template
        $expected = $script:header + "`n`n" + ($Rules -join "`n") + "`n`n$script:metadataRule`n"
        $content | Should -BeExactly $expected
        $content | Should -Not -Match '__AVM_CODEOWNERS_RULES__'
        $content | Should -Not -Match ('avm-terraform-' + 'governance')
    }

    It 'qualifies configured teams with the target organization while retaining fixed metadata ownership' {
        $content = ConvertTo-TerraformCodeowners -Organization Contoso `
            -DefaultTeams @() -FileProtectionTeams @('security-reviewers') -Template $script:template
        $content | Should -BeExactly ($script:header + "`n`n.github/CODEOWNERS @Contoso/security-reviewers`n`n$script:metadataRule`n")
    }

    It 'preserves the legacy wildcard CODEOWNERS rule until the migration group cuts over' {
        $content = ConvertTo-TerraformCodeowners -Organization Azure `
            -DefaultTeams @('module-reviewers') `
            -FileProtectionTeams @('security-reviewers') -Template $script:template
        $content | Should -Match '(?m)^\* @Azure/module-reviewers$'
    }

    It 'rejects invalid file-protection team slugs' {
        { ConvertTo-TerraformCodeowners -Organization Azure `
            -DefaultTeams @() -FileProtectionTeams @('team other-team') -Template $script:template } |
            Should -Throw '*team slug*'
    }

    It 'rejects empty team entries at parameter binding' {
        { ConvertTo-TerraformCodeowners -Organization Azure `
            -DefaultTeams @() -FileProtectionTeams @('') -Template $script:template } |
            Should -Throw '*empty string*'
    }

    It 'rejects an invalid organization instead of emitting an owner token' {
        { ConvertTo-TerraformCodeowners -Organization 'Azure/team' `
            -DefaultTeams @() -FileProtectionTeams @() -Template $script:template } | Should -Throw
    }

    It 'rejects a malformed template with <Mutation>' -ForEach @(
        @{ Mutation = 'missing placeholder' }
        @{ Mutation = 'duplicate placeholder' }
        @{ Mutation = 'inline placeholder' }
        @{ Mutation = 'CRLF endings' }
        @{ Mutation = 'no final newline' }
        @{ Mutation = 'a BOM' }
    ) {
        $template = switch ($Mutation) {
            'missing placeholder' { $script:template.Replace('__AVM_CODEOWNERS_RULES__', '') }
            'duplicate placeholder' { $script:template + "__AVM_CODEOWNERS_RULES__`n" }
            'inline placeholder' { $script:template.Replace('__AVM_CODEOWNERS_RULES__', 'prefix __AVM_CODEOWNERS_RULES__') }
            'CRLF endings' { $script:template.Replace("`n", "`r`n") }
            'no final newline' { $script:template.TrimEnd("`n") }
            'a BOM' { ([string][char]0xFEFF) + $script:template }
        }
        { ConvertTo-TerraformCodeowners -Organization Azure `
            -DefaultTeams @() -FileProtectionTeams @('reviewers') -Template $template } |
            Should -Throw '*template*'
    }
}

Describe 'Repository-specific Terraform ownership configuration' {
    It 'combines only administrative protection teams without module-owner entries' {
        $config = [pscustomobject]@{
            repositoryGroups = @(
                [pscustomobject]@{
                    name = 'default'; repositories = @('*')
                    codeOwnersFileProtectionTeams = @('engineering-owners')
                }
                [pscustomobject]@{
                    name = 'product'; repositories = @('module-a', 'module-b')
                    codeOwnersFileProtectionTeams = @('product-admins')
                }
                [pscustomobject]@{
                    name = 'specific'; repositories = @('module-a')
                    codeOwnersFileProtectionTeams = @('engineering-owners', 'module-admins')
                }
                [pscustomobject]@{
                    name = 'unrelated'; repositories = @('module-c')
                    codeOwnersFileProtectionTeams = @('unrelated-admins')
                }
            )
        }
        $settings = Resolve-RepositorySettings -repositoryConfig $config -repoId 'module-a'
        $content = ConvertTo-TerraformCodeowners -Organization Contoso `
            -DefaultTeams @() -FileProtectionTeams $settings.CodeOwnersFileProtectionTeams `
            -Template $script:template
        $content | Should -BeExactly ($script:header + @"


.github/CODEOWNERS @Contoso/engineering-owners @Contoso/product-admins @Contoso/module-admins

$script:metadataRule

"@)
    }

    It 'applies synthetic default and file-protection team configuration' {
        $config = [pscustomobject]@{
            repositoryGroups = @(
                [pscustomobject]@{
                    name = 'default'
                    repositories = @('*')
                    codeOwnersTeams = @('azure-verified-modules-engineering-owners')
                    codeOwnersFileProtectionTeams = @('azure-verified-modules-engineering-owners')
                }
            )
        }
        $settings = Resolve-RepositorySettings -repositoryConfig $config -repoId 'synthetic-module'
        $content = ConvertTo-TerraformCodeowners -Organization Azure `
            -DefaultTeams $settings.CodeOwnersDefaultTeams `
            -FileProtectionTeams $settings.CodeOwnersFileProtectionTeams `
            -Template $script:template
        $content | Should -Match '(?m)^\.github/CODEOWNERS @Azure/azure-verified-modules-engineering-owners$'
        $content.TrimEnd("`n").Split("`n")[-1] | Should -BeExactly $script:metadataRule
        ($content -cmatch '(?m)^\* @Azure/azure-verified-modules-engineering-owners$') |
            Should -BeTrue
    }

    It 'keeps ownership inputs out of the retired Terraform file-management path' {
        $files = Get-ChildItem -LiteralPath (Join-Path $script:syncRoot 'terraform') -Recurse -File -Filter '*.tf'
        @($files | Select-String -Pattern 'codeowners_(default|file_protection)_teams') | Should -BeNullOrEmpty
        $retiredState = Get-Content -LiteralPath (Join-Path $script:syncRoot 'terraform' 'modules' 'github' 'github.repository.removed_managed_files.tf') -Raw
        $retiredState | Should -Match '(?s)from = github_repository_file\.codeowners.*?destroy = false'
    }
}
