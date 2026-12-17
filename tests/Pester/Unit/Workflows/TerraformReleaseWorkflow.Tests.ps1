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
        $script:targetScript = [string]($script:releaseDefinition.jobs.initialize.steps |
            Where-Object name -EQ 'Validate release target').with.script
        $script:runtime = Get-Content -LiteralPath (
            Join-Path $root '.github' 'workflows' 'terraform-module-runtime-release.yml'
        ) -Raw
        $script:runtimeDefinition = ConvertFrom-Yaml $script:runtime
        $readme = Get-Content -Raw -LiteralPath (Join-Path $root 'repository-management' 'repository-sync' 'README.md')
        $caller = [regex]::Match($readme, '(?ms)^```yaml\n(name: "\.Module - Release"\n.*?)^```').Groups[1].Value
        $script:releaseCallerText = $caller
        $script:releaseCaller = ConvertFrom-Yaml $caller
        $script:runtimeTargetScript = [string]($script:runtimeDefinition.jobs.release.steps |
            Where-Object name -EQ 'Validate release target').with.script
        $script:writerScript = [scriptblock]::Create(
            [string]($script:runtimeDefinition.jobs.release.steps |
                Where-Object name -EQ 'Revalidate and create tag').run)
        $script:publishScript = [string]($script:runtimeDefinition.jobs.release.steps |
            Where-Object name -EQ 'Publish GitHub release notes').with.script
        function Invoke-AvmReleaseWorkflowScript {
            param(
                [Parameter(Mandatory)] [string] $Script,
                [Parameter(Mandatory)] [string] $ContextSha,
                [Parameter(Mandatory)] [string] $MainSha,
                [string] $ContextRef = 'refs/heads/main',
                [AllowEmptyString()] [string] $RequestedCommit = '',
                [AllowEmptyString()] [string] $InitializeOnly = 'true',
                [string] $ReleaseLookup = 'missing'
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
  getBranch: async () => ({ data: { commit: { sha: process.env.MAIN_SHA } } }),
  getEnvironment: async () => ({ data: { protection_rules: [] } }),
  getReleaseByTag: async ({ owner, repo, tag }) => {
    if (owner !== 'Azure' || repo !== 'avm' || tag !== process.env.RELEASE_TAG) throw new Error('Wrong release lookup');
    const state = process.env.RELEASE_LOOKUP;
    if (state === 'missing' || state === 'forbidden') {
      throw Object.assign(new Error(state), { status: state === 'missing' ? 404 : 403 });
    }
    const name = state === 'renamed' ? 'Renamed Release' : tag;
    const body = ['matching', 'renamed'].includes(state) ? 'Release notes\n- #42' : 'Different notes';
    return { data: { draft: false, name, body } };
  },
  createRelease: async (release) => { outputs.release = release; }
} } };
(async () => {
  await (async () => {
'@
            $suffix = @'
  })();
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
                RELEASE_TAG      = 'tf/ptn/example-repo/0.2.3'
                RELEASE_LOOKUP   = $ReleaseLookup
                RUNNER_TEMP      = $TestDrive
            }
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
            Should -Be @('authoringRef', 'authoringSource', 'dryRun', 'initializeOnly', 'modulePath', 'targetCommit')
        $reusableInputs = @(
            'modulePath', 'targetCommit', 'dryRun', 'authoringSource',
            'authoringRef', 'initializeOnly'
        )
        $reusablePositions = @(
            $reusableInputs | ForEach-Object {
                $script:release.IndexOf("      $_`:", [StringComparison]::Ordinal)
            }
        )
        $reusablePositions | Should -Be ($reusablePositions | Sort-Object)
        $script:releaseDefinition.on.workflow_call.inputs.initializeOnly.required |
            Should -BeTrue
        $script:releaseDefinition.jobs.Contains('release') | Should -BeFalse
        $script:releaseDefinition.jobs.approval.environment |
            Should -BeExactly 'publish-approval'
        $script:releaseDefinition.jobs.approval.needs |
            Should -BeExactly 'initialize'
        $script:releaseDefinition.jobs.approval['if'] |
            Should -Match "needs.initialize.outputs.requiresApproval == 'true'"
        $script:runtimeDefinition.jobs.release.Contains('environment') |
            Should -BeFalse
        @($script:runtimeDefinition.on.workflow_call.inputs.Keys | Sort-Object) |
            Should -Be @('authoringArtifact', 'expectedProposalId', 'expectedTag', 'modulePath', 'targetCommit')
        $callerInputs = @(
            'modulePath', 'targetCommit', 'dryRun', 'authoringSource', 'authoringRef'
        )
        $callerPositions = @(
            $callerInputs | ForEach-Object {
                $script:releaseCallerText.IndexOf("      $_`:", [StringComparison]::Ordinal)
            }
        )
        $callerPositions | Should -Be ($callerPositions | Sort-Object)
        $script:releaseCaller.on.workflow_dispatch.inputs.targetCommit.description |
            Should -Match 'current Azure/avm main.*fails if main has advanced'
        $script:releaseCaller.jobs.initialize.with.dryRun |
            Should -BeExactly '${{ inputs.dryRun }}'
        $script:releaseDefinition.jobs.bootstrap.with.requireReviewedRef |
            Should -BeExactly '${{ !inputs.dryRun }}'
        $script:releaseCaller.jobs.release['if'] |
            Should -Match "!inputs.dryRun"
        $script:releaseCaller.jobs.initialize.permissions.Contains('actions') |
            Should -BeFalse
        $script:releaseDefinition.jobs.initialize.permissions.Contains('actions') |
            Should -BeFalse
        $script:runtimeDefinition.jobs.release.permissions.Contains('actions') |
            Should -BeFalse
    }

    It 'uses the dispatched SHA when the selector target is blank' {
        $dispatched = 'b' * 40
        $result = Invoke-AvmReleaseWorkflowScript `
            -Script $script:targetScript -ContextSha $dispatched -MainSha $dispatched
        $result.ExitCode | Should -Be 0
        ($result.StdOut | ConvertFrom-Json).sha | Should -BeExactly $dispatched
    }

    It 'runs validation so an off-main dispatch fails instead of being skipped' {
        $script:releaseDefinition.jobs.bootstrap.Contains('if') |
            Should -BeFalse
        $result = Invoke-AvmReleaseWorkflowScript `
            -Script $script:targetScript -ContextSha ('a' * 40) -MainSha ('b' * 40) `
            -ContextRef 'refs/heads/feature'
        $result.ExitCode | Should -Be 1
        $result.StdErr | Should -Match 'restricted to Azure/avm main'
    }

    It 'guards reusable selector and writer jobs to manual runs on main' {
        $script:runtimeDefinition.jobs.release['if'] |
            Should -BeExactly "github.repository == 'Azure/avm' && github.ref == 'refs/heads/main' && github.event_name == 'workflow_dispatch'"
    }

    It 'rejects when upstream main advances before selection or writing' {
        $dispatched = 'a' * 40
        $selector = Invoke-AvmReleaseWorkflowScript `
            -Script $script:targetScript -ContextSha $dispatched -MainSha ('b' * 40)
        $selector.ExitCode | Should -Be 1
        $selector.StdErr | Should -Match 'current upstream main SHA'

        $writer = Invoke-AvmReleaseWorkflowScript `
            -Script $script:runtimeTargetScript -ContextSha $dispatched `
            -MainSha ('b' * 40) -RequestedCommit $dispatched
        $writer.ExitCode | Should -Be 1
        $writer.StdErr | Should -Match 'upstream main advanced after approval'
    }

    It 'rejects pre-metadata-only runtimes before <Job> can plan or write a release' -ForEach @(
        @{ Job = 'the selector'; Command = 'Initialize-AvmTerraformReleaseMatrix' }
        @{ Job = 'the writer'; Command = 'Set-AvmTerraformReleaseTags' }
    ) {
        $step = if ($Job -eq 'the selector') {
            [scriptblock]::Create(($script:releaseDefinition.jobs.initialize.steps |
                Where-Object name -EQ 'Select release requests').run)
        }
        else { $script:writerScript }
        Mock Import-Module
        Mock Get-Module { @{ PrivateData = @{ AvmCapabilities = @{ TerraformMonorepoRelease = 7 } } } } `
            -ParameterFilter { $Name -eq 'Avm.Authoring' }
        Mock Initialize-AvmTerraformReleaseMatrix { throw 'Unexpected release planning.' }
        Mock Set-AvmTerraformReleaseTags { throw 'Unexpected release writing.' }
        $savedTemp = $env:RUNNER_TEMP
        try {
            $env:RUNNER_TEMP = $TestDrive
            { & $step } | Should -Throw '*TerraformMonorepoRelease = 8*'
            Should -Invoke $Command -Exactly 0
        }
        finally {
            $env:RUNNER_TEMP = $savedTemp
        }
    }

    It 'rejects pre-release-notes runtimes before <Job> can plan or write a release' -ForEach @(
        @{ Job = 'the selector'; Command = 'Initialize-AvmTerraformReleaseMatrix' }
        @{ Job = 'the writer'; Command = 'Set-AvmTerraformReleaseTags' }
    ) {
        $step = if ($Job -eq 'the selector') {
            [scriptblock]::Create(($script:releaseDefinition.jobs.initialize.steps |
                Where-Object name -EQ 'Select release requests').run)
        }
        else { $script:writerScript }
        Mock Import-Module
        Mock Get-Module { @{ PrivateData = @{ AvmCapabilities = @{ TerraformMonorepoRelease = 8 } } } } `
            -ParameterFilter { $Name -eq 'Avm.Authoring' }
        Mock Initialize-AvmTerraformReleaseMatrix { throw 'Unexpected release planning.' }
        Mock Set-AvmTerraformReleaseTags { throw 'Unexpected release writing.' }
        $savedTemp = $env:RUNNER_TEMP
        try {
            $env:RUNNER_TEMP = $TestDrive
            { & $step } | Should -Throw '*TerraformMonorepoReleaseNotes = 1*'
            Should -Invoke $Command -Exactly 0
        }
        finally {
            $env:RUNNER_TEMP = $savedTemp
        }
    }

    It 'requires approval-summary capability before selecting releases' {
        $step = [scriptblock]::Create(
            ($script:releaseDefinition.jobs.initialize.steps |
                Where-Object name -EQ 'Select release requests').run)
        Mock Import-Module
        Mock Get-Module {
            @{
                PrivateData = @{
                    AvmCapabilities = @{
                        TerraformMonorepoRelease = 8
                        TerraformMonorepoReleaseNotes = 1
                    }
                }
            }
        } -ParameterFilter { $Name -eq 'Avm.Authoring' }
        Mock Initialize-AvmTerraformReleaseMatrix { throw 'Unexpected release planning.' }
        $savedTemp = $env:RUNNER_TEMP
        try {
            $env:RUNNER_TEMP = $TestDrive
            { & $step } |
                Should -Throw '*TerraformMonorepoReleaseApprovalSummary = 1*'
            Should -Invoke Initialize-AvmTerraformReleaseMatrix -Exactly 0
        }
        finally {
            $env:RUNNER_TEMP = $savedTemp
        }
    }

    It 'rejects incomplete approval summary fields from the runtime' {
        $step = [scriptblock]::Create(
            ($script:releaseDefinition.jobs.initialize.steps |
                Where-Object name -EQ 'Select release requests').run)
        Mock Import-Module
        Mock Get-Module {
            @{
                PrivateData = @{
                    AvmCapabilities = @{
                        TerraformMonorepoRelease = 8
                        TerraformMonorepoReleaseNotes = 1
                        TerraformMonorepoReleaseApprovalSummary = 1
                    }
                }
            }
        } -ParameterFilter { $Name -eq 'Avm.Authoring' }
        Mock Initialize-AvmTerraformReleaseMatrix {
            [pscustomobject]@{
                ModulePath = 'tf/ptn/example-repo'
                Tag = 'tf/ptn/example-repo/0.1.1'
            }
        }
        $env:RUNNER_TEMP = $TestDrive
        $env:GITHUB_WORKSPACE = $script:root
        $env:MODULE_PATH = 'tf/ptn/example-repo'
        $env:TARGET_COMMIT = 'b' * 40
        $env:DRY_RUN = 'false'
        try {
            { & $step } | Should -Throw '*incomplete Terraform release approval summary*'
        }
        finally {
            foreach ($name in @('RUNNER_TEMP', 'GITHUB_WORKSPACE', 'MODULE_PATH',
                    'TARGET_COMMIT', 'DRY_RUN')) {
                Remove-Item "Env:$name" -ErrorAction SilentlyContinue
            }
        }
    }

    It 'uses the frozen tag and notes for an <State> digest' -ForEach @(
        @{ State = 'unchanged'; Digest = 'a' * 64; Creates = $true }
        @{ State = 'edited'; Digest = 'b' * 64; Creates = $false }
    ) {
        $env:RUNNER_TEMP = $TestDrive
        $env:GITHUB_WORKSPACE = $script:root
        $env:MODULE_PATH = 'tf/ptn/example-repo'
        $env:EXPECTED_TAG = "$($env:MODULE_PATH)/0.2.3"
        $env:EXPECTED_PROPOSAL_ID = 'a' * 64
        $env:TARGET_COMMIT = 'b' * 40
        try {
            InModuleScope Avm.Authoring -Parameters @{
                Writer = $script:writerScript; CurrentDigest = $Digest; Creates = $Creates
            } {
                param($Writer, $CurrentDigest, $Creates)
                Mock Import-Module
                $script:currentProposal = [pscustomobject]@{
                    ModuleId = 'avm-ptn-example-repo'
                    ModulePath = $env:MODULE_PATH
                    Tag = $env:EXPECTED_TAG
                    TargetCommit = $env:TARGET_COMMIT
                    ProposalId = $CurrentDigest
                    Bump = 'patch'
                    Notes = 'Release notes'
                    Annotation = 'Approved frozen annotation'
                    TaggerName = 'AVM'
                    TaggerEmail = 'avm@example.invalid'
                    Reused = $false
                }
                Mock Get-AvmTerraformReleasePlanInternal { $script:currentProposal }
                Mock Set-AvmReleaseTagProposalsInternal {
                    [pscustomobject]@{ Tag = $Proposal[0].Tag; Created = $true; Reused = $false }
                }
                if ($Creates) {
                    & $Writer | Should -BeExactly "$($env:EXPECTED_TAG): created=True, reused=False"
                    [IO.File]::ReadAllText((Join-Path $env:RUNNER_TEMP 'terraform-release-notes.md')) |
                        Should -BeExactly $script:currentProposal.Notes
                    Should -Invoke Set-AvmReleaseTagProposalsInternal -Exactly 1 -ParameterFilter {
                        $Root -ceq $env:GITHUB_WORKSPACE -and
                        $TargetCommit -ceq $env:TARGET_COMMIT -and
                        $RequiredRemoteBranch -ceq 'refs/heads/main' -and
                        $Proposal.Count -eq 1 -and
                        $Proposal[0].Tag -ceq $env:EXPECTED_TAG -and
                        $Proposal[0].Annotation -ceq 'Approved frozen annotation'
                    }
                } else {
                    { & $Writer } | Should -Throw '*approved Terraform release proposal changed*'
                    Should -Invoke Set-AvmReleaseTagProposalsInternal -Exactly 0
                }
            }

        }
        finally {
            foreach ($name in @('RUNNER_TEMP', 'GITHUB_WORKSPACE', 'MODULE_PATH',
                    'EXPECTED_TAG', 'EXPECTED_PROPOSAL_ID', 'TARGET_COMMIT')) {
                Remove-Item "Env:$name" -ErrorAction SilentlyContinue
            }
        }
    }

    It 'creates a latest release only when the exact tag has no existing Release: <Lookup>' -ForEach @(
        @{ Lookup = 'missing'; ExitCode = 0 }
        @{ Lookup = 'matching'; ExitCode = 0 }
        @{ Lookup = 'renamed'; ExitCode = 0 }
        @{ Lookup = 'different'; ExitCode = 1 }
        @{ Lookup = 'forbidden'; ExitCode = 1 }
    ) {
        [IO.File]::WriteAllText((Join-Path $TestDrive 'terraform-release-notes.md'), "Release notes`n- #42")
        $result = Invoke-AvmReleaseWorkflowScript -Script $script:publishScript `
            -ContextSha ('a' * 40) -MainSha ('a' * 40) -ReleaseLookup $Lookup
        $result.ExitCode | Should -Be $ExitCode -Because $result.StdErr
        if ($Lookup -eq 'missing') {
            $release = ($result.StdOut | ConvertFrom-Json).release
            $release.tag_name | Should -BeExactly 'tf/ptn/example-repo/0.2.3'
            $release.name | Should -BeExactly $release.tag_name
            $release.body | Should -BeExactly "Release notes`n- #42"
            $release.make_latest | Should -BeExactly 'true'
        }
        elseif ($Lookup -in 'matching', 'renamed') {
            $result.StdOut.Trim() | Should -BeExactly '{}'
        }
        else {
            $result.StdErr | Should -Match $(if ($Lookup -eq 'different') { 'does not match the approved notes' } else { 'forbidden' })
        }
    }

    It 'selects a writable proposal without environment protection rules and shows it in the summary' {
        $plan = [pscustomobject]@{
            ModuleId = 'avm-ptn-example-repo'
            ModulePath = 'tf/ptn/example-repo'
            Repository = 'Azure/terraform-azurerm-avm-ptn-example-repo'
            RegistryAddress = 'Azure/avm-ptn-example-repo/azurerm'
            BaseVersion = '0.2.2'
            Version = '0.2.3'
            Tag = 'tf/ptn/example-repo/0.2.3'
            Bump = 'patch'
            PullRequests = @(42)
            PullRequestLabels = @([pscustomobject]@{ Number = 42; Label = 'patch' })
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
        $env:DRY_RUN = 'false'
        try {
            foreach ($step in $script:releaseDefinition.jobs.initialize.steps) {
                $javascript = if ($step['with']) { $step['with']['script'] }
                if ($javascript) {
                    $result = Invoke-AvmReleaseWorkflowScript -Script $javascript `
                        -ContextSha $env:TARGET_COMMIT -MainSha $env:TARGET_COMMIT
                    $result.ExitCode | Should -Be 0 -Because $result.StdErr
                }
                if ($step['run']) { & ([scriptblock]::Create($step['run'])) }
            }
            $summary = Get-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Raw
            $summary | Should -Match ([regex]::Escape($env:TARGET_COMMIT))
            $summary | Should -Match ([regex]::Escape($plan.ProposalId))
            $summary | Should -Match ([regex]::Escape($plan.Annotation))
            $summary | Should -Match 'Current version.*Next version.*Tag / GitHub Release'
            $summary | Should -Match '#42 \(patch\)'
            $summary | Should -Match '(?s)### Skipped releases.*tf/res/network/foo/1\.2\.3'
            $matrix = (Get-Content -LiteralPath $env:GITHUB_OUTPUT |
                    Where-Object { $_.StartsWith('moduleMatrix=') }).Substring('moduleMatrix='.Length) |
                ConvertFrom-Json
            $matrix.include | Should -HaveCount 1
            $matrix.include[0].proposalId | Should -BeExactly $plan.ProposalId
            Get-Content -LiteralPath $env:GITHUB_OUTPUT |
                Where-Object { $_ -ceq 'hasModules=true' } |
                Should -HaveCount 1
            Get-Content -LiteralPath $env:GITHUB_OUTPUT |
                Where-Object { $_ -ceq 'requiresApproval=true' } |
                Should -HaveCount 1
        }
        finally {
            foreach ($name in @('GITHUB_WORKSPACE', 'GITHUB_STEP_SUMMARY',
                    'GITHUB_OUTPUT', 'RUNNER_TEMP', 'TARGET_COMMIT', 'MODULE_PATH', 'DRY_RUN')) {
                Remove-Item "Env:$name" -ErrorAction SilentlyContinue
            }
        }
    }

    It 'selects comma- or newline-separated paths after trimming' {
        $script:selectedPaths = @()
        Mock Import-Module
        Mock Initialize-AvmTerraformReleaseMatrix {
            $script:selectedPaths += $ModulePath
            [pscustomobject]@{
                ModulePath = $ModulePath
                Tag = "$ModulePath/0.1.1"
                ProposalId = 'a' * 64
                BaseVersion = '0.1.0'
                Version = '0.1.1'
                Bump = 'patch'
                PullRequestLabels = @([pscustomobject]@{
                        Number = 42
                        Label = 'patch'
                    })
                Annotation = 'Release proposal'
            }
        }
        $env:GITHUB_WORKSPACE = $script:root
        $env:RUNNER_TEMP = $TestDrive
        $env:GITHUB_STEP_SUMMARY = Join-Path $TestDrive 'summary-paths.md'
        $env:GITHUB_OUTPUT = Join-Path $TestDrive 'outputs-paths'
        $env:TARGET_COMMIT = 'b' * 40
        $env:MODULE_PATH = " tf/ptn/first `n tf/res/network/second , tf/ptn/third "
        $env:DRY_RUN = 'false'
        try {
            $step = $script:releaseDefinition.jobs.initialize.steps |
                Where-Object { $_['id'] -eq 'initialize' }
            & ([scriptblock]::Create($step.run))
            Should -Invoke Initialize-AvmTerraformReleaseMatrix -Exactly 3
            $script:selectedPaths |
                Should -Be @('tf/ptn/first', 'tf/res/network/second', 'tf/ptn/third')
            Get-Content -LiteralPath $env:GITHUB_OUTPUT |
                Where-Object { $_ -ceq 'requiresApproval=false' } |
                Should -HaveCount 1
        }
        finally {
            foreach ($name in @('GITHUB_WORKSPACE', 'GITHUB_STEP_SUMMARY',
                    'GITHUB_OUTPUT', 'RUNNER_TEMP', 'TARGET_COMMIT', 'MODULE_PATH', 'DRY_RUN')) {
                Remove-Item "Env:$name" -ErrorAction SilentlyContinue
            }
        }
    }

    It 'rejects duplicate paths before release selection' {
        Mock Import-Module
        Mock Initialize-AvmTerraformReleaseMatrix
        $env:GITHUB_WORKSPACE = $script:root
        $env:RUNNER_TEMP = $TestDrive
        $env:GITHUB_STEP_SUMMARY = Join-Path $TestDrive 'summary-duplicate.md'
        $env:GITHUB_OUTPUT = Join-Path $TestDrive 'outputs-duplicate'
        $env:TARGET_COMMIT = 'b' * 40
        $env:MODULE_PATH = "tf/ptn/first,`ntf/ptn/first"
        $env:DRY_RUN = 'false'
        try {
            $step = $script:releaseDefinition.jobs.initialize.steps |
                Where-Object { $_['id'] -eq 'initialize' }
            { & ([scriptblock]::Create($step.run)) } |
                Should -Throw '*Duplicate Terraform release module paths: tf/ptn/first*'
            Should -Invoke Initialize-AvmTerraformReleaseMatrix -Exactly 0
        }
        finally {
            foreach ($name in @('GITHUB_WORKSPACE', 'GITHUB_STEP_SUMMARY',
                    'GITHUB_OUTPUT', 'RUNNER_TEMP', 'TARGET_COMMIT', 'MODULE_PATH', 'DRY_RUN')) {
                Remove-Item "Env:$name" -ErrorAction SilentlyContinue
            }
        }
    }

    It 'rejects delimiter-only module path input' {
        Mock Import-Module
        Mock Initialize-AvmTerraformReleaseMatrix
        $env:GITHUB_WORKSPACE = $script:root
        $env:RUNNER_TEMP = $TestDrive
        $env:GITHUB_STEP_SUMMARY = Join-Path $TestDrive 'summary-blank-entry.md'
        $env:GITHUB_OUTPUT = Join-Path $TestDrive 'outputs-blank-entry'
        $env:TARGET_COMMIT = 'b' * 40
        $env:MODULE_PATH = ",,`n,"
        $env:DRY_RUN = 'false'
        try {
            $step = $script:releaseDefinition.jobs.initialize.steps |
                Where-Object { $_['id'] -eq 'initialize' }
            { & ([scriptblock]::Create($step.run)) } |
                Should -Throw '*module paths must contain at least one path or be blank*'
            Should -Invoke Initialize-AvmTerraformReleaseMatrix -Exactly 0
        }
        finally {
            foreach ($name in @('GITHUB_WORKSPACE', 'GITHUB_STEP_SUMMARY',
                    'GITHUB_OUTPUT', 'RUNNER_TEMP', 'TARGET_COMMIT', 'MODULE_PATH', 'DRY_RUN')) {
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
        $env:DRY_RUN = 'true'
        try {
            $step = $script:releaseDefinition.jobs.initialize.steps |
                Where-Object { $_['id'] -eq 'initialize' }
            { & ([scriptblock]::Create($step.run)) } | Should -Not -Throw
            $summary = Get-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Raw
            $summary | Should -Match 'No eligible Terraform release requests'
            $summary | Should -Match '(?s)### Skipped releases.*tf/ptn/example-repo/1\.0\.0.*limited to 0\.x'
            Get-Content -LiteralPath $env:GITHUB_OUTPUT |
                Where-Object { $_ -ceq 'hasModules=false' } |
                Should -HaveCount 1
            Get-Content -LiteralPath $env:GITHUB_OUTPUT |
                Where-Object { $_ -ceq 'requiresApproval=false' } |
                Should -HaveCount 1
        }
        finally {
            foreach ($name in @('GITHUB_WORKSPACE', 'GITHUB_STEP_SUMMARY',
                    'GITHUB_OUTPUT', 'RUNNER_TEMP', 'TARGET_COMMIT', 'MODULE_PATH', 'DRY_RUN')) {
                Remove-Item "Env:$name" -ErrorAction SilentlyContinue
            }
        }
    }

}
Describe 'Terraform publisher activation boundary' {
    BeforeAll {
        $root = Join-Path $PSScriptRoot '..' '..' '..' '..'
        $workflow = Get-Content -LiteralPath (Join-Path $root '.github/workflows/terraform-publish.yml') -Raw
        $definition = ConvertFrom-Yaml $workflow
        $publish = $definition.jobs.publish
        $repoSync = Get-Content -LiteralPath (Join-Path $root '.github/workflows/repository-management-sync.yml') -Raw
        $publisher = Get-Content -LiteralPath (Join-Path $root 'scripts/Invoke-TerraformPublicationWorkflow.ps1') -Raw
        $authoring = Import-Module (Join-Path $root 'src/Avm.Authoring/Avm.Authoring.psd1') -PassThru
    }

    It 'scans a 7-day tag window hourly, backfills daily and keeps an optional manual selection' {
        @($definition.on.schedule.cron) | Should -Be @('17 * * * *', '43 2 * * *')
        $definition.on.workflow_dispatch.inputs.selection.required | Should -BeFalse
        $workflow | Should -Not -Match '(?m)^  (push|repository_dispatch|workflow_call):'
        $definition.jobs.select.steps[-1].env.PUBLICATION_WINDOW_DAYS |
            Should -BeExactly "`${{ github.event.schedule == '17 * * * *' && '7' || '0' }}"
        $definition.jobs.select.if | Should -Match 'github\.ref_protected'
    }

    It 'runs no publish jobs without work and isolates modules under the repo sync lock' {
        $publish.if | Should -BeExactly "needs.select.outputs.matrix != '[]'"
        $publish.strategy.'fail-fast' | Should -BeFalse
        $publish.strategy.matrix.include | Should -BeExactly '${{ fromJSON(needs.select.outputs.matrix) }}'
        $publish.concurrency.group | Should -BeExactly '${{ matrix.concurrency-group }}'
        $publish.concurrency.'cancel-in-progress' | Should -BeFalse
        $repoSync | Should -Match "matrix\.monorepoTestIdentity && 'repository-sync-monorepo-test-identities'"
    }

    It 'computes the same lock as repo sync for <ModuleId>' -ForEach @(
        @{ ModuleId = 'avm-ptn-example-repo' }
        @{ ModuleId = 'avm-res-not-a-test-module' }
    ) {
        $testModules = @{
            'avm-ptn-example-repo' = 'tf/ptn/example-repo'
        }
        $config = @{
            terraformMonorepo = @{
                testEnvironmentModules = $testModules
            }
        }
        $repoSyncGroup = if ($null -ne $testModules -and $testModules.Contains($ModuleId)) {
            'repository-sync-monorepo-test-identities'
        }
        else { "repository-sync-state-$ModuleId" }
        $publisher -cmatch '(?m)^\s+\} \$work (?<argument>.+)\r?$' | Should -BeTrue
        $argument = & ([scriptblock]::Create('param($config) ' + $Matches.argument)) $config
        $matrix = & $authoring { param($Id, $Modules) ConvertTo-AvmTerraformPublicationMatrix -Work @([pscustomobject]@{ ModuleId = $Id; Selection = 'tf/ptn/x'; RepositoryId = 1; DefaultBranch = 'main' }) -TestEnvironmentModules $Modules } $ModuleId $argument
        (ConvertFrom-Json $matrix -NoEnumerate)[0].'concurrency-group' | Should -BeExactly $repoSyncGroup
        $repoSync | Should -Match ([regex]::Escape("matrix.monorepoTestIdentity && 'repository-sync-monorepo-test-identities' || format('repository-sync-state-{0}', matrix.repoId)"))
    }

    It 'checks the Registry for every publication without credentials, and warns when the step times out' {
        $deliver, $registry, $warning = $publish.steps[2..4]
        $deliver.env.AVM_APP_PRIVATE_KEY | Should -BeExactly '${{ secrets.AVM_APP_PRIVATE_KEY }}'
        $publish.environment | Should -BeExactly 'avm'
        $registry.if | Should -BeExactly 'always()'
        $registry.'timeout-minutes' * 60 | Should -BeGreaterThan ([int]$registry.env.PUBLICATION_REGISTRY_TIMEOUT)
        $registry.'continue-on-error' | Should -BeTrue
        ($registry | ConvertTo-Json -Depth 4) | Should -Not -Match 'secrets\.|AVM_APP_PRIVATE_KEY|Status'
        $warning.if | Should -BeExactly "always() && steps.registry.outcome != 'success' && steps.registry.outcome != 'skipped'"
        $warning.run | Should -Match '\A\s*Write-Host ''::warning::'
    }

    It 'fails delivery early when the App key is empty' {
        $script = Join-Path $root 'scripts/Invoke-TerraformPublicationWorkflow.ps1'
        $output = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -Command @"
`$env:AVM_APP_PRIVATE_KEY = ''
& '$script' -Phase deliver
"@ 2>&1
        $LASTEXITCODE | Should -Not -Be 0
        ($output -join "`n") | Should -Match 'AVM_APP_PRIVATE_KEY is empty; pass the avm environment secret'
    }
}