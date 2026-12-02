#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

Describe 'Terraform monorepo PR check workflow' {
    BeforeAll {
        $root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
        $script:workflow = Get-Content -LiteralPath (
            Join-Path $root '.github' 'workflows' 'terraform-pr-check.yml'
        ) -Raw
        $module = Import-Module (Join-Path $root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -PassThru
        $null = & $module { Import-AvmPowerShellModule -Name powershell-yaml -Global }
        $script:definition = ConvertFrom-Yaml $script:workflow
    }

    It 'is a thin matrix caller with one always-run aggregate gate' {
        $script:workflow | Should -Match 'uses: \./\.github/workflows/terraform-module\.yml'
        $script:workflow | Should -Match 'strategy:\s*\r?\n\s+fail-fast: false'
        $script:definition.jobs.aggregate.if | Should -BeExactly 'always()'
        $script:workflow | Should -Match 'needs: \[initialize, check\]'
        $script:workflow | Should -Match 'Module initialization failed'
    }

    It 'binds every selected module to approved SHA and cutover identity metadata' {
        $script:workflow | Should -Match 'Get-AvmTerraformMonorepoModuleIndex'
        $script:workflow | Should -Match "\.migration\.mode -cne 'legacy'"
        $script:workflow | Should -Match '\$matching\.Count -ne 1'
        $script:workflow | Should -Match 'approvedModuleSha: \$\{\{ needs\.initialize\.outputs\.targetCommit \}\}'
        $script:workflow | Should -Match 'PR_HEAD'
        $script:workflow | Should -Match 'PR_BASE'
    }

    It 'keeps initializer bodies parseable' {
        foreach ($step in @($script:definition.jobs.initialize.steps)) {
            if ($step.PSObject.Properties['run']) {
                { [scriptblock]::Create([string]$step.run) } | Should -Not -Throw
            }
        }
    }
}
