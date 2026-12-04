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
        $script:initializeScript = [scriptblock]::Create(
            [string]$script:releaseDefinition.jobs.initialize.steps[-1].run)
    }

    It 'restricts manual release planning and tag creation to Azure/avm main' {
        $script:release | Should -Match "github\.repository == 'Azure/avm'"
        $script:release | Should -Match "context\.repo\.repo !== 'avm'"
        $script:release | Should -Match "context\.eventName !== 'workflow_dispatch'"
        $script:release | Should -Match 'repairTag'
        $script:release | Should -Match 'repaired tag target must be an ancestor'
        $script:runtime | Should -Match "github\.repository == 'Azure/avm'"
        $script:runtime | Should -Match "github\.ref == 'refs/heads/main'"
    }

    It 'requires an explicit compatible Authoring runtime selection' {
        $inputs = $script:releaseDefinition.on.workflow_call.inputs
        $inputs.authoringSource.required | Should -BeTrue
        $inputs.authoringSource.PSObject.Properties['default'] |
            Should -BeNullOrEmpty
        $inputs.authoringRef.required | Should -BeTrue
        $inputs.authoringRef.PSObject.Properties['default'] |
            Should -BeNullOrEmpty
    }

    It 'uses the approved plan revalidation without a separate release environment' {
        $script:release | Should -Match 'Initialize-AvmTerraformReleaseMatrix'
        $script:release | Should -Match 'proposalId'
        $script:runtime | Should -Not -Match '(?m)^\s+environment:'
        $script:runtime | Should -Not -Match 'release-protection|Verify release approval protection'
        $script:runtime | Should -Match 'actions: read'
        $script:runtime | Should -Match '(?s)Set-AvmTerraformReleaseTags .*?-WhatIf'
        $script:runtime | Should -Match '(?s)Set-AvmTerraformReleaseTags .*?-Confirm:\$false'
        $script:runtime | Should -Match 'ExpectedProposalId'
        $script:runtime | Should -Match 'Set-AvmTerraformSourceReleaseInternal'
        $script:runtime | Should -Match 'concurrency:\r?\n\s+group: avm-publish-\$\{\{ inputs\.moduleId \}\}'
    }

    It 'does not export, publish, or invoke repository sync' {
        $combined = $script:release + $script:runtime
        $combined | Should -Not -Match 'Invoke-RepositorySync|terraform-(?:publish|publish)|gh release|Registry'
        $combined | Should -Not -Match 'Invoke-AvmTest|avm .*?test|terraform test'
        $combined | Should -Not -Match 'version\.json|CHANGELOG\.md'
    }

    It 'creates a module matrix and accounts for every selected request' {
        $script:release | Should -Match 'fail-fast: false'
        $script:release | Should -Match 'matrix: \$\{\{ fromJSON\(needs\.initialize\.outputs\.moduleMatrix\) \}\}'
        $script:release | Should -Match 'moduleMatrix'
        $script:release | Should -Match 'hasModules'
        $script:release | Should -Match '"hasModules=\$hasModules"'
        $script:release | Should -Match 'actions: read'
        $script:release | Should -Match 'modulePath:'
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

    It 'shows the complete approved proposal in the release summary' {
        $plan = [pscustomobject]@{
            ModuleId = 'avm-ptn-example-repo'
            ModulePath = 'tf/ptn/example-repo'
            Repository = 'Azure/terraform-azurerm-avm-ptn-example-repo'
            RegistryAddress = 'Azure/avm-ptn-example-repo/azurerm'
            Version = '1.2.3'
            Tag = 'tf/ptn/example-repo/1.2.3'
            Bump = 'patch'
            PullRequests = @(42)
            ProposalId = 'a' * 64
            Notes = '## Pull requests\n- #42 fix'
            Annotation = "AVM Terraform release tf/ptn/example-repo/1.2.3`n`n## Pull requests`n- #42 fix"
        }
        $script:testReleasePlan = $plan
        Mock Import-Module
        Mock ConvertFrom-AvmStrictJson -ModuleName Avm.Authoring {
            param($Json)
            ConvertFrom-Json $Json
        }
        Mock Initialize-AvmTerraformReleaseMatrix { @($script:testReleasePlan) }
        $env:GITHUB_WORKSPACE = $script:root
        $env:RUNNER_TEMP = $TestDrive
        $env:GITHUB_STEP_SUMMARY = Join-Path $TestDrive 'summary.md'
        $env:GITHUB_OUTPUT = Join-Path $TestDrive 'outputs'
        $env:TARGET_COMMIT = 'b' * 40
        $env:MODULE_PATH = ''
        $env:PUBLISHING_MODULE_JSON = '[{"ModuleId":"avm-ptn-example-repo","ModulePath":"tf/ptn/example-repo","Repository":"Azure/terraform-azurerm-avm-ptn-example-repo"}]'
        try {
            { & $script:initializeScript } | Should -Not -Throw
            $summary = Get-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Raw
            $summary | Should -Match ([regex]::Escape($env:TARGET_COMMIT))
            $summary | Should -Match ([regex]::Escape($plan.ProposalId))
            $summary | Should -Match ([regex]::Escape($plan.Annotation))
        }
        finally {
            foreach ($name in @('GITHUB_WORKSPACE', 'GITHUB_STEP_SUMMARY',
                    'GITHUB_OUTPUT', 'RUNNER_TEMP', 'TARGET_COMMIT', 'MODULE_PATH',
                    'PUBLISHING_MODULE_JSON')) {
                Remove-Item "Env:$name" -ErrorAction SilentlyContinue
            }
        }
    }
}
