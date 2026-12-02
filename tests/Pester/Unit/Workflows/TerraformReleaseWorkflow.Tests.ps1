Describe 'Terraform release reusable workflows' {
    BeforeAll {
        $root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
        $script:root = $root
        $script:release = Get-Content -LiteralPath (
            Join-Path $root '.github' 'workflows' 'terraform-release.yml'
        ) -Raw
        $script:runtime = Get-Content -LiteralPath (
            Join-Path $root '.github' 'workflows' 'terraform-module-runtime-release.yml'
        ) -Raw
        $module = Import-Module (Join-Path $root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -PassThru
        $null = & $module { Import-AvmPowerShellModule -Name powershell-yaml -Global }
        $script:releaseDefinition = ConvertFrom-Yaml $script:release
        $script:runtimeDefinition = ConvertFrom-Yaml $script:runtime
    }

    It 'restricts release planning and tag creation to Azure/avm main' {
        $script:release | Should -Match "github\.repository == 'Azure/avm'"
        $script:release | Should -Match "context\.repo\.repo !== 'avm'"
        $script:runtime | Should -Match "github\.repository == 'Azure/avm'"
        $script:runtime | Should -Match "github\.ref == 'refs/heads/main'"
    }

    It 'uses final plan revalidation before tag-only creation without a release environment' {
        $script:release | Should -Match 'Initialize-AvmTerraformReleaseMatrix'
        $script:release | Should -Match 'trusted onboarding record'
        $script:release | Should -Match '-OnboardingModule \$onboarding'
        $script:release | Should -Match "\.migration\.mode -ceq 'publishing-only'"
        $script:runtime | Should -Not -Match '(?m)^\s+environment:'
        $script:runtime | Should -Not -Match 'release-protection|required-reviewer|sole reviewer|can_admins_bypass'
        $script:runtime | Should -Not -Match 'actions: read'
        $script:runtime | Should -Match '(?s)Set-AvmTerraformReleaseTags .*?-WhatIf'
        $script:runtime | Should -Match '(?s)Set-AvmTerraformReleaseTags .*?-Confirm:\$false'
        $script:runtime | Should -Match 'concurrency:\r?\n\s+group: avm-publish-\$\{\{ inputs\.moduleId \}\}'
        $script:runtime | Should -Match 'trusted onboarding record'
        $script:runtime | Should -Match '-OnboardingModule \$onboarding'
        $script:runtime | Should -Match "\.migration\.mode -ceq 'publishing-only'"
    }

    It 'does not export, publish, or invoke repository sync' {
        $combined = $script:release + $script:runtime
        $combined | Should -Not -Match 'Invoke-RepositorySync|terraform-(?:publish|publish)|gh release|Registry'
        $combined | Should -Not -Match 'Invoke-AvmTest|avm .*?test|terraform test'
    }

    It 'creates a module matrix and accounts for every selected request' {
        $script:release | Should -Match 'fail-fast: false'
        $script:release | Should -Match 'matrix: \$\{\{ fromJSON\(needs\.initialize\.outputs\.moduleMatrix\) \}\}'
        $script:release | Should -Match 'moduleMatrix'
        $script:release | Should -Match 'hasModules'
        $script:release | Should -Match '"hasModules=\$hasModules"'
        $script:release | Should -Match 'actions: read'
    }

    It 'keeps release and approval inline PowerShell parseable' {
        $initialize = $script:releaseDefinition.jobs.initialize.steps[-1].run
        $releaseSteps = @($script:runtimeDefinition.jobs.release.steps |
                Where-Object { $_.PSObject.Properties['run'] } |
                ForEach-Object { $_.run })
        { [scriptblock]::Create([string]$initialize) } | Should -Not -Throw
        foreach ($body in $releaseSteps) {
            { [scriptblock]::Create([string]$body) } | Should -Not -Throw
        }
    }

}
