Describe 'Terraform release reusable workflows' {
    BeforeAll {
        $root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
        $script:root = $root
        $script:release = Get-Content -LiteralPath (
            Join-Path $root '.github' 'workflows' 'terraform-release.yml'
        ) -Raw
        $module = Import-Module (Join-Path $root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -PassThru
        $null = & $module { Import-AvmPowerShellModule -Name powershell-yaml -Global }
        $script:releaseDefinition = ConvertFrom-Yaml $script:release
        $script:initializeScript = [scriptblock]::Create(
            [string]($script:releaseDefinition.jobs.initialize.steps |
                Where-Object { $_['id'] -eq 'initialize' }).run)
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
        Mock Initialize-AvmTerraformReleaseMatrix { @($script:testReleasePlan) }
        $env:GITHUB_WORKSPACE = $script:root
        $env:RUNNER_TEMP = $TestDrive
        $env:GITHUB_STEP_SUMMARY = Join-Path $TestDrive 'summary.md'
        $env:GITHUB_OUTPUT = Join-Path $TestDrive 'outputs'
        $env:TARGET_COMMIT = 'b' * 40
        $env:MODULE_PATH = ''
        $env:REPAIR_TAG = ''
        try {
            { & $script:initializeScript } | Should -Not -Throw
            $summary = Get-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Raw
            $summary | Should -Match ([regex]::Escape($env:TARGET_COMMIT))
            $summary | Should -Match ([regex]::Escape($plan.ProposalId))
            $summary | Should -Match ([regex]::Escape($plan.Annotation))
            $matrix = (Get-Content -LiteralPath $env:GITHUB_OUTPUT |
                    Where-Object { $_.StartsWith('moduleMatrix=') }).Substring('moduleMatrix='.Length) |
                ConvertFrom-Json
            $matrix.include | Should -HaveCount 1
            $matrix.include[0].proposalId | Should -BeExactly $plan.ProposalId
        }
        finally {
            foreach ($name in @('GITHUB_WORKSPACE', 'GITHUB_STEP_SUMMARY',
                    'GITHUB_OUTPUT', 'RUNNER_TEMP', 'TARGET_COMMIT', 'MODULE_PATH',
                    'REPAIR_TAG')) {
                Remove-Item "Env:$name" -ErrorAction SilentlyContinue
            }
        }
    }
}
