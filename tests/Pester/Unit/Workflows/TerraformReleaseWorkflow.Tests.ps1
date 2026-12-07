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
        $script:targetScript = [string]($script:releaseDefinition.jobs.initialize.steps |
            Where-Object name -EQ 'Validate release target').with.script
        $script:approvalScript = [string]($script:releaseDefinition.jobs.initialize.steps |
            Where-Object name -EQ 'Verify publish approval is configured').with.script
        $script:runtime = Get-Content -LiteralPath (
            Join-Path $root '.github' 'workflows' 'terraform-module-runtime-release.yml'
        ) -Raw
        $script:runtimeDefinition = ConvertFrom-Yaml $script:runtime
        $readme = Get-Content -Raw -LiteralPath (Join-Path $root 'repository-management' 'repository-sync' 'README.md')
        $caller = [regex]::Match($readme, '(?ms)^```yaml\n(name: "\.Module - Release"\n.*?)^```').Groups[1].Value
        $script:releaseCaller = ConvertFrom-Yaml $caller
        $script:runtimeTargetScript = [string]($script:runtimeDefinition.jobs.release.steps |
            Where-Object name -EQ 'Validate release target').with.script
        $script:writerScript = [scriptblock]::Create(
            [string]($script:runtimeDefinition.jobs.release.steps |
                Where-Object name -EQ 'Revalidate and create tag').run)
        function Invoke-AvmReleaseTargetScript {
            param(
                [Parameter(Mandatory)] [string] $Script,
                [Parameter(Mandatory)] [string] $ContextSha,
                [Parameter(Mandatory)] [string] $MainSha,
                [string] $ContextRef = 'refs/heads/main',
                [AllowEmptyString()] [string] $RequestedCommit = '',
                [AllowEmptyString()] [string] $InitializeOnly = 'true'
            )

            $prefix = @'
const context = {
  repo: { owner: 'Azure', repo: 'avm' },
  ref: process.env.CONTEXT_REF,
  eventName: 'workflow_dispatch',
  sha: process.env.CONTEXT_SHA
};
const outputs = {};
const core = { setOutput: (name, value) => { outputs[name] = value; } };
const github = { rest: { repos: {
  getBranch: async () => ({ data: { commit: { sha: process.env.MAIN_SHA } } })
} } };
(async () => {
'@
            $suffix = @'
console.log(JSON.stringify(outputs));
})().catch(error => { console.error(error); process.exit(1); });
'@
            $path = Join-Path $TestDrive 'release-target.js'
            Set-Content -LiteralPath $path `
                -Value ($prefix + "`n" + $Script + "`n" + $suffix) `
                -Encoding utf8NoBOM
            $node = (Get-Command node -CommandType Application -ErrorAction Stop).Source
            $module = Get-Module Avm.Authoring -ErrorAction Stop
            return & $module {
                param($FilePath, $ScriptPath, $EnvVars)
                Invoke-AvmProcess -FilePath $FilePath -ArgumentList @($ScriptPath) `
                    -IgnoreExitCode -EnvVars $EnvVars
            } $node $path @{
                CONTEXT_REF      = $ContextRef
                CONTEXT_SHA      = $ContextSha
                MAIN_SHA         = $MainSha
                REQUESTED_COMMIT = $RequestedCommit
                TARGET_COMMIT    = $RequestedCommit
                INITIALIZE_ONLY  = $InitializeOnly
                MODULE_PATH      = ''
            }
        }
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
const [callerGrant, selectorGrant] = process.argv.slice(4);
const github = { rest: { repos: { getEnvironment: async ({environment_name}) => {
    if (environment_name !== 'publish-approval') throw new Error('Wrong environment');
    if (callerGrant !== 'read' || selectorGrant !== 'read') {
      throw Object.assign(new Error('Actions read is required to inspect environment protection'), {status: 403});
    }
    if (state === 'missing environment') throw Object.assign(new Error('missing'), {status: 404});
    const reviewers = state === 'configured reviewers' ? [{id: 42}] : [];
    return {data: {protection_rules: [{type: 'required_reviewers', reviewers}]}};
}}}};
new AsyncFunction('github', 'context', script)(github, {repo: {owner: 'Azure', repo: 'avm'}})
    .then(() => console.log('accepted'), error => console.log(error.message));
'@ | Set-Content -LiteralPath $runtime -Encoding utf8NoBOM
        $step = Join-Path $TestDrive 'approval-step.txt'
        Set-Content -LiteralPath $step -Value $script:approvalScript -Encoding utf8NoBOM
        $callerGrant = [string]$script:releaseCaller.jobs.initialize.permissions.actions
        $selectorGrant = [string]$script:releaseDefinition.jobs.initialize.permissions.actions
        $result = & (Get-Module Avm.Authoring) {
            param($Node, $Arguments)
            Invoke-AvmProcess -FilePath $Node -ArgumentList $Arguments -IgnoreExitCode
        } (Get-Command node -CommandType Application).Source @($runtime, $step, $State, $callerGrant, $selectorGrant)
        $result.ExitCode | Should -Be 0 -Because $result.StdErr
        if ($Accepted) {
            $result.StdOut.Trim() | Should -BeExactly 'accepted'
        } else {
            $result.StdOut | Should -Match '^Configure required reviewers on the publish-approval environment'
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

    It 'exposes only the caller-owned selector interface' {
        @($script:releaseDefinition.on.workflow_call.inputs.Keys | Sort-Object) |
            Should -Be @('authoringRef', 'authoringSource', 'initializeOnly', 'modulePath', 'targetCommit')
        $script:releaseDefinition.on.workflow_call.inputs.initializeOnly.required |
            Should -BeTrue
        $script:releaseDefinition.jobs.bootstrap.Contains('if') | Should -BeFalse
        $script:releaseDefinition.jobs.Contains('release') | Should -BeFalse
        @($script:runtimeDefinition.on.workflow_call.inputs.Keys | Sort-Object) |
            Should -Be @('authoringArtifact', 'expectedProposalId', 'expectedTag', 'modulePath', 'targetCommit')
        $script:runtimeDefinition.jobs.release.permissions.Contains('actions') |
            Should -BeFalse
    }

    It 'uses the dispatched SHA when the selector target is blank' {
        $dispatched = 'b' * 40
        $result = Invoke-AvmReleaseTargetScript `
            -Script $script:targetScript -ContextSha $dispatched -MainSha $dispatched
        $result.ExitCode | Should -Be 0
        ($result.StdOut | ConvertFrom-Json).sha | Should -BeExactly $dispatched
    }

    It 'rejects an off-main release target visibly' {
        $result = Invoke-AvmReleaseTargetScript `
            -Script $script:targetScript -ContextSha ('a' * 40) -MainSha ('b' * 40) `
            -ContextRef 'refs/heads/feature'
        $result.ExitCode | Should -Be 1
        $result.StdErr | Should -Match 'restricted to Azure/avm main'
    }

    It 'rejects when upstream main advances before selection or writing' {
        $dispatched = 'a' * 40
        $selector = Invoke-AvmReleaseTargetScript `
            -Script $script:targetScript -ContextSha $dispatched -MainSha ('b' * 40)
        $selector.ExitCode | Should -Be 1
        $selector.StdErr | Should -Match 'current upstream main SHA'

        $writer = Invoke-AvmReleaseTargetScript `
            -Script $script:runtimeTargetScript -ContextSha $dispatched `
            -MainSha ('b' * 40) -RequestedCommit $dispatched
        $writer.ExitCode | Should -Be 1
        $writer.StdErr | Should -Match 'upstream main advanced after approval'
    }

    It 'preflights publish approval automatically only for a nonempty plan' {
        $step = $script:releaseDefinition.jobs.initialize.steps |
            Where-Object name -EQ 'Verify publish approval is configured'
        $step.if | Should -BeExactly "steps.initialize.outputs.hasModules == 'true'"
    }

    It 'keeps the writer tag-only while preserving the frozen annotation' {
        Mock Import-Module
        Mock Set-AvmTerraformReleaseTags {
            [pscustomobject]@{
                Tag = $ExpectedTag
                Annotation = 'Approved frozen annotation'
                Created = $true
                Reused = $false
            }
        }
        $env:RUNNER_TEMP = $TestDrive
        $env:GITHUB_WORKSPACE = $script:root
        $env:MODULE_PATH = 'tf/ptn/example-repo'
        $env:EXPECTED_TAG = "$($env:MODULE_PATH)/0.2.3"
        $env:EXPECTED_PROPOSAL_ID = 'a' * 64
        $env:TARGET_COMMIT = 'b' * 40
        try {
            { & $script:writerScript } | Should -Not -Throw
            Should -Invoke Set-AvmTerraformReleaseTags -Exactly 1 -ParameterFilter {
                $Root -ceq $script:root -and
                $ModulePath -ceq $env:MODULE_PATH -and
                $ExpectedTag -ceq $env:EXPECTED_TAG -and
                $ExpectedProposalId -ceq $env:EXPECTED_PROPOSAL_ID -and
                $TargetCommit -ceq $env:TARGET_COMMIT
            }
            $script:runtime | Should -Not -Match 'SourceRelease|source release|Repair|repair|REPAIR|/releases'
        }
        finally {
            foreach ($name in @('RUNNER_TEMP', 'GITHUB_WORKSPACE', 'MODULE_PATH',
                    'EXPECTED_TAG', 'EXPECTED_PROPOSAL_ID', 'TARGET_COMMIT')) {
                Remove-Item "Env:$name" -ErrorAction SilentlyContinue
            }
        }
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
                    'GITHUB_OUTPUT', 'RUNNER_TEMP', 'TARGET_COMMIT', 'MODULE_PATH')) {
                Remove-Item "Env:$name" -ErrorAction SilentlyContinue
            }
        }
    }

    It 'summarizes v1+ skip reasons when the release plan is empty' {
        Mock Import-Module
        Mock Initialize-AvmTerraformReleaseMatrix {
            Write-Warning 'Terraform release tf/ptn/example-repo/1.0.0 is blocked: automated releases are limited to 0.x.'
            @()
        }
        $env:GITHUB_WORKSPACE = $script:root
        $env:RUNNER_TEMP = $TestDrive
        $env:GITHUB_STEP_SUMMARY = Join-Path $TestDrive 'summary-empty.md'
        $env:GITHUB_OUTPUT = Join-Path $TestDrive 'outputs-empty'
        $env:TARGET_COMMIT = 'b' * 40
        $env:MODULE_PATH = ''
        try {
            { & $script:initializeScript } | Should -Not -Throw
            $summary = Get-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Raw
            $summary | Should -Match 'No eligible Terraform release requests'
            $summary | Should -Match '(?s)### Skipped releases.*tf/ptn/example-repo/1\.0\.0.*limited to 0\.x'
            Get-Content -LiteralPath $env:GITHUB_OUTPUT |
                Where-Object { $_ -ceq 'hasModules=false' } |
                Should -HaveCount 1
        }
        finally {
            foreach ($name in @('GITHUB_WORKSPACE', 'GITHUB_STEP_SUMMARY',
                    'GITHUB_OUTPUT', 'RUNNER_TEMP', 'TARGET_COMMIT', 'MODULE_PATH')) {
                Remove-Item "Env:$name" -ErrorAction SilentlyContinue
            }
        }
    }

}
