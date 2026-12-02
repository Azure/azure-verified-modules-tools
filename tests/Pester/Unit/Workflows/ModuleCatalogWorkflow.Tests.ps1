#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

Describe 'Module catalog source cutover workflow' {
    BeforeAll {
        $root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
        $script:workflow = Get-Content -LiteralPath (
            Join-Path $root '.github' 'workflows' 'module-metadata-sync.yml'
        ) -Raw
        $script:snapshot = Get-Content -LiteralPath (
            Join-Path $root 'repository-management' 'module-catalog' 'scripts' 'Get-ModuleCatalogSnapshot.ps1'
        ) -Raw
    }

    It 'checks out Azure/avm only as source data and passes the monorepo root explicitly' {
        $script:workflow | Should -Match 'repository: Azure/avm'
        $script:workflow | Should -Match 'path: input-terraform-monorepo'
        $script:workflow | Should -Match 'TerraformMonorepoRoot.*input-terraform-monorepo'
        $script:snapshot | Should -Match "mode -ceq 'publishing-only'"
        $script:snapshot | Should -Match 'Copy-AvmCatalogTerraformMonorepoSource'
    }

    It 'retains standalone Terraform repositories before cutover' {
        $script:snapshot | Should -Match 'Where-Object \{ \$_ -cnotin \$cutoverIds \}'
        $script:snapshot | Should -Match 'Save-AvmCatalogTerraformSourceSet'
    }
}
