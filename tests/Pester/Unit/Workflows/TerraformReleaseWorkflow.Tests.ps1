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
        $script:approvalScript = [string]($script:releaseDefinition.jobs.initialize.steps |
            Where-Object name -EQ 'Verify publish approval is configured').with.script
    }

    It 'checks the publish approval preflight with <State>' -ForEach @(
        @{ State = 'missing environment'; Accepted = $false }
        @{ State = 'no reviewers'; Accepted = $false }
        @{ State = 'configured reviewers'; Accepted = $true }
    ) {
        $runtime = Join-Path $TestDrive 'approval.js'
        @'
const AsyncFunction = Object.getPrototypeOf(async function() {}).constructor;
const script = require('node:fs').readFileSync(process.argv[2], 'utf8');
const state = process.argv[3];
const github = { rest: { repos: { getEnvironment: async ({environment_name}) => {
    if (environment_name !== 'publish-approval') throw new Error('Wrong environment');
    if (state === 'missing environment') throw Object.assign(new Error('missing'), {status: 404});
    const reviewers = state === 'configured reviewers' ? [{id: 42}] : [];
    return {data: {protection_rules: [{type: 'required_reviewers', reviewers}]}};
}}}};
new AsyncFunction('github', 'context', script)(github, {repo: {owner: 'Azure', repo: 'avm'}})
    .then(() => console.log('accepted'), error => console.log(error.message));
'@ | Set-Content -LiteralPath $runtime -Encoding utf8NoBOM
        $step = Join-Path $TestDrive 'approval-step.txt'
        Set-Content -LiteralPath $step -Value $script:approvalScript -Encoding utf8NoBOM
        $result = & node $runtime $step $State
        $LASTEXITCODE | Should -Be 0
        if ($Accepted) {
            $result | Should -BeExactly 'accepted'
        } else {
            $result | Should -Match '^Configure required reviewers on the publish-approval environment'
        }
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
            Version = '0.2.3'
            Tag = 'tf/ptn/example-repo/0.2.3'
            Bump = 'patch'
            PullRequests = @(42)
            ProposalId = 'a' * 64
            Notes = '## Pull requests\n- #42 fix'
            Annotation = "AVM Terraform release tf/ptn/example-repo/0.2.3`n`n## Pull requests`n- #42 fix"
        }
        $script:testReleasePlan = $plan
        Mock Import-Module
        Mock Initialize-AvmTerraformReleaseMatrix {
            Write-Warning 'Terraform release tf/res/network/foo/1.2.3 is blocked.'
            @($script:testReleasePlan)
        }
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
            $summary | Should -Match '(?s)### Skipped releases.*tf/res/network/foo/1\.2\.3'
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
