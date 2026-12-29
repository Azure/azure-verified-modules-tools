#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

Describe 'terraform-module reusable workflow' {
    BeforeAll {
        $script:workflowPath = Join-Path $PSScriptRoot '..' '..' '..' '..' '.github' 'workflows' 'terraform-module.yml'
        $script:workflow = Get-Content -LiteralPath $script:workflowPath -Raw
        $modulePath = Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'Avm.Authoring' 'Avm.Authoring.psd1'
        $module = Import-Module $modulePath -Force -PassThru
        $null = & $module { Import-AvmPowerShellModule -Name powershell-yaml -Global }
        $script:definition = ConvertFrom-Yaml $script:workflow
        $script:monorepoPath = Join-Path (Split-Path $script:workflowPath -Parent) 'terraform-monorepo-module.yml'
        $monorepo = ConvertFrom-Yaml (Get-Content -LiteralPath $script:monorepoPath -Raw)
        $validateStep = @($monorepo.jobs['validate-inputs'].steps |
                Where-Object { $_.name -ceq 'Validate trusted module identity' })[0]
        $script:validateInputScript = [scriptblock]::Create([string]$validateStep.run)

        $jobMatch = [regex]::Match($script:workflow, '(?ms)^  e2e-test:\r?\n.*?(?=^  [A-Za-z][\w-]*:\r?\n|\z)')
        if (-not $jobMatch.Success) { throw 'Could not isolate the e2e-test job block.' }
        $script:e2eJob = $jobMatch.Value
        $discoveryMatch = [regex]::Match($script:workflow, '(?ms)^  discover-examples:\r?\n.*?(?=^  [A-Za-z][\w-]*:\r?\n|\z)')
        if (-not $discoveryMatch.Success) { throw 'Could not isolate the discover-examples job block.' }
        $script:discoveryJob = $discoveryMatch.Value
    }

    It 'generates the monorepo workflows from the standalone runtime without drift' {
        & (Join-Path $PSScriptRoot '..' '..' '..' '..' 'build' 'Update-TerraformMonorepoWorkflows.ps1') -Check
    }

    It 'keeps workflow-only vars and secrets contexts out of composite actions' {
        $actions = Join-Path $PSScriptRoot '..' '..' '..' '..' '.github' 'actions'
        foreach ($file in Get-ChildItem -LiteralPath $actions -Filter action.yml -File -Recurse) {
            Get-Content -LiteralPath $file.FullName -Raw |
                Should -Not -Match '\$\{\{(?:(?!\}\})[\s\S])*\b(?:vars|secrets)\s*\.' -Because $file.FullName
        }
    }

    It 'reads the caller client-ID input before metadata-only routing can filter the selected modules' {
        $actions = Join-Path (Split-Path (Split-Path $script:workflowPath)) 'actions'
        $initializer = ConvertFrom-Yaml (Get-Content -LiteralPath (Join-Path $actions 'terraform-pr-check-initializer' 'action.yml') -Raw)
        $step = $initializer.runs.steps | Where-Object { $_['id'] -ceq 'initialize' }
        $step.env.MODULE_CLIENT_IDS | Should -BeExactly '${{ inputs.module-client-ids }}'
        $step.run | Should -Match '(?s)\$mapping = if.+Get-AvmWorkflowModuleIdentityMap.+\$selected = @\('
    }

    It 'binds the child to the same protected validation before downloading or authenticating' {
        $path = Join-Path (Split-Path $script:workflowPath -Parent) 'terraform-monorepo-e2e.yml'
        $child = (ConvertFrom-Yaml (Get-Content -LiteralPath $path -Raw)).jobs['e2e-test']
        $child.steps[0].with.ref | Should -BeExactly '${{ github.sha }}'
        $child.steps[1].with.ref | Should -BeExactly '${{ job.workflow_sha }}'
        $child.steps[2].run.Trim() | Should -BeExactly $script:validateInputScript.ToString().Trim()
        ($child.steps | Where-Object name -EQ 'Download prepared authoring runtime').with.name |
            Should -BeExactly '${{ inputs.authoringArtifact }}'
        @($child.steps[0..2] | Where-Object { $_['uses'] -like 'azure/login*' }) | Should -HaveCount 0
    }

    It 'passes the subscription ID as a local step output without adding masks' {
        $script:workflow | Should -Match '"subscriptionId=\$\(\$chosen\.id\)"'
        $script:workflow | Should -Not -Match '::add-mask::'
    }

    It 'passes only shuffled indices between jobs so GitHub cannot suppress the secret pool' {
        $script:workflow | Should -Match 'subscriptionOrder:\s*\$\{\{ steps\.pick\.outputs\.subscriptionOrder \}\}'
        $script:workflow | Should -Not -Match 'needs\.subscriptions\.outputs\.subscription(?:Id|Ids|Name)\b'
        ([regex]::Matches($script:workflow, 'run: \*select-test-subscription')).Count | Should -Be 5
    }

    It 'discovers e2e examples with the machine-readable list surface' {
        $script:workflow | Should -Match 'avm -SkipModuleVersionCheck test e2e --list'
        $script:workflow | Should -Match 'examples:\s*\$\{\{ steps\.list\.outputs\.examples \}\}'
        $script:workflow | Should -Match 'hasExamples:\s*\$\{\{ steps\.list\.outputs\.hasExamples \}\}'
    }

    It 'validates reviewed metadata only at the exact approved checkout' {
        $root = Join-Path $TestDrive ('approved-metadata-' + [guid]::NewGuid().ToString('N'))
        $module = Join-Path $root 'tf' 'ptn' 'example-repo'
        New-Item -ItemType Directory -Path $module -Force | Out-Null
        & git -C $root init --quiet -b main
        & git -C $root config user.name 'AVM Workflow Tests'
        & git -C $root config user.email 'avm-workflow-tests@example.invalid'
        @'
{
  "moduleId": "avm-ptn-other",
  "moduleDisplayName": "Other",
  "moduleDescription": "Other.",
  "canonicalType": "example/other",
  "owners": []
}
'@ | Set-Content -LiteralPath (Join-Path $module 'metadata.json') -Encoding utf8NoBOM
        & git -C $root add --all
        & git -C $root commit --quiet -m 'Merge checkout metadata'
        $mergeSha = (& git -C $root rev-parse HEAD).Trim()
        New-Item -ItemType Directory -Path $module -Force | Out-Null
        @'
{
  "$schema": "https://raw.githubusercontent.com/Azure/azure-verified-modules-tools/main/src/Avm.Authoring/Resources/Schemas/v1/avm-module-metadata.schema.json",
  "moduleId": "avm-ptn-example-repo",
  "repository": "Azure/terraform-azurerm-avm-ptn-example-repo",
  "moduleDisplayName": "Example",
  "moduleDescription": "Example.",
  "canonicalType": "example/repository",
  "telemetryIdPrefix": "46d3xtrf.ptn.a1b2c3d",
  "owners": []
}
'@ | Set-Content -LiteralPath (Join-Path $module 'metadata.json') -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $module 'main.tf') -Value 'terraform {}' -Encoding utf8NoBOM
        & git -C $root add --all
        & git -C $root commit --quiet -m 'Approved checkout metadata'
        $approvedSha = (& git -C $root rev-parse HEAD).Trim()
        $toolsRoot = Join-Path $root '.avm-tools'
        $configRoot = Join-Path $toolsRoot 'repository-management' 'repository-config'
        New-Item -ItemType Directory -Path $configRoot -Force | Out-Null
        & git -C $toolsRoot init --quiet -b main
        & git -C $toolsRoot config user.name 'AVM Workflow Tests'
        & git -C $toolsRoot config user.email 'avm-workflow-tests@example.invalid'
        @{
            terraformMonorepo = @{
                repository = 'Azure/avm'
                repositoryId = 1480483029
                ownerId = 6844498
                defaultBranch = 'main'
                requiredCheck = 'Report check status'
            }
            repositoryGroups = @()
        } | ConvertTo-Json -Depth 10 |
            Set-Content -LiteralPath (Join-Path $configRoot 'config.json') `
                -Encoding utf8NoBOM
        & git -C $toolsRoot add --all
        & git -C $toolsRoot commit --quiet -m 'Protected config'
        $toolsSha = (& git -C $toolsRoot rev-parse HEAD).Trim()

        Mock Import-Module { Get-Module Avm.Authoring }
        $previousWorkspace = $env:GITHUB_WORKSPACE
        $previousRepository = $env:GITHUB_REPOSITORY
        try {
            $env:GITHUB_WORKSPACE = $root
            $env:GITHUB_REPOSITORY = 'Azure/avm'
            $env:MODULE_ID = 'avm-ptn-example-repo'
            $env:MODULE_PATH = 'tf/ptn/example-repo'
            $env:MODULE_TYPE = 'ptn'
            $env:APPROVED_MODULE_SHA = $approvedSha
            $env:EVENT_TARGET_SHA = $approvedSha
            $env:TOOLS_REF = $toolsSha
            $env:WORKFLOW_SHA = $toolsSha
            $env:ENVIRONMENT_NAME = 'avm-validation'
            $env:REPOSITORY_ID = '1480483029'
            $env:EVENT_ALLOWED = 'true'
            $env:CREDENTIALS_ALLOWED = 'false'
            $env:AUTHORING_ARTIFACT = 'avm-authoring-' + ('a' * 32)
            Push-Location $root
            try {
                { & $script:validateInputScript } | Should -Not -Throw
                $env:AUTHORING_ARTIFACT = ''
                { & $script:validateInputScript } | Should -Throw '*initializer authoring artifact*'
                $env:AUTHORING_ARTIFACT = 'avm-authoring-' + ('a' * 32)
                $env:WORKFLOW_SHA = '0' * 40
                { & $script:validateInputScript } | Should -Throw '*exact protected Tools SHA*'
                $env:WORKFLOW_SHA = $toolsSha
                $env:CREDENTIALS_ALLOWED = 'true'
                $identityVariables = @{
                    MODULE_CLIENT_IDS = '{"tf/ptn/other":"00000000-0000-4000-8000-000000000003"}'
                    TENANT_ID = '00000000-0000-4000-8000-000000000002'
                    GITHUB_OUTPUT = Join-Path $TestDrive 'terraform-identity-output'
                }
                $previousIdentity = @{}
                foreach ($name in $identityVariables.Keys) {
                    $previousIdentity[$name] = [Environment]::GetEnvironmentVariable($name)
                    Set-Item "Env:$name" $identityVariables[$name]
                }
                try {
                    { & $script:validateInputScript } | Should -Throw '*TEST_CLIENT_IDS has no entry*'
                    $env:MODULE_CLIENT_IDS = '{"tf/ptn/example-repo":"invalid"}'
                    { & $script:validateInputScript } | Should -Throw '*nonempty client GUIDs*'
                    $env:MODULE_CLIENT_IDS = '{"tf/ptn/example-repo":"00000000-0000-4000-8000-000000000001"}'
                    { & $script:validateInputScript } | Should -Not -Throw
                    Get-Content $env:GITHUB_OUTPUT | Should -Contain 'clientId=00000000-0000-4000-8000-000000000001'
                    $env:ENVIRONMENT_NAME = 'tf-avm-ptn-example-repo'
                    { & $script:validateInputScript } | Should -Throw '*require the avm-validation environment*'
                }
                finally {
                    foreach ($name in $previousIdentity.Keys) {
                        [Environment]::SetEnvironmentVariable($name, ($previousIdentity[$name] ?? [NullString]::Value))
                    }
                }
                & git checkout --quiet $mergeSha
                { & $script:validateInputScript } | Should -Throw '*exact approved caller merge SHA*'
            }
            finally {
                Pop-Location
            }
        }
        finally {
            if ($null -eq $previousWorkspace) {
                Remove-Item Env:GITHUB_WORKSPACE -ErrorAction SilentlyContinue
            }
            else {
                $env:GITHUB_WORKSPACE = $previousWorkspace
            }
            if ($null -eq $previousRepository) {
                Remove-Item Env:GITHUB_REPOSITORY -ErrorAction SilentlyContinue
            }
            else {
                $env:GITHUB_REPOSITORY = $previousRepository
            }
            foreach ($name in @(
                    'MODULE_ID', 'MODULE_PATH', 'MODULE_TYPE',
                    'APPROVED_MODULE_SHA', 'EVENT_TARGET_SHA', 'TOOLS_REF', 'WORKFLOW_SHA',
                    'ENVIRONMENT_NAME', 'REPOSITORY_ID', 'EVENT_ALLOWED', 'CREDENTIALS_ALLOWED', 'AUTHORING_ARTIFACT'
                )) {
                Remove-Item "Env:$name" -ErrorAction SilentlyContinue
            }
        }
    }

    It 'fans e2e out across a per-example matrix that does not fail fast' {
        $script:workflow | Should -Match 'fail-fast:\s*false'
        $script:workflow | Should -Match 'testCase:\s*\$\{\{ fromJson\(needs\.select-e2e-tests\.outputs\.deploymentMatrix\) \}\}'
        $script:workflow | Should -Match "E2E test \(\$\{\{ matrix\.testCase\.IsRequired && 'required' \|\| 'optional' \}\}\): \$\{\{ matrix\.testCase\.Name \}\} - \$\{\{ matrix\.testCase\.SubscriptionName \}\}"
        $script:workflow | Should -Match 'avm -SkipModuleVersionCheck test e2e --example'
    }

    It 'cleans up initialized Terraform state after cancellation in standalone and monorepo workflows' {
        foreach ($path in @(
                $script:workflowPath,
                (Join-Path (Split-Path $script:workflowPath -Parent) 'terraform-monorepo-e2e.yml')
            )) {
            $job = (ConvertFrom-Yaml (Get-Content -LiteralPath $path -Raw)).jobs['e2e-test']
            $e2e = @($job.steps | Where-Object { $_['id'] -ceq 'e2e' })[0]
            $e2eAuth = @($job.steps | Where-Object { $_['id'] -ceq 'e2e-auth' })[0]
            $auth = @($job.steps | Where-Object { $_['id'] -ceq 'cancel-auth' })[0]
            $cleanup = @($job.steps | Where-Object { $_['name'] -ceq 'Clean up Terraform E2E after cancellation' })[0]
            $e2e.env.AVM_TEST_MODULE_PATH | Should -Not -BeNullOrEmpty
            $e2eAuth.uses | Should -Match '^azure/login@'
            $e2eAuth.Contains('if') | Should -BeFalse
            $auth.if | Should -Match 'always\(\)'
            $auth.if | Should -Match 'cancelled\(\)'
            $auth.uses | Should -Match '^azure/login@'
            $cleanup.if | Should -Match 'always\(\)'
            $cleanup.if | Should -Match 'cancelled\(\)'
            $cleanup.if | Should -Match "steps\.cancel-auth\.outcome == 'success'"
            $cleanup.'timeout-minutes' | Should -Be 20
            $cleanup.run | Should -Match '--phase Cleanup'
        }
    }

    It 'skips the e2e matrix when no runnable examples were discovered' {
        $script:e2eJob | Should -Match "needs\.select-e2e-tests\.outputs\.deploymentMatrix != '\[\]'"
    }

    It 'keeps the whole e2e matrix dependent on successful discovery' {
        $script:definition.jobs['e2e-test'].needs | Should -Contain 'discover-examples'
        $script:definition.jobs['e2e-test'].needs | Should -Contain 'select-e2e-tests'
        $script:e2eJob | Should -Not -Match '(?m)^    if:.*(?:always\(\)|cancelled\(\)|failure\(\))|continue-on-error:'
        $script:discoveryJob | Should -Not -Match 'continue-on-error:'
    }

    It 'does not request environment approvals or OIDC for example discovery' {
        $script:discoveryJob | Should -Not -Match '(?m)^    environment:|strategy:|id-token:'
    }

    It 'executes the subscription index assigned before matrix fan-out' {
        $script:e2eJob | Should -Match 'JOB_INDEX:\s*\$\{\{ matrix\.testCase\.SubscriptionIndex \}\}'
        $script:workflow | Should -Match '\$subs\[\$jobIndex % \$subs\.Count\]'
    }

    It 'keeps the single-subscription fallback path for the matrix legs' {
        $script:e2eJob | Should -Match 'FALLBACK_SUBSCRIPTION_ID_SECRET:\s*\$\{\{ secrets\.ARM_SUBSCRIPTION_ID \}\}'
        $script:e2eJob | Should -Match 'FALLBACK_SUBSCRIPTION_ID_VAR:\s*\$\{\{ vars\.ARM_SUBSCRIPTION_ID \}\}'
    }

    It 'no longer lists per-example e2e targeting as a divergence' {
        $script:workflow | Should -Not -Match 'has no per-example targeting'
    }
}


Describe 'Terraform monorepo PR classification' {
    BeforeAll {
        $script:repoRoot = (Resolve-Path (
                Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
        $module = Import-Module (Join-Path $script:repoRoot `
                'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force -PassThru
        $script:classificationModule = $module
        $null = & $module { Import-AvmPowerShellModule -Name powershell-yaml -Global }
        $script:initializer = ConvertFrom-Yaml (Get-Content -LiteralPath (
                Join-Path $script:repoRoot '.github' 'actions' 'terraform-pr-check-initializer' 'action.yml') -Raw)
        $script:initializeScript = [scriptblock]::Create(
            ($script:initializer.runs.steps | Where-Object { $_['id'] -ceq 'initialize' }).run)
        $readme = Get-Content -Raw -LiteralPath (Join-Path $script:repoRoot 'repository-management' 'repository-sync' 'README.md')
        $script:caller = ConvertFrom-Yaml ([regex]::Match($readme, '(?ms)^```yaml\n(name: "\.Module - PR Check"\n.*?)^```').Groups[1].Value)
        $script:upgradeCaller = ConvertFrom-Yaml ([regex]::Match($readme, '(?ms)^```yaml\n(name: "\.Module - Upgrade Test"\n.*?)^```').Groups[1].Value)
        $script:runtimes = @{}
        foreach ($name in @('terraform-module.yml', 'terraform-monorepo-module.yml', 'terraform-monorepo-e2e.yml', 'terraform-monorepo-upgrade.yml')) {
            $workflow = Join-Path $script:repoRoot '.github' 'workflows' $name
            $script:runtimes[$name] = (ConvertFrom-Yaml (Get-Content -Raw -LiteralPath $workflow)).jobs
        }

        function Invoke-TerraformGraphFixture {
            param(
                [hashtable] $InitializeOutputs,
                [hashtable] $JobOutputs,
                [string] $FailingJob,
                [string] $Action = 'synchronize',
                [string] $Label,
                [string[]] $Labels = @(),
                [string] $Head,
                [switch] $Fork,
                [switch] $Standalone,
                [switch] $Child,
                [switch] $Upgrade,
                [switch] $OtherRepository
            )
            $caller = if ($Upgrade) { $script:upgradeCaller } else { $script:caller }
            $definitions = [ordered]@{ caller = $caller.jobs }
            foreach ($name in $script:runtimes.Keys) { $definitions[$name] = $script:runtimes[$name] }
            $graphs = @{}
            foreach ($name in $definitions.Keys) {
                $graph = [ordered]@{}
                foreach ($id in $definitions[$name].Keys) {
                    $graph[$id] = @{}
                    foreach ($property in @('name', 'needs', 'if', 'uses', 'with', 'strategy')) {
                        if ($definitions[$name][$id].Contains($property)) {
                            $graph[$id][$property] = $definitions[$name][$id][$property]
                        }
                    }
                }
                $graphs[$name] = $graph
            }
            $fixture = @{
                graphs = $graphs
                events = $caller.on.pull_request.types
                action = $Action
                label = $Label
                labels = $Labels
                head = $Head
                output = $JobOutputs
                initialize = $InitializeOutputs
                failingJob = $FailingJob
                fork = $Fork.IsPresent
                standalone = $Standalone.IsPresent
                child = $Child.IsPresent
                otherRepository = $OtherRepository.IsPresent
            }
            # Evaluate the conditions and matrix expressions used by these workflows, not the job payloads.
            $runner = @'
const { graphs, events, action, label, labels, head, output, initialize, failingJob, fork, standalone, child, otherRepository } = JSON.parse(process.env.AVM_GRAPH_FIXTURE);
const repository = standalone || otherRepository ? 'Azure/terraform-azurerm-avm-ptn-example' : 'Azure/avm';
const github = {
  repository,
  event_name: 'pull_request',
  event: { action, label: { name: label }, repository: { fork: false, name: standalone ? 'terraform-azurerm-avm-ptn-example' : 'avm' },
    pull_request: { labels: labels.map(name => ({ name })), head: { sha: head, repo: { fork, id: fork ? 2 : 1, full_name: fork ? 'someone/fork' : repository } },
      base: { repo: { id: 1 } } } },
};
const checks = [];
const legs = [];
const expressionPattern = /\$\{\{\s*([\s\S]*?)\s*\}\}/g;
const execute = (graph, prefix = '', path = '', inputs = {}) => {
  const states = {};
  const run = id => {
    if (states[id]) return states[id];
    const job = graph[id];
    const ids = [].concat(job.needs || []);
    const dependencies = ids.map(run);
    const needs = Object.fromEntries(ids.map((id, i) => [id, dependencies[i]]));
    const failure = () => dependencies.some(dep => dep.failure);
    const cancelled = () => dependencies.some(dep => dep.cancelled);
    const success = () => dependencies.every(dep => !dep.blocked);
    const evaluate = (source, matrix = {}) => {
      const text = source.replace(/needs\.([\w-]+)\./g, "needs['$1'].").replace(/\.\*\.(\w+)/g, '.map(item => item.$1)');
      return Function('github', 'matrix', 'needs', 'inputs', 'fromJSON', 'fromJson', 'contains',
        'success', 'failure', 'cancelled', 'always', `return (${text})`)(
          github, matrix, needs, inputs, JSON.parse, JSON.parse, (list, item) => list.includes(item),
          success, failure, cancelled, () => true);
    };
    const materialize = (text, matrix) => {
      const matches = [...text.matchAll(expressionPattern)];
      if (matches.length === 1 && matches[0][0] === text) return evaluate(matches[0][1], matrix);
      return text.replace(expressionPattern, (_, expr) => evaluate(expr, matrix));
    };
    const state = (result, outputs = {}) => ({ result, outputs,
      failure: result === 'failure' || failure(), cancelled: result === 'cancelled' || cancelled(),
      blocked: result !== 'success' || !success() });
    const condition = job.if || 'true';
    if ((!/\b(success|failure|cancelled|always)\s*\(/.test(condition) && !success()) || !evaluate(condition)) {
      return states[id] = state('skipped');
    }
    const definition = job.strategy?.matrix;
    let rows;
    try {
      rows = typeof definition === 'string' ? materialize(definition).include :
        definition ? materialize(definition.testCase).map(testCase => ({ testCase })) : [{}];
    } catch (error) {
      if (!(error instanceof SyntaxError)) throw error;
      return states[id] = state('failure');
    }
    const results = rows.map(matrix => {
      const name = prefix + materialize(job.name || id, matrix);
      if (job.uses?.includes('terraform-') && job.uses.includes('/workflows/')) {
        const filename = job.uses.split('/').at(-1).split('@')[0];
        const passed = Object.fromEntries(Object.entries(job.with).map(([key, value]) => [key, materialize(value, matrix)]));
        if (filename === 'terraform-monorepo-e2e.yml') legs.push(passed);
        return execute(graphs[filename], `${name} / `, matrix.modulePath || path, passed).result;
      }
      if (job.uses?.includes('authoring-bootstrap.yml')) {
        checks.push({ name: `${name} / Resolve and prepare Avm.Authoring`, result: 'success' });
        return 'success';
      }
      const failingCase = matrix.testCase?.Name ?? inputs.exampleName;
      const firstModule = !path || path === initialize?.firstModule;
      const result = id === 'module-gate' && failure() ||
        (firstModule && (failingJob === id || failingJob === `${id}:${failingCase}`)) ? 'failure' : 'success';
      checks.push({ name, result });
      return result;
    });
    return states[id] = state(results.includes('failure') ? 'failure' : 'success',
      id === 'initialize' ? initialize : (output[id] || {}));
  };
  Object.keys(graph).forEach(run);
  return { result: Object.values(states).some(job => job.result === 'failure') ? 'failure' : 'success', states };
};
const graph = standalone ? graphs['terraform-module.yml'] : child ? graphs['terraform-monorepo-e2e.yml'] : graphs.caller;
const result = standalone || child || events.includes(action) ?
  execute(graph, standalone ? 'run managed workflow / ' : '', '',
    { requiredExample: true, exampleName: 'default', subscriptionName: 'test' }) : null;
console.log(JSON.stringify({ ...result, checks, legs, head }));
'@
            $process = & $script:classificationModule {
                param($Node, $Runner, $Fixture)
                Invoke-AvmProcess -FilePath $Node -ArgumentList @('-e', $Runner) `
                    -EnvVars @{ AVM_GRAPH_FIXTURE = $Fixture } -IgnoreExitCode -Label 'Evaluate Terraform workflow graph'
            } (Get-Command node -CommandType Application).Source $runner (ConvertTo-Json $fixture -Depth 12 -Compress)
            $process.ExitCode | Should -Be 0 -Because $process.StdErr
            return $process.StdOut | ConvertFrom-Json -AsHashtable
        }

        function New-TerraformPrClassificationFixture {
            param(
                [Parameter(Mandatory)] [string[]] $Files,
                [string[]] $Labels = @('patch'),
                [string[]] $BaseFiles = @(),
                [string] $BaseTag = '',
                [int] $ManualModuleCount = 0,
                [string[]] $ModuleNames = @('example-repo'),
                [switch] $Credentialed
            )

            if ($BaseTag) {
                & git -C $script:fixtureRoot tag $BaseTag $script:baseCommit
            }
            foreach ($path in $Files) {
                $file = Join-Path $script:fixtureRoot $path
                $null = New-Item -ItemType Directory -Path (Split-Path $file -Parent) -Force
                Set-Content -LiteralPath $file -Value 'terraform {}' -Encoding utf8NoBOM
            }
            $modules = @()
            if (@($Files -like 'tf/*').Count -gt 0) {
                $modules = $ModuleNames
            }
            if ($ManualModuleCount -gt 0) {
                $modules = @(1..$ManualModuleCount | ForEach-Object { "example-$_" })
            }
            foreach ($name in $modules) {
                $moduleRoot = Join-Path $script:fixtureRoot 'tf' 'ptn' $name
                $null = New-Item -ItemType Directory -Path $moduleRoot -Force
                @{
                    '$schema' = 'https://raw.githubusercontent.com/Azure/azure-verified-modules-tools/main/src/Avm.Authoring/Resources/Schemas/v1/avm-module-metadata.schema.json'
                    moduleId = "avm-ptn-$name"
                    repository = "Azure/terraform-azurerm-avm-ptn-$name"
                    moduleDisplayName = 'Example'
                    moduleDescription = 'Example.'
                    canonicalType = 'example/repository'
                    telemetryIdPrefix = '46d3xtrf.ptn.a1b2c3d'
                    owners = @()
                } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $moduleRoot 'metadata.json') -Encoding utf8NoBOM
            }
            & git -C $script:fixtureRoot add --all
            & git -C $script:fixtureRoot commit --quiet -m 'fix(example): module change'
            $headCommit = (& git -C $script:fixtureRoot rev-parse HEAD).Trim()
            & git -C $script:fixtureRoot switch --quiet main
            foreach ($path in $BaseFiles) {
                $file = Join-Path $script:fixtureRoot $path
                $null = New-Item -ItemType Directory -Path (Split-Path $file -Parent) -Force
                Set-Content -LiteralPath $file -Value 'terraform {}' -Encoding utf8NoBOM
            }
            if ($BaseFiles.Count -gt 0) {
                & git -C $script:fixtureRoot add --all
                & git -C $script:fixtureRoot commit --quiet -m 'advance base'
            }
            $prBaseCommit = (& git -C $script:fixtureRoot rev-parse HEAD).Trim()
            & git -C $script:fixtureRoot merge --quiet --no-ff fixture-head -m 'merge fixture'
            $targetCommit = (& git -C $script:fixtureRoot rev-parse HEAD).Trim()

            $configRoot = Join-Path $script:toolsRoot `
                'repository-management' 'repository-config'
            $null = New-Item -ItemType Directory -Path $configRoot -Force
            & git -C $script:toolsRoot init --quiet -b main
            & git -C $script:toolsRoot config user.name 'AVM Workflow Tests'
            & git -C $script:toolsRoot config user.email 'avm-workflow-tests@example.invalid'
            $clientIds = @{}
            if ($Credentialed) {
                foreach ($name in $modules) { $clientIds["tf/ptn/$name"] = [guid]::NewGuid().ToString() }
            }
            @{
                terraformMonorepo = @{
                    repository = 'Azure/avm'
                    repositoryId = 1480483029
                    defaultBranch = 'main'
                    requiredCheck = 'Report check status'
                }
                repositoryGroups = @()
            } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (
                Join-Path $configRoot 'config.json') -Encoding utf8NoBOM
            & git -C $script:toolsRoot add --all
            & git -C $script:toolsRoot commit --quiet -m 'tools fixture'
            $toolsRef = (& git -C $script:toolsRoot rev-parse HEAD).Trim()

            Mock Import-Module {}

            $env:EVENT_NAME = 'pull_request'
            $env:GITHUB_REPOSITORY = 'Azure/avm'
            $env:GITHUB_REPOSITORY_ID = '1480483029'
            $env:GITHUB_ACTION_PATH = Join-Path $script:repoRoot '.github' 'actions' 'terraform-pr-check-initializer'
            $env:GITHUB_WORKSPACE = $script:fixtureRoot
            $env:GITHUB_OUTPUT = Join-Path $script:fixtureRoot 'github-output'
            $env:GITHUB_STEP_SUMMARY = Join-Path $script:fixtureRoot 'summary'
            $env:MODULE_PATHS = ''
            $env:PR_HEAD = $headCommit
            $env:PR_BASE = $prBaseCommit
            $env:PR_LABELS = (ConvertTo-Json -InputObject @($Labels) -Compress)
            $env:PR_TITLE = 'fix(example): module change'
            $env:PR_BODY = ''
            $env:CREDENTIALS_ALLOWED = $Credentialed.IsPresent.ToString().ToLowerInvariant()
            $env:MODULE_CLIENT_IDS = ConvertTo-Json -InputObject $clientIds -Compress
            $env:TARGET_COMMIT = $targetCommit
            $env:TOOLS_REF = $toolsRef
            $env:REPOSITORY_ID = '1480483029'
            if ($ManualModuleCount -gt 0) {
                $env:EVENT_NAME = 'workflow_dispatch'
                $env:MODULE_PATHS = ($modules | ForEach-Object { "tf/ptn/$_" }) -join ','
            }
            Push-Location $script:fixtureRoot
        }
    }

    BeforeEach {
        $script:fixtureRoot = Join-Path $TestDrive (
            'terraform-pr-' + [guid]::NewGuid().ToString('N'))
        $script:toolsRoot = Join-Path $script:fixtureRoot '.avm-tools'
        $null = New-Item -ItemType Directory -Path $script:fixtureRoot -Force
        & git -C $script:fixtureRoot init --quiet -b main
        & git -C $script:fixtureRoot config user.name 'AVM Workflow Tests'
        & git -C $script:fixtureRoot config user.email 'avm-workflow-tests@example.invalid'
        Set-Content -LiteralPath (Join-Path $script:fixtureRoot 'README.md') `
            -Value 'fixture' -Encoding utf8NoBOM
        & git -C $script:fixtureRoot add --all
        & git -C $script:fixtureRoot commit --quiet -m 'base'
        $script:baseCommit = (& git -C $script:fixtureRoot rev-parse HEAD).Trim()
        & git -C $script:fixtureRoot switch --quiet -c fixture-head

        $script:previousEnvironment = @{}
        foreach ($name in @(
                'EVENT_NAME', 'GITHUB_REPOSITORY', 'GITHUB_REPOSITORY_ID', 'GITHUB_ACTION_PATH',
                'GITHUB_WORKSPACE', 'GITHUB_OUTPUT', 'GITHUB_STEP_SUMMARY',
                'MODULE_PATHS', 'PR_HEAD', 'PR_BASE', 'PR_LABELS', 'PR_TITLE',
                'PR_BODY', 'TARGET_COMMIT', 'TOOLS_REF', 'REPOSITORY_ID', 'CREDENTIALS_ALLOWED', 'MODULE_CLIENT_IDS'
            )) {
            $script:previousEnvironment[$name] =
                [Environment]::GetEnvironmentVariable($name)
        }
    }

    AfterEach {
        if (Get-Location | Where-Object Path -EQ $script:fixtureRoot) {
            Pop-Location
        }
        foreach ($name in $script:previousEnvironment.Keys) {
            $value = $script:previousEnvironment[$name]
            [Environment]::SetEnvironmentVariable(
                $name, ($null -eq $value ? [NullString]::Value : $value), 'Process')
        }
    }

    It 'rejects a valid module change accompanied by a root missing metadata' {
        New-TerraformPrClassificationFixture -Files @(
            'tf/ptn/example-repo/main.tf',
            'tf/ptn/unmapped/main.tf'
        )

        { & $script:initializeScript } |
            Should -Throw '*outside a metadata-declared module*'
    }

    It 'selects a module independently of its <Case> bump labels' -ForEach @(
        @{ Case = 'missing'; Labels = @() }
        @{ Case = 'multiple'; Labels = @('major', 'patch') }
    ) {
        New-TerraformPrClassificationFixture `
            -Files @('tf/ptn/example-repo/main.tf') `
            -Labels ($Labels + 'PR: Run Required E2E Tests')

        & $script:initializeScript
        $outputs = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData
        $outputs.hasModules | Should -BeExactly 'true'
        $outputs.requiredRequested | Should -BeExactly 'true'
    }

    It 'exports a deliberate empty matrix and the exact execution target through composite outputs' {
        New-TerraformPrClassificationFixture -Files @('README.md') -Labels @()

        & $script:initializeScript
        $outputs = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData
        $published = @{}
        foreach ($name in @('hasModules', 'moduleMatrix', 'targetCommit')) {
            $script:initializer.outputs[$name].value -cmatch '^\$\{\{ steps\.initialize\.outputs\.(\w+) \}\}$' |
                Should -BeTrue
            $published[$name] = $outputs[$Matches[1]]
        }
        $published.hasModules | Should -BeExactly 'false'
        (ConvertFrom-Json $published.moduleMatrix).include | Should -HaveCount 0
        $published.targetCommit | Should -BeExactly ((& git rev-parse HEAD).Trim())
        $published.targetCommit | Should -Not -Be $env:PR_HEAD
    }

    It 'validates metadata-only changes without scheduling module checks' {
        New-TerraformPrClassificationFixture -Files @('tf/ptn/example-repo/main.tf') -Labels @()
        $env:PR_BASE = (& git rev-parse HEAD).Trim()
        & git switch --quiet -c metadata-only
        $metadataPath = Join-Path $script:fixtureRoot 'tf' 'ptn' 'example-repo' 'metadata.json'
        $metadata = Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json -AsHashtable
        $metadata.owners += 'metadata-owner'
        $metadata | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $metadataPath -Encoding utf8NoBOM
        & git add -- 'tf/ptn/example-repo/metadata.json'
        & git commit --quiet -m 'Update metadata'
        $env:PR_HEAD = (& git rev-parse HEAD).Trim()
        & git switch --quiet main
        & git merge --quiet --no-ff metadata-only -m 'Merge metadata'
        $env:TARGET_COMMIT = (& git rev-parse HEAD).Trim()

        & $script:initializeScript
        $outputs = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData
        $outputs.hasModules | Should -BeExactly 'false'
        @((ConvertFrom-Json $outputs.moduleMatrix).include) | Should -BeNullOrEmpty
    }

    It 'expands <Count> changed module groups with one aggregate and named required and optional E2E checks' -ForEach @(
        @{ Count = 1; Names = @('example-repo') }
        @{ Count = 2; Names = @('example-repo', 'second-repo') }
    ) {
        New-TerraformPrClassificationFixture -Files @($Names | ForEach-Object { "tf/ptn/$_/main.tf" }) `
            -ModuleNames $Names -Labels @('patch', 'PR: Run All E2E Tests') -Credentialed
        & $script:initializeScript
        $outputs = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData
        $outputs.requiredRequested | Should -BeExactly 'true'
        $outputs.optionalRequested | Should -BeExactly 'true'
        $outputs.authoringArtifact = 'avm-authoring-' + ('a' * 32)
        $outputs.firstModule = 'tf/ptn/example-repo'
        $jobOutputs = @{
            subscriptions = @{ subscriptionOrder = '0' }
            'discover-examples' = @{ requiredExamples = '["default"]'; runRequired = 'true'; runOptional = 'true' }
            'select-e2e-tests' = @{
                deploymentMatrix = '[{"Name":"default","SubscriptionName":"test","SubscriptionIndex":0,"IsRequired":true},{"Name":"private","SubscriptionName":"test","SubscriptionIndex":1,"IsRequired":false}]'
            }
        }
        $run = Invoke-TerraformGraphFixture -InitializeOutputs $outputs -JobOutputs $jobOutputs
        $run.result | Should -BeExactly 'success'
        $expected = @(
            'Initialize module checks'
            foreach ($name in $Names) {
                $prefix = "Module checks: tf/ptn/$name /"
                "$prefix Validate module context"
                "$prefix Select test subscription"
                "$prefix Unit tests"
                "$prefix PR check"
                "$prefix Integration tests"
                "$prefix Discover E2E tests"
                "$prefix Select E2E tests and subscriptions"
                "$prefix Run Required E2E test: default / E2E test (required): default - test"
                "$prefix Run Optional E2E test: private / E2E test (optional): private - test"
            }
            'Report check status'
        )
        ($run.checks.name | Sort-Object) | Should -Be ($expected | Sort-Object)
        $run.legs | Should -HaveCount ($Count * 2)
        foreach ($leg in $run.legs) {
            $leg.authoringArtifact | Should -BeExactly $outputs.authoringArtifact
            $leg.approvedModuleSha | Should -BeExactly $outputs.targetCommit
            $leg.environmentName | Should -BeExactly 'avm-validation'
            $leg.subscriptionOrder | Should -BeExactly '0'
        }
        $failed = Invoke-TerraformGraphFixture -InitializeOutputs $outputs -JobOutputs $jobOutputs -FailingJob 'e2e-test:default'
        $failed.states.check.result | Should -BeExactly 'failure'
        $failed.checks[-1].name | Should -BeExactly 'Report check status'
        $failed.checks[-1].result | Should -BeExactly 'failure'
        @($failed.checks | Where-Object result -EQ failure) | Should -HaveCount 2
    }

    It 'never starts a new module-check suite when <Label> is added or removed' -ForEach @(
        @{ Label = 'documentation' }
        @{ Label = 'patch' }
        @{ Label = 'PR: Run Required E2E Tests' }
    ) {
        foreach ($action in @('labeled', 'unlabeled', 'edited')) {
            foreach ($fork in @($false, $true)) {
                $run = Invoke-TerraformGraphFixture -Action $action -Label $Label -Fork:$fork
                $run.checks | Should -HaveCount 0
            }
        }
    }

    It 'blocks a module with required examples without authorization and does not launch its nested E2E' {
        New-TerraformPrClassificationFixture -Files @('tf/ptn/example-repo/main.tf') -Credentialed
        & $script:initializeScript
        $outputs = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData
        $outputs.authoringArtifact = 'avm-authoring-' + ('a' * 32)
        $outputs.firstModule = 'tf/ptn/example-repo'
        $jobOutputs = @{
            'discover-examples' = @{ requiredExamples = '["default"]'; runRequired = 'false'; runOptional = 'false' }
        }
        $select = $script:runtimes['terraform-monorepo-module.yml']['select-e2e-tests']
        $authorize = [scriptblock]::Create($select.steps[0].run)
        $previous = $env:RUN_REQUIRED
        try {
            $env:RUN_REQUIRED = $jobOutputs.'discover-examples'.runRequired
            { & $authorize } | Should -Throw '*Required E2E examples must run*'
            $env:RUN_REQUIRED = 'true'
            { & $authorize } | Should -Not -Throw
        }
        finally {
            $env:RUN_REQUIRED = $previous
        }
        $run = Invoke-TerraformGraphFixture -InitializeOutputs $outputs -JobOutputs $jobOutputs -FailingJob 'select-e2e-tests'
        $run.legs | Should -HaveCount 0
        $run.states.check.result | Should -BeExactly 'failure'
        ($run.checks | Where-Object name -EQ 'Module checks: tf/ptn/example-repo / Select E2E tests and subscriptions').result |
            Should -BeExactly 'failure'
        $run.checks[-1].result | Should -BeExactly 'failure'

        $jobOutputs.'discover-examples'.requiredExamples = '[]'
        $empty = Invoke-TerraformGraphFixture -InitializeOutputs $outputs -JobOutputs $jobOutputs -FailingJob 'select-e2e-tests'
        $empty.result | Should -BeExactly 'success'
        $empty.checks.name | Should -Not -Contain 'Module checks: tf/ptn/example-repo / Select E2E tests and subscriptions'

        $jobOutputs.'discover-examples'.requiredExamples = '["default"]'
        $jobOutputs.'discover-examples'.runRequired = 'true'
        $missingOutput = Invoke-TerraformGraphFixture -InitializeOutputs $outputs -JobOutputs $jobOutputs
        $missingOutput.states.check.result | Should -BeExactly 'failure'
        $missingOutput.legs | Should -HaveCount 0
    }

    It 'propagates <Job> failures without launching deployment after a failed prerequisite' -ForEach @(
        @{ Job = 'validate-inputs'; E2e = 0 }
        @{ Job = 'discover-examples'; E2e = 0 }
        @{ Job = 'integration-test'; E2e = 1 }
    ) {
        $outputs = @{
            hasModules = 'true'
            firstModule = 'tf/ptn/example-repo'
            moduleMatrix = '{"include":[{"moduleId":"avm-ptn-example-repo","modulePath":"tf/ptn/example-repo","moduleType":"ptn","environmentName":"avm-validation"}]}'
        }
        $jobOutputs = @{
            'discover-examples' = @{ requiredExamples = '["default"]'; runRequired = 'true'; runOptional = 'false' }
            'select-e2e-tests' = @{ deploymentMatrix = '[{"Name":"default","SubscriptionName":"test","SubscriptionIndex":0,"IsRequired":true}]' }
        }
        $run = Invoke-TerraformGraphFixture -InitializeOutputs $outputs -JobOutputs $jobOutputs -FailingJob $Job
        $run.legs | Should -HaveCount $E2e
        $run.states.check.result | Should -BeExactly 'failure'
        $run.checks[-1].result | Should -BeExactly 'failure'
    }

    It 'checks a fork statically before failing closed, without starting authenticated jobs' {
        New-TerraformPrClassificationFixture -Files @('tf/ptn/example-repo/main.tf')
        & $script:initializeScript
        $outputs = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData
        $outputs.firstModule = 'tf/ptn/example-repo'
        $forkJob = $script:runtimes['terraform-monorepo-module.yml']['pr-check-fork']
        $forkJob.steps[-2].name | Should -BeExactly 'Run PR check without policy'
        { & ([scriptblock]::Create($forkJob.steps[-1].run)) } | Should -Throw '*Fork checks cannot run authenticated validation*'
        $run = Invoke-TerraformGraphFixture -InitializeOutputs $outputs -JobOutputs @{} -FailingJob 'pr-check-fork' -Fork
        $expected = @(
            'Initialize module checks'
            'Module checks: tf/ptn/example-repo / Validate module context'
            'Module checks: tf/ptn/example-repo / Unit tests'
            'Module checks: tf/ptn/example-repo / PR check (fork)'
            'Module checks: tf/ptn/example-repo / Discover E2E tests'
            'Report check status'
        )
        ($run.checks.name | Sort-Object) | Should -Be ($expected | Sort-Object)
        $run.legs | Should -HaveCount 0
        $run.states.check.result | Should -BeExactly 'failure'
    }

    It 'keeps standalone bootstrap, direct E2E and the existing required check graph' {
        $jobOutputs = @{
            'discover-examples' = @{ runRequired = 'true'; runOptional = 'false' }
            'select-e2e-tests' = @{ deploymentMatrix = '[{"Name":"default","SubscriptionName":"test","SubscriptionIndex":0,"IsRequired":true}]' }
        }
        $run = Invoke-TerraformGraphFixture -JobOutputs $jobOutputs -Standalone
        $run.result | Should -BeExactly 'success'
        $run.legs | Should -HaveCount 0
        $expected = @(
                'Validate module context'
                'Prepare authoring runtime / Resolve and prepare Avm.Authoring'
                'Select test subscription'
                'Unit tests'
                'PR check'
                'Integration tests'
                'Discover E2E tests'
                'Select E2E tests and subscriptions'
                'E2E test (required): default - test'
                'Report check status'
            ) | ForEach-Object { "run managed workflow / $_" }
        ($run.checks.name | Sort-Object) | Should -Be ($expected | Sort-Object)
        $script:runtimes['terraform-module.yml']['e2e-test'].permissions.'id-token' | Should -BeExactly 'write'
        $script:runtimes['terraform-module.yml']['e2e-test']['uses'] | Should -BeNullOrEmpty
    }

    It 'starts the upgrade workflow only for the upgrade label on a same-repository pull request: <Case>' -ForEach @(
        @{ Case = 'label added'; Action = 'labeled'; Label = 'PR: Run Upgrade Tests'; Labels = @('PR: Run Upgrade Tests'); Fork = $false; Result = 'success' }
        @{ Case = 'push with the label'; Action = 'synchronize'; Label = ''; Labels = @('patch', 'PR: Run Upgrade Tests'); Fork = $false; Result = 'success' }
        @{ Case = 'push without the label'; Action = 'synchronize'; Label = ''; Labels = @('PR: Run All E2E Tests'); Fork = $false; Result = 'skipped' }
        @{ Case = 'another label added'; Action = 'labeled'; Label = 'patch'; Labels = @('patch', 'PR: Run Upgrade Tests'); Fork = $false; Result = 'skipped' }
        @{ Case = 'fork'; Action = 'labeled'; Label = 'PR: Run Upgrade Tests'; Labels = @('PR: Run Upgrade Tests'); Fork = $true; Result = 'skipped' }
    ) {
        $run = Invoke-TerraformGraphFixture -Upgrade -Action $Action -Label $Label -Labels $Labels -Fork:$Fork -JobOutputs @{} `
            -InitializeOutputs @{ hasModules = 'false'; moduleMatrix = '{"include":[]}' }
        $run.states.initialize.result | Should -BeExactly $Result
        $run.states.upgrade.result | Should -BeExactly 'skipped'
        $run.states.report.result | Should -BeExactly 'skipped'
    }

    It 'upgrades every changed module and reports them all, whatever the results' {
        $modules = @('tf/ptn/example-repo', 'tf/ptn/second-repo')
        $fixture = @{
            Upgrade = $true; Action = 'labeled'; Label = 'PR: Run Upgrade Tests'; Labels = @('PR: Run Upgrade Tests')
            InitializeOutputs = @{
                hasModules = 'true'; firstModule = $modules[0]; authoringArtifact = 'avm-authoring'; targetCommit = 'a' * 40
                moduleMatrix = ConvertTo-Json -Compress -Depth 5 -InputObject @{ include = @($modules | ForEach-Object {
                            @{ moduleId = "avm-ptn-$(Split-Path $_ -Leaf)"; modulePath = $_; moduleType = 'ptn'; environmentName = 'avm-validation' }
                        }) }
            }
            JobOutputs = @{ 'discover-upgrade-tests' = @{ upgradeMatrix = '[{"Name":"default","SubscriptionIndex":0}]' } }
        }
        $run = Invoke-TerraformGraphFixture @fixture -FailingJob 'upgrade-test:default'
        $run.states.upgrade.result | Should -BeExactly 'failure'
        $run.states.report.result | Should -BeExactly 'success'
        foreach ($module in $modules) {
            $run.checks.name | Should -Contain "Upgrade tests: $module / Upgrade test: default"
        }

        $fixture.JobOutputs.'discover-upgrade-tests'.upgradeMatrix = '[]'
        $nothing = Invoke-TerraformGraphFixture @fixture
        $nothing.states.upgrade.result | Should -BeExactly 'success'
        $nothing.states.report.result | Should -BeExactly 'success'
        @($nothing.checks.name -like '*Upgrade test:*') | Should -BeNullOrEmpty
    }

    It 'keeps the standalone required check independent of a requested upgrade test' {
        $jobOutputs = @{
            'discover-examples' = @{ requiredExamples = '[]'; runRequired = 'false'; runOptional = 'false'; runUpgrade = 'true' }
            'select-e2e-tests' = @{ deploymentMatrix = '[]' }
            'discover-upgrade-tests' = @{ upgradeMatrix = '[{"Name":"default","SubscriptionIndex":0}]' }
        }
        $run = Invoke-TerraformGraphFixture -JobOutputs $jobOutputs -Standalone -FailingJob 'upgrade-test:default'
        $run.states.'upgrade-test'.result | Should -BeExactly 'failure'
        $run.states.'upgrade-report'.result | Should -BeExactly 'success'
        $run.states.'module-gate'.result | Should -BeExactly 'success'
        $run.checks.name | Should -Contain 'run managed workflow / Upgrade test: default'

        $jobOutputs.'discover-examples'.runUpgrade = 'false'
        $unrequested = Invoke-TerraformGraphFixture -JobOutputs $jobOutputs -Standalone
        @($unrequested.checks.name -like '*upgrade test*') | Should -BeNullOrEmpty
    }

    It 'denies a standalone invocation of the E2E child from an inbound fork or another repository' {
        (Invoke-TerraformGraphFixture -JobOutputs @{} -Child -Fork).states.'e2e-test'.result |
            Should -BeExactly 'skipped'
        (Invoke-TerraformGraphFixture -JobOutputs @{} -Child -OtherRepository).states.'e2e-test'.result |
            Should -BeExactly 'skipped'
    }

    It 'does not let a deleted module root pass as an empty selection' {
        New-TerraformPrClassificationFixture -Files @('tf/ptn/example-repo/main.tf')
        $env:PR_BASE = $env:TARGET_COMMIT
        & git switch --quiet -c delete-module
        & git rm --quiet -r -- tf/ptn/example-repo
        & git commit --quiet -m 'fix: delete module'
        $env:PR_HEAD = (& git rev-parse HEAD).Trim()
        & git switch --quiet main
        & git merge --quiet --no-ff delete-module -m 'merge deletion'
        $env:TARGET_COMMIT = (& git rev-parse HEAD).Trim()

        { & $script:initializeScript } | Should -Throw '*has no valid root metadata*'
        Test-Path -LiteralPath $env:GITHUB_OUTPUT | Should -BeFalse
    }

    It 'selects a module without a migration row and ignores malformed metadata on the advanced base' {
        New-TerraformPrClassificationFixture `
            -Files @('tf/ptn/example-repo/main.tf') `
            -BaseFiles @('tf/ptn/unmapped/metadata.json')
        { & $script:initializeScript } | Should -Not -Throw
        $outputs = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw |
            ConvertFrom-StringData
        (@(ConvertFrom-Json $outputs.moduleMatrix).include.ModulePath) |
            Should -Be @('tf/ptn/example-repo')
        (@(ConvertFrom-Json $outputs.moduleMatrix).include[0].environmentName) |
            Should -BeNullOrEmpty
    }

    It 'still selects the module when title or notes fail their separate checks' {
        New-TerraformPrClassificationFixture `
            -Files @('tf/ptn/example-repo/main.tf')
        $env:PR_TITLE = 'Not a conventional title'
        $env:PR_BODY = "# Additional Release Notes`nOne.`n`n# Additional Release Notes`nTwo."
        & $script:initializeScript
        (Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData).hasModules | Should -BeExactly 'true'
    }

    It 'enforces the 256-entry matrix boundary at <count>' -TestCases @(
        @{ count = 256 }
        @{ count = 257 }
    ) {
        param($count)
        New-TerraformPrClassificationFixture -Files @('README.md') -ManualModuleCount $count
        if ($count -gt 256) {
            { & $script:initializeScript } | Should -Throw '*matrix limit is 256*'
            Test-Path -LiteralPath $env:GITHUB_OUTPUT | Should -BeFalse
        }
        else {
            & $script:initializeScript
            $outputs = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData
            (ConvertFrom-Json $outputs.moduleMatrix).include | Should -HaveCount 256
        }
    }

    It 'selects a v1+ module for PR checks without a review or team lookup' {
        New-TerraformPrClassificationFixture `
            -Files @('tf/ptn/example-repo/main.tf') `
            -BaseTag 'tf/ptn/example-repo/1.0.0'
        Mock Invoke-AvmGitHubApiCollection -ModuleName Avm.Authoring {
            throw "Unexpected GitHub API operation: $Endpoint"
        }

        & $script:initializeScript
        $outputs = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData
        (ConvertFrom-Json $outputs.moduleMatrix).include.ModulePath |
            Should -BeExactly 'tf/ptn/example-repo'
        Should -Invoke Invoke-AvmGitHubApiCollection -ModuleName Avm.Authoring -Exactly 0
    }

}

Describe 'Terraform E2E label routing and merge gates' {
    BeforeAll {
        $root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
        $module = Import-Module (Join-Path $root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -PassThru
        $script:gatesModule = $module
        $null = & $module { Import-AvmPowerShellModule -Name powershell-yaml -Global }
        $script:gatesWorkflow = ConvertFrom-Yaml (Get-Content -LiteralPath (Join-Path $root '.github' 'workflows' 'terraform-module.yml') -Raw)
        $script:listScript = [scriptblock]::Create($script:gatesWorkflow.jobs['discover-examples'].steps[-1].run)
        $script:matrixScript = [scriptblock]::Create($script:gatesWorkflow.jobs['select-e2e-tests'].steps[-1].run)
        $e2eStep = @($script:gatesWorkflow.jobs['e2e-test'].steps | Where-Object {
                $_.Contains('id') -and $_['id'] -ceq 'e2e'
            })
        $e2eStep.Count | Should -Be 1
        $script:exampleScript = [scriptblock]::Create($e2eStep[0].run)
    }

    BeforeEach {
        $script:gateEnvironment = @{}
        foreach ($name in @(
                'EVENT_NAME', 'PR_LABELS', 'IS_FORK', 'DISPATCH_REQUESTED', 'RUNNER_TEMP', 'GITHUB_OUTPUT', 'GITHUB_REPOSITORY',
                'E2E_EXAMPLE', 'SUBSCRIPTIONS', 'SUBSCRIPTION_OVERRIDE', 'REQUIRED_EXAMPLES', 'OPTIONAL_EXAMPLES', 'RUN_OPTIONAL'
            )) {
            $script:gateEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        $env:EVENT_NAME = 'pull_request'
        $env:PR_LABELS = '[]'
        $env:IS_FORK = 'false'
        $env:RUNNER_TEMP = $TestDrive
        $fixture = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $fixture
        $env:GITHUB_OUTPUT = Join-Path $fixture 'gate-output'
        $env:GITHUB_REPOSITORY = 'Azure/terraform-azurerm-avm-res-mock'
        $env:REPOSITORY_NAME = 'terraform-azurerm-avm-res-mock'
        $env:E2E_EXAMPLE = 'default'
        $env:SUBSCRIPTIONS = '[{"id":"10000000-0000-4000-8000-000000000001","name":"sub-one"},{"id":"10000000-0000-4000-8000-000000000002","name":"sub-two"}]'
        $env:SUBSCRIPTION_OVERRIDE = ''
        $env:REQUIRED_EXAMPLES = '["default","waf-aligned"]'
        $env:OPTIONAL_EXAMPLES = '["private"]'
        $env:RUN_OPTIONAL = 'false'
        $script:examplesJson = '["default","waf-aligned","private"]'
        $script:writeHostMessages = [Collections.Generic.List[string]]::new()
        $script:exampleResult = [pscustomobject]@{ Status = 'pass'; FilesProcessed = 1 }
        Mock Import-Module {}
        Mock avm {
            if ($args -contains '--list') { return $script:examplesJson }
            return $script:exampleResult
        }
        Mock Write-Host { $script:writeHostMessages.Add([string]$Object) }
        Push-Location $fixture
    }

    AfterEach {
        Pop-Location
        foreach ($name in $script:gateEnvironment.Keys) {
            $value = $script:gateEnvironment[$name]
            [Environment]::SetEnvironmentVariable($name, ($null -eq $value ? [NullString]::Value : $value), 'Process')
        }
    }

    It 'routes labels like Bicep with optional implying required: <Labels>' -ForEach @(
        @{ Labels = '[]'; Required = 'false'; Optional = 'false' }
        @{ Labels = '["PR: Run Required E2E Tests"]'; Required = 'true'; Optional = 'false' }
        @{ Labels = '["PR: Run All E2E Tests"]'; Required = 'true'; Optional = 'true' }
        @{ Labels = '["PR: Run Required E2E Tests","PR: Run All E2E Tests"]'; Required = 'true'; Optional = 'true' }
    ) {
        $env:PR_LABELS = $Labels
        & $script:listScript
        $outputs = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData
        $outputs.runRequired | Should -BeExactly $Required
        $outputs.runOptional | Should -BeExactly $Optional
        $outputs.requiredExamples | Should -BeExactly '["default","waf-aligned"]'
        $outputs.optionalExamples | Should -BeExactly '["private"]'
    }

    It 'does not authorize fork deployments even with both labels' {
        $env:IS_FORK = 'true'
        $env:PR_LABELS = '["PR: Run Required E2E Tests","PR: Run All E2E Tests"]'
        & $script:listScript
        $outputs = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData
        $outputs.runRequired | Should -BeExactly 'false'
        $outputs.runOptional | Should -BeExactly 'false'
    }

    It 'preserves full manual execution without pull-request labels' {
        $env:EVENT_NAME = 'workflow_dispatch'
        $env:PR_LABELS = 'null'
        & $script:listScript
        $outputs = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData
        $outputs.runRequired | Should -BeExactly 'true'
        $outputs.runOptional | Should -BeExactly 'true'
    }

    It 'requests standalone upgrade tests from the live label or an opted-in dispatch: <Labels>, <Dispatch>' -ForEach @(
        @{ Labels = '["PR: Run Upgrade Tests"]'; Dispatch = 'false'; Expected = 'true' }
        @{ Labels = '["PR: Run All E2E Tests"]'; Dispatch = 'false'; Expected = 'false' }
        @{ Labels = '[]'; Dispatch = 'false'; Expected = 'false' }
        @{ Labels = '[]'; Dispatch = 'true'; Expected = 'true' }
    ) {
        $steps = $script:gatesWorkflow.jobs['discover-examples'].steps
        @($steps | Where-Object { $_['id'] -ceq 'labels' })[0].if |
            Should -BeExactly "github.event_name == 'pull_request' && github.event.pull_request.head.repo.fork == false"
        $request = @($steps | Where-Object { $_['id'] -ceq 'upgrade' })[0]
        $request.env.PR_LABELS | Should -BeExactly '${{ steps.labels.outputs.names || ''[]'' }}'
        $request.env.DISPATCH_REQUESTED | Should -BeExactly '${{ github.event_name == ''workflow_dispatch'' && inputs.upgradeTests }}'
        $env:PR_LABELS = $Labels
        $env:DISPATCH_REQUESTED = $Dispatch
        & ([scriptblock]::Create($request.run))
        (Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData).requested | Should -BeExactly $Expected
    }

    It 'refuses merge-group deployment authorization' {
        $env:EVENT_NAME = 'merge_group'
        $env:PR_LABELS = '["PR: Run Required E2E Tests","PR: Run All E2E Tests"]'
        & $script:listScript
        $outputs = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData
        $outputs.runRequired | Should -BeExactly 'false'
        $outputs.runOptional | Should -BeExactly 'false'
    }

    It 'reports only existing required scenarios without inventing missing tests: <Examples>' -ForEach @(
        @{ Examples = '[]'; Expected = '[]' }
        @{ Examples = '["waf-aligned"]'; Expected = '["waf-aligned"]' }
        @{ Examples = '["default"]'; Expected = '["default"]' }
        @{ Examples = '["defaults"]'; Expected = '["defaults"]' }
        @{ Examples = '["default","defaults"]'; Expected = '["default","defaults"]' }
    ) {
        $script:examplesJson = $Examples
        & $script:listScript
        $outputs = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData
        $outputs.requiredExamples | Should -BeExactly $Expected
    }

    It 'warns about missing required scenarios only when their category is absent: <Examples>' -ForEach @(
        @{ Examples = '["default"]'; MissingBaselineWarnings = 0 }
        @{ Examples = '["defaults"]'; MissingBaselineWarnings = 0 }
        @{ Examples = '["default","defaults"]'; MissingBaselineWarnings = 0 }
        @{ Examples = '["waf-aligned"]'; MissingBaselineWarnings = 1 }
        @{ Examples = '[]'; MissingBaselineWarnings = 1 }
    ) {
        $script:examplesJson = $Examples
        & $script:listScript
        @($script:writeHostMessages | Where-Object { $_ -like "*Required 'defaults' E2E scenario*absent*" }) |
            Should -HaveCount $MissingBaselineWarnings
    }

    It 'uses configured name prefixes and module-specific requirements for <ModuleType>' -ForEach @(
        @{ ModuleType = 'res'; ExpectedRequired = @('defaults.api', 'defaults-api', 'waf-aligned.api', 'waf-aligned-api'); ExpectedOptional = @('private') }
        @{ ModuleType = 'ptn'; ExpectedRequired = @('defaults.api', 'defaults-api'); ExpectedOptional = @('waf-aligned.api', 'waf-aligned-api', 'private') }
        @{ ModuleType = 'utl'; ExpectedRequired = @('defaults.api', 'defaults-api'); ExpectedOptional = @('waf-aligned.api', 'waf-aligned-api', 'private') }
    ) {
        $env:GITHUB_REPOSITORY = "Azure/terraform-azurerm-avm-$ModuleType-mock"
        $script:examplesJson = '["defaults.api","defaults-api","waf-aligned.api","waf-aligned-api","private"]'
        & $script:listScript
        $outputs = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData
        @(ConvertFrom-Json $outputs.requiredExamples) | Should -Be $ExpectedRequired
        @(ConvertFrom-Json $outputs.optionalExamples) | Should -Be $ExpectedOptional
    }

    It 'rejects empty or malformed discovery rather than reporting no required tests: <Json>' -ForEach @(
        @{ Json = '' }
        @{ Json = '{}' }
        @{ Json = '[""]' }
        @{ Json = '[1]' }
        @{ Json = 'not-json' }
    ) {
        $script:examplesJson = $Json
        { & $script:listScript } | Should -Throw
    }

    It 'rejects an existing required example omitted from runnable discovery: <ExampleName>' -ForEach @(
        @{ ExampleName = 'default' }
        @{ ExampleName = 'defaults' }
        @{ ExampleName = 'defaults-api' }
        @{ ExampleName = 'waf-aligned-westus' }
    ) {
        $null = New-Item -ItemType Directory -Path (Join-Path $PWD.Path 'examples' $ExampleName) -Force
        $script:examplesJson = '["private"]'
        { & $script:listScript } | Should -Throw '*exists but is not runnable*'
    }

    It 'allows ignored required example <ExampleName> to be absent and warns as missing' -ForEach @(
        @{ ExampleName = 'default'; RunnableName = 'waf-aligned'; MissingScenario = 'defaults' }
        @{ ExampleName = 'defaults'; RunnableName = 'waf-aligned'; MissingScenario = 'defaults' }
        @{ ExampleName = 'waf-aligned'; RunnableName = 'defaults'; MissingScenario = 'waf-aligned' }
    ) {
        $examplePath = Join-Path $PWD.Path 'examples' $ExampleName
        $null = New-Item -ItemType Directory -Path $examplePath -Force
        [IO.File]::WriteAllText((Join-Path $examplePath '.e2eignore'), '')
        $script:examplesJson = ConvertTo-Json -InputObject @($RunnableName) -Compress

        & $script:listScript
        $outputs = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData
        $outputs.requiredExamples | Should -BeExactly (ConvertTo-Json -InputObject @($RunnableName) -Compress)
        $outputs.optionalExamples | Should -BeExactly '[]'
        @($script:writeHostMessages | Where-Object { $_ -like "*Required '$MissingScenario' E2E scenario*absent*" }) |
            Should -HaveCount 1
    }

    It 'assigns named round-robin subscriptions and classifications before fan-out without publishing IDs' {
        $env:OPTIONAL_EXAMPLES = '["private","public","private-endpoint"]'
        $env:RUN_OPTIONAL = 'true'
        & $script:matrixScript
        $output = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw
        $output | Should -Not -Match '10000000-'
        $matrix = ConvertFrom-Json -InputObject ($output | ConvertFrom-StringData).deploymentMatrix
        $matrix.Name | Should -Be @('default', 'waf-aligned', 'private', 'public', 'private-endpoint')
        $matrix.SubscriptionName | Should -Be @('sub-one', 'sub-two', 'sub-one', 'sub-two', 'sub-one')
        $matrix.SubscriptionIndex | Should -Be @(0, 1, 2, 3, 4)
        $matrix.IsRequired | Should -Be @($true, $true, $false, $false, $false)
    }

    It 'excludes optional scenarios from the matrix unless selected' {
        & $script:matrixScript
        $output = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData
        (ConvertFrom-Json -InputObject $output.deploymentMatrix).Name | Should -Be @('default', 'waf-aligned')
    }

    It 'keeps an empty selection as an explicit empty matrix' {
        $env:REQUIRED_EXAMPLES = '[]'
        & $script:matrixScript
        $output = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData
        $output.deploymentMatrix | Should -BeExactly '[]'
    }

    It 'runs optional-only scenarios when required examples are absent' {
        $env:REQUIRED_EXAMPLES = '[]'
        $env:RUN_OPTIONAL = 'true'
        & $script:matrixScript
        $output = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData
        $matrix = ConvertFrom-Json -InputObject $output.deploymentMatrix -NoEnumerate
        $matrix.Count | Should -Be 1
        $matrix[0].Name | Should -BeExactly 'private'
        $matrix[0].IsRequired | Should -BeFalse
    }

    It 'keeps subscription selection on the validated pool without granting deployment permissions' {
        $selection = $script:gatesWorkflow.jobs['select-e2e-tests']
        $selection.steps[0].run | Should -BeExactly $script:gatesWorkflow.jobs.subscriptions.steps[0].run
        $selection.permissions.Count | Should -Be 0
        $selection.steps.run | Should -Not -Match 'azure/login|az login|Connect-AzAccount'
    }

    It 'uses the override display name without altering the pool index: <Override>' -ForEach @(
        @{ Override = '10000000-0000-4000-8000-000000000002'; Display = 'sub-two' }
        @{ Override = '20000000-0000-4000-8000-000000000001'; Display = 'subscription override' }
    ) {
        $env:SUBSCRIPTION_OVERRIDE = $Override
        & $script:matrixScript
        $output = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData
        $matrix = ConvertFrom-Json -InputObject $output.deploymentMatrix
        $matrix.SubscriptionName | Should -Be @($Display, $Display)
        $matrix.SubscriptionIndex | Should -Be @(0, 1)
    }

    It 'keeps unnamed fallback subscription IDs out of the matrix' {
        $env:SUBSCRIPTIONS = '[{"id":"10000000-0000-4000-8000-000000000001","name":"10000000-0000-4000-8000-000000000001"}]'
        $env:OPTIONAL_EXAMPLES = '[]'
        & $script:matrixScript
        $output = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw
        $output | Should -Not -Match '10000000-'
        $matrix = ConvertFrom-Json -InputObject ($output | ConvertFrom-StringData).deploymentMatrix
        $matrix.SubscriptionName | Should -Be @('subscription', 'subscription')
    }

    It 'rejects invalid E2E selection inputs: <Pool>/<Override>/<Examples>' -ForEach @(
        @{ Pool = '[]'; Override = ''; Examples = '[]' }
        @{ Pool = '[{"id":"10000000-0000-4000-8000-000000000001","name":"sub-one"}]'; Override = 'not-a-guid'; Examples = '[]' }
        @{ Pool = '[{"id":"10000000-0000-4000-8000-000000000001","name":"sub-one"}]'; Override = ''; Examples = '{}' }
    ) {
        $env:SUBSCRIPTIONS = $Pool
        $env:SUBSCRIPTION_OVERRIDE = $Override
        $env:REQUIRED_EXAMPLES = $Examples
        { & $script:matrixScript } | Should -Throw
    }

    It 'requires each selected example to execute rather than return a skipped envelope' {
        $script:exampleResult.Status = 'skipped'
        $script:exampleResult.FilesProcessed = 0
        { & $script:exampleScript } | Should -Throw '*did not execute successfully*'
    }
}

Describe 'Terraform Azure Local environment lock integration' {
    BeforeAll {
        $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
        $module = Import-Module (Join-Path $script:root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -PassThru
        $null = & $module { Import-AvmPowerShellModule -Name powershell-yaml -Global }
        $script:azureLocalWorkflow = ConvertFrom-Yaml (
            Get-Content -LiteralPath (Join-Path $script:root '.github' 'workflows' 'terraform-module.yml') -Raw
        )
        $script:azureLocalSteps = $script:azureLocalWorkflow.jobs['e2e-test'].steps
        $script:azureLocalContextStep = @(
            $script:azureLocalSteps | Where-Object {
                $_.Contains('id') -and $_['id'] -ceq 'azure-local-lock'
            }
        )
        $script:azureLocalContextStep.Count | Should -Be 1
        $script:azureLocalContextScript = [scriptblock]::Create($script:azureLocalContextStep[0].run)
        $child = ConvertFrom-Yaml (
            Get-Content -LiteralPath (Join-Path $script:root '.github' 'workflows' 'terraform-monorepo-e2e.yml') -Raw
        )
        $childLockStep = $child.jobs['e2e-test'].steps | Where-Object { $_['id'] -ceq 'azure-local-lock' }
        $script:childLockScript = [scriptblock]::Create($childLockStep.run)
        $projectionStep = @(
            $script:azureLocalSteps | Where-Object {
                $_.Contains('id') -and $_['id'] -ceq 'azure-local-projection'
            }
        )
        $projectionStep.Count | Should -Be 1
        $script:azureLocalProjectionScript = [scriptblock]::Create($projectionStep[0].run)
    }

    BeforeEach {
        $script:azureLocalEnvironment = @{}
        foreach ($name in @(
            'LOCK_CONFIG', 'LOCK_MODE', 'ADAPTER_CONFIG', 'GITHUB_OUTPUT', 'REPOSITORY',
            'WORKFLOW_REF', 'RUN_ID', 'RUN_ATTEMPT', 'JOB_NAME', 'MATRIX_JOB_INDEX', 'E2E_EXAMPLE',
            'GITHUB_WORKSPACE', 'ADAPTER_JSON', 'BRM_ROOT', 'RUNNER_TEMP', 'GITHUB_ENV', 'MODULE_PATH',
            'OWNER_HASH', 'EXPECTED_GENERATION', 'ARM_TENANT_ID'
        )) {
            $script:azureLocalEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        $env:GITHUB_OUTPUT = Join-Path $TestDrive 'azure-local-context-output'
        Remove-Item -LiteralPath $env:GITHUB_OUTPUT -Force -ErrorAction SilentlyContinue
        $env:REPOSITORY = 'Azure/terraform-azurerm-avm-res-mock'
        $env:WORKFLOW_REF =
            'Azure/terraform-azurerm-avm-res-mock/.github/workflows/ci.yml@refs/pull/1/merge'
        $env:RUN_ID = '123456'
        $env:RUN_ATTEMPT = '2'
        $env:JOB_NAME = 'e2e-test'
        $env:MATRIX_JOB_INDEX = '3'
        $env:E2E_EXAMPLE = 'azure-local'
        $env:GITHUB_WORKSPACE = $TestDrive
        $env:LOCK_CONFIG = ''
        $env:LOCK_MODE = ''
        $env:ADAPTER_CONFIG = ''
    }

    AfterEach {
        foreach ($name in $script:azureLocalEnvironment.Keys) {
            $value = $script:azureLocalEnvironment[$name]
            [Environment]::SetEnvironmentVariable($name, ($null -eq $value ? [NullString]::Value : $value))
        }
    }

    It 'keeps Azure Local lock, readiness, and release conditional in the existing e2e job' {
        $leaseSteps = @(
            $script:azureLocalSteps | Where-Object {
                $_.Contains('uses') -and $_['uses'] -ceq
                    'Azure/azure-verified-modules-tools/.github/actions/azure-local-environment-lease@8b3f332b45853822969019931239de26ebc584a8'
            }
        )
        $leaseSteps.Count | Should -Be 3
        $script:azureLocalContextStep[0]['env']['LOCK_CONFIG'] |
            Should -BeExactly '${{ vars.AVM_AZURE_LOCAL_ENVIRONMENT_LOCK }}'
        $script:azureLocalContextStep[0]['env']['LOCK_MODE'] |
            Should -BeExactly '${{ vars.AVM_AZURE_LOCAL_ENVIRONMENT_MODE }}'
        $script:azureLocalContextStep[0]['env']['ADAPTER_CONFIG'] |
            Should -BeExactly '${{ vars.AVM_AZURE_LOCAL_ENVIRONMENT_ADAPTER }}'
        $script:azureLocalContextStep[0]['env'].Keys |
            Should -Not -Contain 'GITHUB_SECRETS'
        @($leaseSteps | ForEach-Object { $_.with.operation }) |
            Should -Be @('status', 'acquire', 'release')
        $release = @($leaseSteps | Where-Object { $_.with.operation -ceq 'release' })[0]
        $release.if | Should -Match 'always\(\)'
        $release.if | Should -Match "steps\.e2e\.outcome == 'success'"
        $release.if | Should -Match "steps\.e2e\.outcome == 'skipped'"
        $release.if | Should -Match "steps\.azure-local-projection\.outcome == 'failure'"
        $release.if | Should -Match "steps\.azure-local-renew\.outcome == 'success'"
        $release.with.cleanupConfirmed | Should -BeExactly 'true'
        @($script:azureLocalSteps | Where-Object {
                $_.Contains('id') -and $_['id'] -ceq 'azure-local-projection'
            }).Count | Should -Be 1
        $projectionStep = @($script:azureLocalSteps | Where-Object {
                $_.Contains('id') -and $_['id'] -ceq 'azure-local-projection'
            })[0]
        $projectionStep.run | Should -Match 'Write-HciEnvironmentProjection'
        $projectionStep.run | Should -Match 'AVM_AZURE_LOCAL_ENVIRONMENT'
        $projectionStep.run | Should -Match '\$projection\.generation -cne \$env:EXPECTED_GENERATION'
        $projectionStep.run | Should -Match '\$adapter\[''terraformVariables''\]'
        $projectionStep.run | Should -Match 'TF_VAR_\$\(\$entry\.Key\)'
        $projectionStep.run | Should -Match 'ARM_SUBSCRIPTION_ID=\$\(\$projection\.subscriptionId\)'
        $projectionStep.run | Should -Match 'TF_VAR_subscription_id=\$\(\$projection\.subscriptionId\)'
        $projectionStep.run | Should -Not -Match 'Get-HciEnvironmentReadiness|toJSON\(secrets\)'
        $checkout = @($script:azureLocalSteps | Where-Object {
                $_.Contains('uses') -and
                $_['uses'] -ceq 'actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1' -and
                $_['with']['repository'] -ceq 'Azure/bicep-registry-modules'
            })
        $checkout.Count | Should -Be 1
        $checkout[0].with.ref | Should -BeExactly '53d5f71b0389e168fd78d21510a482679a37ff87'
        $script:azureLocalWorkflow.jobs['e2e-test'].strategy['max-parallel'] |
            Should -Match "AVM_AZURE_LOCAL_ENVIRONMENT_LOCK != ''"
        $conditionalSteps = @($script:azureLocalContextStep[0]) + @(
            $script:azureLocalSteps | Where-Object {
                $_.Contains('id') -and
                $_['id'] -cin @('azure-local-lock-status', 'azure-local-lock-acquire', 'azure-local-projection')
            }
        )
        foreach ($step in $conditionalSteps) {
            if ($step['id'] -cne 'azure-local-lock') {
                $step['if'] | Should -Match "steps\.azure-local-lock\.outputs\.enabled == 'true'"
            }
        }
    }

    It 'does nothing when the nonsecret lock configuration is absent' {
        & $script:azureLocalContextScript
        $output = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData
        $output.enabled | Should -BeExactly 'false'
        $output.Keys | Should -Be @('enabled')
    }

    It 'derives one canonical reserved subscription and distinct monorepo matrix owner hashes' {
        $subscriptionId = '22222222-2222-4222-8222-222222222222'
        $env:LOCK_CONFIG = @(
            @{
                schemaVersion = 1
                storageAccountResourceId =
                    '/subscriptions/11111111-1111-4111-8111-111111111111/resourceGroups/rg-state/providers/Microsoft.Storage/storageAccounts/avmstateaccount'
                containerName = 'avm-azure-local-locks'
                blobName = 'avm-hci-' + (
                    [Convert]::ToHexString(
                        [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($subscriptionId))
                    ).ToLowerInvariant()
                )
                fixtureResourceGroupId = "/subscriptions/$subscriptionId/resourceGroups/rg-avm-ci-azure-local-control"
            } | ConvertTo-Json -Compress
        )
        $env:LOCK_MODE = 'consumer'
        $env:ADAPTER_CONFIG = @{
            schemaVersion = 1
            terraformVariables = @{
                custom_location_id = 'customLocationResourceId'
                logical_network_id = 'logicalNetworkResourceId'
                kubernetes_version = 'kubernetesVersion'
            }
        } | ConvertTo-Json -Compress
        & $script:azureLocalContextScript
        $output = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData
        $output.enabled | Should -BeExactly 'true'
        $output.subscriptionId | Should -BeExactly $subscriptionId
        $output.ownerHash | Should -Match '^[a-f0-9]{64}$'
        $output.subscriptionKey | Should -Match '^[a-f0-9]{64}$'
        $pool = @(ConvertFrom-Json -InputObject $output.testSubscriptionIds)
        $pool.Count | Should -Be 1
        $pool[0].id | Should -BeExactly $subscriptionId
        $pool[0].tag | Should -BeExactly 'Azure Local'
        $output.adapter | Should -Match 'terraformVariables'

        $env:REPOSITORY = 'Azure/avm'
        $owners = foreach ($path in @('tf/ptn/example-repo', 'tf/ptn/second-repo')) {
            $env:MODULE_PATH = $path
            Remove-Item -LiteralPath $env:GITHUB_OUTPUT
            & $script:childLockScript
            $childOutput = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData
            $childOutput.subscriptionKey | Should -BeExactly $output.subscriptionKey
            $childOutput.ownerHash
        }
        @($owners | Select-Object -Unique) | Should -HaveCount 2
    }

    It 'requires an explicit fixture adapter before acquiring a consumer lease' {
        $env:LOCK_CONFIG = @{
            schemaVersion = 1
            storageAccountResourceId =
                '/subscriptions/11111111-1111-4111-8111-111111111111/resourceGroups/rg-state/providers/Microsoft.Storage/storageAccounts/avmstateaccount'
            containerName = 'avm-azure-local-locks'
            blobName = ('avm-hci-' + ('0' * 64))
            fixtureResourceGroupId =
                '/subscriptions/22222222-2222-4222-8222-222222222222/resourceGroups/rg-avm-ci-azure-local-control'
        } | ConvertTo-Json -Compress
        $env:LOCK_MODE = 'consumer'
        { & $script:azureLocalContextScript } |
            Should -Throw '*must publish AVM_AZURE_LOCAL_ENVIRONMENT_ADAPTER*'
    }

    It 'rejects adapter inputs not declared by the selected Terraform example' {
        $exampleRoot = Join-Path $env:GITHUB_WORKSPACE 'examples' $env:E2E_EXAMPLE
        $null = New-Item -ItemType Directory -Path $exampleRoot -Force
        'variable "custom_location_name" {}' |
            Set-Content -LiteralPath (Join-Path $exampleRoot 'variables.tf') -Encoding utf8NoBOM
        $env:ADAPTER_JSON = @{
            schemaVersion = 1
            terraformVariables = @{
                custom_location_id = 'customLocationResourceId'
            }
        } | ConvertTo-Json -Compress

        Push-Location $env:GITHUB_WORKSPACE
        try {
            { & $script:azureLocalProjectionScript } |
                Should -Throw "*input 'custom_location_id' is not declared*"
        }
        finally {
            Pop-Location
        }
    }

    It 'projects Azure Local adapter variables from the selected <Layout> module' -ForEach @(
        @{ Layout = 'nested'; ModulePath = 'tf/ptn/azure-local' }
        @{ Layout = 'standalone'; ModulePath = '.' }
    ) {
        $env:GITHUB_WORKSPACE = Join-Path $TestDrive $Layout
        $moduleRoot = Join-Path $env:GITHUB_WORKSPACE $ModulePath
        $exampleRoot = Join-Path $moduleRoot 'examples' $env:E2E_EXAMPLE
        $null = New-Item -ItemType Directory -Path $exampleRoot -Force
        'variable "custom_location_id" {}' | Set-Content -LiteralPath (Join-Path $exampleRoot 'variables.tf')
        $env:BRM_ROOT = Join-Path $env:GITHUB_WORKSPACE '.avm-bicep-registry'
        $shared = Join-Path $env:BRM_ROOT 'utilities' 'pipelines' 'sharedScripts'
        $null = New-Item -ItemType Directory -Path $shared -Force
        @'
function Write-HciEnvironmentProjection {
    @{ generation = 'fixture-generation'; subscriptionId = '00000000-0000-4000-8000-000000000002'
       customLocationResourceId = '/subscriptions/fixture/customLocations/example' }
}
'@ | Set-Content -LiteralPath (Join-Path $shared 'Write-HciEnvironmentProjection.ps1')
        $env:ARM_TENANT_ID = '00000000-0000-4000-8000-000000000001'
        $env:EXPECTED_GENERATION = 'fixture-generation'
        $env:OWNER_HASH = 'fixture-owner'
        $env:RUNNER_TEMP = $env:GITHUB_WORKSPACE
        $env:GITHUB_ENV = Join-Path $env:GITHUB_WORKSPACE 'environment'
        $env:ADAPTER_JSON = '{"terraformVariables":{"custom_location_id":"customLocationResourceId"}}'

        Push-Location $moduleRoot
        try {
            & $script:azureLocalProjectionScript
        }
        finally {
            Pop-Location
        }
        $environment = Get-Content -LiteralPath $env:GITHUB_ENV
        $environment | Should -Contain 'TF_VAR_custom_location_id=/subscriptions/fixture/customLocations/example'
        $environment | Should -Contain 'ARM_SUBSCRIPTION_ID=00000000-0000-4000-8000-000000000002'
    }

    It 'retains the existing path when a lifecycle or migration repository has not implemented its contract' -ForEach @(
        @{ Mode = 'lifecycle' }
        @{ Mode = 'migration' }
    ) {
        $env:LOCK_CONFIG = @{
            schemaVersion = 1
            storageAccountResourceId =
                '/subscriptions/11111111-1111-4111-8111-111111111111/resourceGroups/rg-state/providers/Microsoft.Storage/storageAccounts/avmstateaccount'
            containerName = 'avm-azure-local-locks'
            blobName = ('avm-hci-' + ('0' * 64))
            fixtureResourceGroupId =
                '/subscriptions/22222222-2222-4222-8222-222222222222/resourceGroups/rg-avm-ci-azure-local-control'
        } | ConvertTo-Json -Compress
        $env:LOCK_MODE = $Mode
        & $script:azureLocalContextScript
        $output = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData
        $output.enabled | Should -BeExactly 'false'
        $output.mode | Should -BeExactly $Mode
    }

    It 'rejects incomplete, extra, or duplicate lock configuration <Case>' -ForEach @(
        @{
            Case = 'missing property'
            Json = '{"schemaVersion":1,"storageAccountResourceId":"x","containerName":"y","blobName":"z"}'
        }
        @{
            Case = 'extra property'
            Json = '{"schemaVersion":1,"storageAccountResourceId":"x","containerName":"y","blobName":"z","fixtureResourceGroupId":"w","generation":"x"}'
        }
        @{
            Case = 'duplicate property'
            Json = '{"schemaVersion":1,"storageAccountResourceId":"x","containerName":"y","blobName":"z","fixtureResourceGroupId":"w","schemaVersion":1}'
        }
        @{
            Case = 'wrong version type'
            Json = '{"schemaVersion":"1","storageAccountResourceId":"x","containerName":"y","blobName":"z","fixtureResourceGroupId":"w"}'
        }
    ) {
        $env:LOCK_CONFIG = $Json
        $env:LOCK_MODE = 'consumer'
        $env:ADAPTER_CONFIG = @{
            schemaVersion = 1
            terraformVariables = @{ resource_group_name = 'customLocationResourceId' }
        } | ConvertTo-Json -Compress
        { & $script:azureLocalContextScript } | Should -Throw
    }
}

Describe 'Terraform General subscription selection' {
    BeforeAll {
        $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
        . (Join-Path $script:root 'tests' 'fixtures' 'TestTenant.ps1')
        $workflow = Get-Content -LiteralPath (Join-Path $script:root '.github' 'workflows' 'terraform-module.yml') -Raw
        $module = Import-Module (Join-Path $script:root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -PassThru
        $null = & $module { Import-AvmPowerShellModule -Name powershell-yaml -Global }
        $script:selectionDefinition = ConvertFrom-Yaml -Yaml $workflow
        $script:selectionScript = [scriptblock]::Create($script:selectionDefinition.jobs.subscriptions.steps[0].run)
        $script:reservationScripts = @{}
        foreach ($job in @('subscriptions', 'pr-check', 'integration-test', 'e2e-test')) {
            $step = if ($job -ceq 'subscriptions') { 'Shuffle and select a test subscription' } else { 'Prepare test environment' }
            $run = @($script:selectionDefinition.jobs[$job].steps | Where-Object name -EQ $step)[0].run
            $script:reservationScripts[$job] = [scriptblock]::Create($run)
        }
    }

    BeforeEach {
        $script:previousEnvironment = @{}
        $script:bundle = New-AvmTestBamiSettings
        foreach ($name in @($script:bundle.Keys) + @(
                'TEST_SUBSCRIPTION_IDS', 'FALLBACK_SUBSCRIPTION_ID_SECRET', 'FALLBACK_SUBSCRIPTION_ID_VAR',
                'GITHUB_OUTPUT', 'GITHUB_ENV', 'GITHUB_WORKSPACE', 'SUBSCRIPTION_IDS', 'SELECTED_SUBSCRIPTION_ID',
                'SUBSCRIPTION_ORDER', 'JOB_INDEX',
                'SECRETS_CONTEXT', 'VARS_CONTEXT', 'ACTIONS_ID_TOKEN_REQUEST_TOKEN', 'ACTIONS_ID_TOKEN_REQUEST_URL'
            )) {
            $script:previousEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
            [Environment]::SetEnvironmentVariable($name, [NullString]::Value, 'Process')
        }
        $env:GITHUB_OUTPUT = 'fixture-output'
        $env:GITHUB_ENV = 'fixture-environment'
        $env:GITHUB_WORKSPACE = $script:root
        $script:written = @{
            'fixture-output'      = [System.Collections.Generic.List[string]]::new()
            'fixture-environment' = [System.Collections.Generic.List[string]]::new()
        }
        Mock Out-File {
            param($InputObject, $FilePath)
            $script:written[$FilePath].Add([string]$InputObject)
        } -RemoveParameterType Encoding
        Mock Write-Host {}
        $script:reserved = $script:bundle.TEST_BAMI_SUBSCRIPTION_IDS[0]
        $script:general = $script:bundle.TEST_BAMI_SUBSCRIPTION_IDS[1]
        $script:untagged = $script:bundle.TEST_BAMI_SUBSCRIPTION_IDS[2]
        $script:reserved.tag = 'Azure Local'
        $script:general.tag = 'General'
    }

    AfterEach {
        foreach ($name in $script:previousEnvironment.Keys) {
            $value = $script:previousEnvironment[$name]
            [Environment]::SetEnvironmentVariable($name, ($null -eq $value ? [NullString]::Value : $value), 'Process')
        }
    }

    It 'requires the repository subscription pool without fallback in <Workflow>' -ForEach @(
        @{ Workflow = 'terraform-monorepo-module.yml' }
        @{ Workflow = 'terraform-monorepo-e2e.yml' }
        @{ Workflow = 'terraform-monorepo-upgrade.yml' }
    ) {
        $definition = ConvertFrom-Yaml (Get-Content -LiteralPath (Join-Path $script:root '.github' 'workflows' $Workflow) -Raw)
        $selectors = @($definition.jobs.Values | ForEach-Object { $_['steps'] } |
                Where-Object { $_ -and $_['id'] -cin @('pick', 'pool', 'leg') })
        $selectors.Count | Should -BeGreaterThan 0
        $env:FALLBACK_SUBSCRIPTION_ID_SECRET = $script:general.id
        $env:FALLBACK_SUBSCRIPTION_ID_VAR = $script:general.id
        foreach ($selector in $selectors) {
            $selector.env.TEST_SUBSCRIPTION_IDS | Should -BeExactly '${{ vars.TEST_SUBSCRIPTION_IDS }}'
            $selector.env.Keys | Should -Not -Contain 'FALLBACK_SUBSCRIPTION_ID_SECRET'
            $selector.env.Keys | Should -Not -Contain 'FALLBACK_SUBSCRIPTION_ID_VAR'
            $select = [scriptblock]::Create($selector.run)
            { & $select } | Should -Throw '*Set the TEST_SUBSCRIPTION_IDS repository variable*'
        }
    }

    It 'filters reserved subscriptions before shuffling, choosing a default, and publishing the matrix pool' {
        $env:TEST_SUBSCRIPTION_IDS = ConvertTo-Json -InputObject @($script:reserved, $script:general, $script:untagged) -Compress
        & $script:reservationScripts.subscriptions
        $lines = $script:written['fixture-output']
        $selected = @($lines | Where-Object { $_.StartsWith('subscriptionId=') })[0].Substring('subscriptionId='.Length)
        $json = @($lines | Where-Object { $_.StartsWith('subscriptionIds=') })[0].Substring('subscriptionIds='.Length)
        $pool = ConvertFrom-Json -InputObject $json -AsHashtable -NoEnumerate
        $pool | Should -HaveCount 2
        $pool.id | Should -Not -Contain $script:reserved.id
        $selected | Should -BeIn @($script:general.id, $script:untagged.id)
        @($pool.id | Sort-Object) | Should -Be @(@($script:general.id, $script:untagged.id) | Sort-Object)
        foreach ($entry in $pool) { $entry.Count | Should -Be 2 }
    }

    It 'keeps an entirely untagged historical pool usable' {
        $script:general.Remove('tag')
        $env:TEST_SUBSCRIPTION_IDS = ConvertTo-Json -InputObject @($script:general, $script:untagged) -Compress
        & $script:reservationScripts.subscriptions
        $json = @($script:written['fixture-output'] | Where-Object { $_.StartsWith('subscriptionIds=') })[0].Substring('subscriptionIds='.Length)
        @((ConvertFrom-Json -InputObject $json).id | Sort-Object) |
            Should -Be @(@($script:general.id, $script:untagged.id) | Sort-Object)
    }

    It 'rebuilds the exact secret pool locally and round-robins it without a cross-job JSON output' {
        $script:general.Remove('tag')
        $env:TEST_SUBSCRIPTION_IDS = ConvertTo-Json -InputObject @($script:general, $script:untagged) -Compress
        $env:SUBSCRIPTION_ORDER = '1,0'
        foreach ($index in 0..3) {
            $env:JOB_INDEX = [string] $index
            $script:written['fixture-output'].Clear()
            & $script:selectionScript
            $expected = if ($index % 2 -eq 0) { $script:untagged.id } else { $script:general.id }
            $script:written['fixture-output'] | Should -Contain "subscriptionId=$expected"
            $script:written['fixture-output'] | Should -Contain 'subscriptionOrder=1,0'
            $pool = @($script:written['fixture-output'] | Where-Object { $_.StartsWith('subscriptionIds=') })[0].Substring('subscriptionIds='.Length)
            (ConvertFrom-Json -InputObject $pool).id | Should -Be @($script:untagged.id, $script:general.id)
        }
    }

    It 'publishes only a permutation of the filtered pool indices' {
        $env:TEST_SUBSCRIPTION_IDS = ConvertTo-Json -InputObject @($script:reserved, $script:general, $script:untagged) -Compress
        & $script:selectionScript
        $order = @($script:written['fixture-output'] | Where-Object { $_.StartsWith('subscriptionOrder=') })[0].Substring('subscriptionOrder='.Length)
        @($order.Split(',') | Sort-Object) | Should -Be @('0', '1')
    }

    It 'rejects a missing, invalid, or inconsistent cross-job order: <Order>' -ForEach @(
        @{ Order = '' }
        @{ Order = '0' }
        @{ Order = '0,0' }
        @{ Order = '0,2' }
        @{ Order = '-1,0' }
        @{ Order = '0,a' }
        @{ Order = '00,1' }
        @{ Order = '0,2147483648' }
    ) {
        $env:TEST_SUBSCRIPTION_IDS = ConvertTo-Json -InputObject @($script:general, $script:untagged) -Compress
        $env:SUBSCRIPTION_ORDER = $Order
        $env:JOB_INDEX = '0'
        { & $script:selectionScript } | Should -Throw '*subscription order*'
        Should -Invoke Out-File -Exactly 0
    }

    It 'rebuilds the legacy singleton fallback locally' {
        $env:FALLBACK_SUBSCRIPTION_ID_SECRET = $script:general.id
        $env:SUBSCRIPTION_ORDER = '0'
        $env:JOB_INDEX = '3'
        & $script:selectionScript
        $script:written['fixture-output'] | Should -Contain "subscriptionId=$($script:general.id)"
    }

    It 'rejects an invalid matrix index: <Index>' -ForEach @(
        @{ Index = '-1' }
        @{ Index = 'not-an-index' }
        @{ Index = '2147483648' }
    ) {
        $env:TEST_SUBSCRIPTION_IDS = ConvertTo-Json -InputObject @($script:general, $script:untagged) -Compress
        $env:SUBSCRIPTION_ORDER = '1,0'
        $env:JOB_INDEX = $Index
        { & $script:selectionScript } | Should -Throw '*JOB_INDEX must be*'
        Should -Invoke Out-File -Exactly 0
    }

    It 'uses the same validated selection script and local pool in <Job>' -ForEach @(
        @{ Job = 'pr-check'; StepId = 'pick' }
        @{ Job = 'integration-test'; StepId = 'pick' }
        @{ Job = 'e2e-test'; StepId = 'leg' }
        @{ Job = 'upgrade-test'; StepId = 'leg' }
    ) {
        $steps = $script:selectionDefinition.jobs[$Job].steps
        $selection = @($steps | Where-Object { $_['id'] -eq $StepId })[0]
        $selection.run | Should -BeExactly $script:selectionScript.ToString()
        $selection.env.SUBSCRIPTION_ORDER | Should -BeExactly '${{ needs.subscriptions.outputs.subscriptionOrder }}'
        $selection.env.TEST_SUBSCRIPTION_IDS | Should -BeExactly '${{ vars.TEST_SUBSCRIPTION_IDS || secrets.TEST_SUBSCRIPTION_IDS }}'
        $preparation = @($steps | Where-Object name -EQ 'Prepare test environment')[0]
        $preparation.env.SUBSCRIPTION_IDS | Should -BeExactly ('${{ steps.' + $StepId + '.outputs.subscriptionIds }}')
        $preparation.env.SELECTED_SUBSCRIPTION_ID | Should -BeExactly ('${{ steps.' + $StepId + '.outputs.subscriptionId }}')
    }

    It 'limits full contexts to environment preparation and keeps Terraform workflow output plain' {
        $script:selectionDefinition.env.Keys | Should -Not -Contain 'SECRETS_CONTEXT'
        $script:selectionDefinition.env.Keys | Should -Not -Contain 'VARS_CONTEXT'
        $script:selectionDefinition.env.Keys | Should -Not -Contain 'FORCE_COLOR'
        $script:selectionDefinition.env.NO_COLOR | Should -BeExactly '1'
        foreach ($job in $script:selectionDefinition.jobs.Values) {
            if (-not $job.Contains('steps')) { continue }
            foreach ($step in $job.steps) {
                if ($step.name -eq 'Prepare test environment') {
                    $step.env.SECRETS_CONTEXT | Should -BeExactly '${{ toJson(secrets) }}'
                    $step.env.VARS_CONTEXT | Should -BeExactly '${{ toJson(vars) }}'
                }
                elseif ($step.Contains('env')) {
                    $step.env.Keys | Should -Not -Contain 'SECRETS_CONTEXT'
                    $step.env.Keys | Should -Not -Contain 'VARS_CONTEXT'
                }
            }
        }
    }

    It 'does not use a legacy fallback for a configured pool without General subscriptions: <Tag>' -ForEach @(
        @{ Tag = 'Azure Local' }
        @{ Tag = 'Another reservation' }
        @{ Tag = 'general' }
    ) {
        $script:reserved.tag = $Tag
        $env:TEST_SUBSCRIPTION_IDS = ConvertTo-Json -InputObject @($script:reserved) -Compress
        $env:FALLBACK_SUBSCRIPTION_ID_SECRET = $script:reserved.id
        $env:FALLBACK_SUBSCRIPTION_ID_VAR = $script:general.id
        { & $script:reservationScripts.subscriptions } | Should -Throw '*at least one General*falls back*'
        Should -Invoke Out-File -Exactly 0
    }

    It 'rejects an explicitly malformed tag before producing any selection: <Case>' -ForEach @(
        @{ Case = 'null'; Value = $null }
        @{ Case = 'empty'; Value = '' }
        @{ Case = 'whitespace'; Value = ' ' }
        @{ Case = 'leading whitespace'; Value = ' General' }
        @{ Case = 'trailing whitespace'; Value = 'General ' }
        @{ Case = 'control character'; Value = "Azure`nLocal" }
        @{ Case = 'underscore'; Value = 'Azure_Local' }
        @{ Case = 'repeated separators'; Value = 'Azure--Local' }
        @{ Case = 'too long'; Value = ('A' * 65) }
        @{ Case = 'boolean'; Value = $true }
        @{ Case = 'number'; Value = 1 }
        @{ Case = 'array'; Value = @('General') }
        @{ Case = 'object'; Value = @{ name = 'General' } }
    ) {
        $script:reserved.tag = $Value
        $env:TEST_SUBSCRIPTION_IDS = ConvertTo-Json -InputObject @($script:reserved, $script:general) -Depth 5 -Compress
        { & $script:reservationScripts.subscriptions } | Should -Throw '*subscription tag must be*'
        Should -Invoke Out-File -Exactly 0
    }

    It 'rejects ambiguous properties and malformed or empty pools: <Case>' -ForEach @(
        @{ Case = 'duplicate tag'; Json = '[{"id":"10000000-0000-4000-8000-000000000001","name":"test","tag":"Azure Local","tag":"General"}]' }
        @{ Case = 'case-colliding tags'; Json = '[{"id":"10000000-0000-4000-8000-000000000001","name":"test","tag":"Azure Local","Tag":"General"}]' }
        @{ Case = 'wrongly cased tag'; Json = '[{"id":"10000000-0000-4000-8000-000000000001","name":"test","Tag":"Azure Local"}]' }
        @{ Case = 'object instead of array'; Json = '{"id":"10000000-0000-4000-8000-000000000001","name":"test"}' }
        @{ Case = 'empty array'; Json = '[]' }
        @{ Case = 'non-object entry'; Json = '[null]' }
        @{ Case = 'whitespace JSON'; Json = ' ' }
        @{ Case = 'unknown property'; Json = '[{"id":"10000000-0000-4000-8000-000000000001","name":"test","extra":"value"}]' }
        @{ Case = 'duplicate across tags'; Json = '[{"id":"ABCDEF01-ABCD-4ABC-8ABC-ABCDEF012345","name":"reserved","tag":"Azure Local"},{"id":"abcdef01-abcd-4abc-8abc-abcdef012345","name":"general"}]' }
    ) {
        $env:TEST_SUBSCRIPTION_IDS = $Json
        $env:FALLBACK_SUBSCRIPTION_ID_SECRET = $script:reserved.id
        { & $script:reservationScripts.subscriptions } | Should -Throw
        Should -Invoke Out-File -Exactly 0
    }

    It 'preserves secret-before-variable fallback only when no pool is configured' -ForEach @($false, $true) {
        $env:FALLBACK_SUBSCRIPTION_ID_VAR = $script:untagged.id
        if ($_) { $env:FALLBACK_SUBSCRIPTION_ID_SECRET = $script:general.id }
        & $script:reservationScripts.subscriptions
        $expected = if ($_) { $script:general.id } else { $script:untagged.id }
        $script:written['fixture-output'] | Should -Contain "subscriptionId=$expected"
    }

    It 'accepts an external e2e subscription override independently of the test pool' {
        $env:SUBSCRIPTION_IDS = '[]'
        $env:SELECTED_SUBSCRIPTION_ID = $script:general.id
        $env:SECRETS_CONTEXT = ConvertTo-Json -InputObject @{ ARM_SUBSCRIPTION_ID_OVERRIDE = $script:reserved.id } -Compress
        $env:VARS_CONTEXT = '{}'
        & $script:reservationScripts['e2e-test']
        $script:written['fixture-environment'] | Should -Contain "ARM_SUBSCRIPTION_ID=$($script:reserved.id)"
        $script:written['fixture-output'] | Should -Contain "subscriptionId=$($script:reserved.id)"
    }

    It 'rejects an invalid e2e subscription override before publishing its environment: <Value>' -ForEach @(
        @{ Value = 'not-a-guid' }
        @{ Value = '00000000-0000-0000-0000-000000000000' }
    ) {
        $env:SUBSCRIPTION_IDS = ConvertTo-Json -InputObject @($script:general) -Compress
        $env:SELECTED_SUBSCRIPTION_ID = $script:general.id
        $env:SECRETS_CONTEXT = ConvertTo-Json -InputObject @{ ARM_SUBSCRIPTION_ID_OVERRIDE = $Value } -Compress
        $env:VARS_CONTEXT = '{}'
        { & $script:reservationScripts['e2e-test'] } | Should -Throw '*OVERRIDE must be a nonempty subscription GUID*'
        Should -Invoke Out-File -Exactly 0
    }

    It 'ignores <Pool> identity overrides from <Source> in <Job> without exposing them to hooks or Terraform' -ForEach @(
        @{ Job = 'pr-check'; Source = 'secret'; Pool = 'outside' }
        @{ Job = 'integration-test'; Source = 'secret'; Pool = 'outside' }
        @{ Job = 'pr-check'; Source = 'variable'; Pool = 'outside' }
        @{ Job = 'integration-test'; Source = 'variable'; Pool = 'outside' }
        @{ Job = 'pr-check'; Source = 'secret'; Pool = 'inside' }
        @{ Job = 'integration-test'; Source = 'secret'; Pool = 'inside' }
        @{ Job = 'pr-check'; Source = 'variable'; Pool = 'inside' }
        @{ Job = 'integration-test'; Source = 'variable'; Pool = 'inside' }
    ) {
        $env:SUBSCRIPTION_IDS = ConvertTo-Json -InputObject @($script:general, $script:untagged) -Compress
        $env:SELECTED_SUBSCRIPTION_ID = $script:general.id
        $env:ACTIONS_ID_TOKEN_REQUEST_TOKEN = 'oidc-token'
        $env:ACTIONS_ID_TOKEN_REQUEST_URL = 'oidc-url'
        $vars = @{
            ARM_CLIENT_ID       = 'standard-client'
            ARM_TENANT_ID       = 'standard-tenant'
            ARM_SUBSCRIPTION_ID = $script:reserved.id
            MODULE_SETTING      = 'variable-value'
            PATH                = 'unsafe-path'
        }
        $secrets = @{
            ARM_CLIENT_ID         = 'legacy-client'
            ARM_TENANT_ID         = 'legacy-tenant'
            MODULE_SETTING        = 'secret-value'
            TEST_SUBSCRIPTION_IDS = (ConvertTo-Json -InputObject @($script:reserved, $script:general, $script:untagged) -Compress)
        }
        $overrides = @{
            ARM_CLIENT_ID_OVERRIDE              = 'untrusted-client'
            ARM_TENANT_ID_OVERRIDE              = 'untrusted-tenant'
            ARM_SUBSCRIPTION_ID_OVERRIDE        = $(if ($Pool -eq 'inside') { $script:untagged.id } else { $script:reserved.id })
            TF_VAR_arm_client_id_override       = 'untrusted-tf-client'
            TF_VAR_ARM_TENANT_ID_OVERRIDE       = 'untrusted-tf-tenant'
            TF_VAR_ARM_SUBSCRIPTION_ID_OVERRIDE = 'untrusted-tf-subscription'
        }
        if ($Source -eq 'secret') { $overrides.GetEnumerator() | ForEach-Object { $secrets[$_.Key] = $_.Value } }
        else { $overrides.GetEnumerator() | ForEach-Object { $vars[$_.Key] = $_.Value } }
        $env:VARS_CONTEXT = ConvertTo-Json -InputObject $vars -Compress
        $env:SECRETS_CONTEXT = ConvertTo-Json -InputObject $secrets -Compress
        & $script:reservationScripts[$Job]
        $writes = $script:written['fixture-environment']
        ($writes -join "`n") | Should -Not -Match '(?i)untrusted|(?:TF_VAR_)?ARM_(?:CLIENT_ID|TENANT_ID|SUBSCRIPTION_ID)_OVERRIDE'
        ($writes -join "`n") | Should -Match '(?s)ARM_CLIENT_ID<<[^\n]+\nstandard-client\n'
        ($writes -join "`n") | Should -Match '(?s)ARM_TENANT_ID<<[^\n]+\nstandard-tenant\n'
        ($writes -join "`n") | Should -Match '(?s)MODULE_SETTING<<[^\n]+\nsecret-value\n'
        $writes | Should -Not -Match '^PATH<<'
        $writes | Should -Contain 'SECRETS_CONTEXT={}'
        $writes | Should -Contain 'VARS_CONTEXT={}'
        $writes | Should -Contain 'ARM_OIDC_REQUEST_TOKEN=oidc-token'
        $writes | Should -Contain 'ARM_OIDC_REQUEST_URL=oidc-url'
        $writes | Should -Contain "ARM_SUBSCRIPTION_ID=$($script:general.id)"
        $script:written['fixture-output'] | Should -Contain "subscriptionId=$($script:general.id)"
        $poolWrite = @($writes | Where-Object { $_.StartsWith('TEST_SUBSCRIPTION_IDS<<') })
        $poolWrite | Should -HaveCount 1
        $poolWrite[0] | Should -Match ([regex]::Escape($env:SUBSCRIPTION_IDS))
        $poolWrite[0] | Should -Not -Match ([regex]::Escape($script:reserved.id))
    }

    It 'prefers only migrated variables while preserving secret precedence for credentials and legacy ARM defaults in <Job>' -ForEach @(
        @{ Job = 'pr-check' }
        @{ Job = 'integration-test' }
        @{ Job = 'e2e-test' }
    ) {
        $env:SUBSCRIPTION_IDS = ConvertTo-Json -InputObject @($script:general) -Compress
        $env:SELECTED_SUBSCRIPTION_ID = $script:general.id
        $env:VARS_CONTEXT = ConvertTo-Json -InputObject @{
            ARM_CLIENT_ID         = 'variable-client'
            ARM_TENANT_ID         = 'variable-tenant'
            TEST_SUBSCRIPTION_IDS = $env:SUBSCRIPTION_IDS
            ARM_CLIENT_SECRET     = 'variable-placeholder'
            MODULE_SETTING        = 'variable-setting'
        } -Compress
        $env:SECRETS_CONTEXT = ConvertTo-Json -InputObject @{
            ARM_CLIENT_ID         = 'stale-secret-client'
            ARM_TENANT_ID         = 'stale-secret-tenant'
            TEST_SUBSCRIPTION_IDS = 'stale-secret-pool'
            ARM_CLIENT_SECRET     = 'fixture-secret'
            MODULE_SETTING        = 'secret-setting'
        } -Compress
        & $script:reservationScripts[$Job]
        $writes = $script:written['fixture-environment'] -join "`n"
        $writes | Should -Match '(?s)ARM_CLIENT_ID<<[^\n]+\nvariable-client\n'
        $writes | Should -Match '(?s)ARM_TENANT_ID<<[^\n]+\nvariable-tenant\n'
        $writes | Should -Match '(?s)ARM_CLIENT_SECRET<<[^\n]+\nfixture-secret\n'
        $writes | Should -Match '(?s)MODULE_SETTING<<[^\n]+\nsecret-setting\n'
        $writes | Should -Not -Match 'stale-secret|variable-placeholder'
    }

    It 'keeps legacy identity secrets usable when migrated variables are <State> in <Job>' -ForEach @(
        @{ Job = 'pr-check'; State = 'absent' }
        @{ Job = 'integration-test'; State = 'absent' }
        @{ Job = 'e2e-test'; State = 'absent' }
        @{ Job = 'pr-check'; State = 'empty' }
        @{ Job = 'integration-test'; State = 'empty' }
        @{ Job = 'e2e-test'; State = 'empty' }
    ) {
        $env:SUBSCRIPTION_IDS = ConvertTo-Json -InputObject @($script:general) -Compress
        $env:SELECTED_SUBSCRIPTION_ID = $script:general.id
        $env:VARS_CONTEXT = if ($State -eq 'absent') { '{}' } else {
            '{"ARM_CLIENT_ID":"","ARM_TENANT_ID":""}'
        }
        $env:SECRETS_CONTEXT = '{"ARM_CLIENT_ID":"legacy-client","ARM_TENANT_ID":"legacy-tenant"}'
        & $script:reservationScripts[$Job]
        $writes = $script:written['fixture-environment'] -join "`n"
        $writes | Should -Match '(?s)ARM_CLIENT_ID<<[^\n]+\nlegacy-client\n'
        $writes | Should -Match '(?s)ARM_TENANT_ID<<[^\n]+\nlegacy-tenant\n'
    }

    It 'keeps the <Source> General override and replaces an unfiltered ambient pool for e2e' -ForEach @(
        @{ Source = 'secret' }
        @{ Source = 'variable' }
    ) {
        $env:SUBSCRIPTION_IDS = ConvertTo-Json -InputObject @($script:general, $script:untagged) -Compress
        $env:SELECTED_SUBSCRIPTION_ID = $script:general.id
        $vars = @{
            ARM_SUBSCRIPTION_ID          = $script:reserved.id
            ARM_SUBSCRIPTION_ID_OVERRIDE = $script:untagged.id
            ARM_CLIENT_ID_OVERRIDE       = 'variable-client'
            ARM_TENANT_ID_OVERRIDE       = 'variable-tenant'
        }
        $secrets = @{
            TEST_SUBSCRIPTION_IDS = (ConvertTo-Json -InputObject @($script:reserved, $script:general, $script:untagged) -Compress)
        }
        if ($Source -eq 'secret') {
            $vars.ARM_SUBSCRIPTION_ID_OVERRIDE = $script:general.id
            $secrets.ARM_SUBSCRIPTION_ID_OVERRIDE = $script:untagged.id
            $secrets.ARM_CLIENT_ID_OVERRIDE = 'secret-client'
            $secrets.ARM_TENANT_ID_OVERRIDE = 'secret-tenant'
        }
        $env:VARS_CONTEXT = ConvertTo-Json -InputObject $vars -Compress
        $env:SECRETS_CONTEXT = ConvertTo-Json -InputObject $secrets -Compress
        & $script:reservationScripts['e2e-test']
        $writes = $script:written['fixture-environment']
        $client = if ($Source -eq 'secret') { 'secret-client' } else { 'variable-client' }
        $tenant = if ($Source -eq 'secret') { 'secret-tenant' } else { 'variable-tenant' }
        $writes | Should -Contain "ARM_CLIENT_ID=$client"
        $writes | Should -Contain "ARM_TENANT_ID=$tenant"
        $writes | Should -Contain "ARM_SUBSCRIPTION_ID=$($script:untagged.id)"
        $script:written['fixture-output'] | Should -Contain "subscriptionId=$($script:untagged.id)"
        $poolWrite = @($writes | Where-Object { $_.StartsWith('TEST_SUBSCRIPTION_IDS<<') })
        $poolWrite | Should -HaveCount 1
        $poolWrite[0] | Should -Match ([regex]::Escape($env:SUBSCRIPTION_IDS))
        $poolWrite[0] | Should -Not -Match ([regex]::Escape($script:reserved.id))
    }

    It 'rejects a missing or inconsistent selected pool before <Job> can fall back to ambient ARM settings' -ForEach @(
        @{ Job = 'pr-check' }
        @{ Job = 'integration-test' }
        @{ Job = 'e2e-test' }
    ) {
        $env:SUBSCRIPTION_IDS = '[]'
        $env:SELECTED_SUBSCRIPTION_ID = $script:reserved.id
        $env:SECRETS_CONTEXT = ConvertTo-Json -InputObject @{ ARM_SUBSCRIPTION_ID = $script:reserved.id } -Compress
        $env:VARS_CONTEXT = '{}'
        { & $script:reservationScripts[$Job] } | Should -Throw '*published General test pool*'
        Should -Invoke Out-File -Exactly 0
    }

    It 'replaces a stale ambient default with the selected General subscription in <Job>' -ForEach @(
        @{ Job = 'pr-check' }
        @{ Job = 'integration-test' }
        @{ Job = 'e2e-test' }
    ) {
        $env:SUBSCRIPTION_IDS = ConvertTo-Json -InputObject @($script:general, $script:untagged) -Compress
        $env:SELECTED_SUBSCRIPTION_ID = $script:general.id
        $env:SECRETS_CONTEXT = ConvertTo-Json -InputObject @{ ARM_SUBSCRIPTION_ID = $script:reserved.id } -Compress
        $env:VARS_CONTEXT = '{}'
        & $script:reservationScripts[$Job]
        $script:written['fixture-environment'] | Should -Contain "ARM_SUBSCRIPTION_ID=$($script:general.id)"
        $script:written['fixture-environment'] | Should -Not -Contain "ARM_SUBSCRIPTION_ID=$($script:reserved.id)"
        $script:written['fixture-output'] | Should -Contain "subscriptionId=$($script:general.id)"
    }

    It 'aliases Terraform variable names and binds subscription_id to the selected pool in <Job>' -ForEach @(
        @{ Job = 'pr-check' }
        @{ Job = 'integration-test' }
    ) {
        $env:SUBSCRIPTION_IDS = ConvertTo-Json -InputObject @($script:general) -Compress
        $env:SELECTED_SUBSCRIPTION_ID = $script:general.id
        $env:VARS_CONTEXT = ConvertTo-Json -InputObject @{
            TF_VAR_AKS_ARC_NAME        = 'policy-only-cluster'
            TF_VAR_RESOURCE_GROUP_NAME = 'policy-only-rg'
            TF_VAR_lowercase           = 'already-lowercase'
            TF_VAR_SUBSCRIPTION_ID     = $script:reserved.id
        } -Compress
        $env:SECRETS_CONTEXT = '{"TF_VAR_AKS_ARC_NAME":"secret-cluster"}'

        & $script:reservationScripts[$Job]

        $writes = $script:written['fixture-environment'] -join "`n"
        [regex]::IsMatch($writes, '(?s)TF_VAR_aks_arc_name<<[^\n]+\nsecret-cluster\n') | Should -BeTrue
        [regex]::IsMatch($writes, '(?s)TF_VAR_AKS_ARC_NAME<<[^\n]+\nsecret-cluster\n') | Should -BeTrue
        [regex]::IsMatch($writes, '(?s)TF_VAR_resource_group_name<<[^\n]+\npolicy-only-rg\n') | Should -BeTrue
        @($script:written['fixture-environment'] | Where-Object { $_ -clike 'TF_VAR_lowercase<<*' }) | Should -HaveCount 1
        $script:written['fixture-environment'][-1] | Should -BeExactly "TF_VAR_subscription_id=$($script:general.id)"
    }
}

Describe 'terraform-module automatic checks and fork isolation' {
    BeforeAll {
        $root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
        $workflowPath = Join-Path $root '.github' 'workflows' 'terraform-module.yml'
        $script:workflow = Get-Content -LiteralPath $workflowPath -Raw
        $module = Import-Module (Join-Path $root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -PassThru
        $null = & $module { Import-AvmPowerShellModule -Name powershell-yaml -Global }
        $script:definition = ConvertFrom-Yaml -Yaml $script:workflow
        $script:jobs = @{}
        foreach ($name in @('subscriptions', 'unit-test', 'pr-check', 'pr-check-fork', 'integration-test', 'discover-examples', 'e2e-test')) {
            $pattern = '(?ms)^  ' + [regex]::Escape($name) + ':\r?\n.*?(?=^  [A-Za-z][\w-]*:\r?\n|\z)'
            $block = [regex]::Match($script:workflow, $pattern)
            if (-not $block.Success) { throw "Could not isolate the $name job block." }
            $script:jobs[$name] = $block.Value
        }
        $unitRun = [regex]::Match(
            $script:jobs['unit-test'],
            '(?m)^      - name: Unit tests\r?\n        shell: pwsh\r?\n        run: \|\r?\n(?<code>(?:^          .*\r?\n|^\r?\n)*)')
        if (-not $unitRun.Success -or [string]::IsNullOrWhiteSpace($unitRun.Groups['code'].Value)) {
            throw 'Could not isolate the unit-test script.'
        }
        $script:unitTestScript = [scriptblock]::Create(($unitRun.Groups['code'].Value -replace '(?m)^          ', ''))
        $run = [regex]::Match(
            $script:jobs['pr-check-fork'],
            '(?m)^      - name: Run PR check without policy\r?\n        shell: pwsh\r?\n        run: \|\r?\n(?<code>(?:^          .*\r?\n|^\r?\n)*)')
        if (-not $run.Success -or [string]::IsNullOrWhiteSpace($run.Groups['code'].Value)) {
            throw 'Could not isolate the fork pr-check script.'
        }
        $script:forkCheckScript = [scriptblock]::Create(($run.Groups['code'].Value -replace '(?m)^          ', ''))
    }

    BeforeEach {
        $script:savedRunnerTemp = [Environment]::GetEnvironmentVariable('RUNNER_TEMP', 'Process')
        $env:RUNNER_TEMP = $TestDrive
    }

    AfterEach {
        $restore = if ($null -eq $script:savedRunnerTemp) { [NullString]::Value } else { $script:savedRunnerTemp }
        [Environment]::SetEnvironmentVariable('RUNNER_TEMP', $restore, 'Process')
    }

    It 'runs <Job> independently with read-only permissions and no protected environment' -ForEach @(
        @{ Job = 'unit-test' }
        @{ Job = 'pr-check-fork' }
    ) {
        $block = $script:jobs[$Job]
        $block | Should -Match '(?m)^    runs-on: ubuntu-latest\r?$'
        $block | Should -Match '(?m)^    permissions:\r?\n      contents: read\r?\n    env:'
        $block | Should -Not -Match 'environment:|id-token:|azure/login@|SELECTED_SUBSCRIPTION|register-features'
        $block | Should -Not -Match '\$\{\{\s*(?:secrets|vars)\.'
        @($script:definition.jobs[$Job].permissions.Keys) | Should -Be @('contents')
        $script:definition.jobs[$Job].permissions.contents | Should -BeExactly 'read'
    }

    It 'does not grant Checks API access to PR check jobs' {
        $trusted = $script:definition.jobs['pr-check']
        $trusted.permissions.Contains('checks') | Should -BeFalse
        $trusted.permissions.contents | Should -BeExactly 'read'
        $trusted.permissions.'id-token' | Should -BeExactly 'write'
        $trusted.steps[-1].Contains('env') | Should -BeFalse
        $script:definition.jobs['pr-check-fork'].permissions.Contains('checks') | Should -BeFalse
    }

    It 'overrides inherited credential contexts and disables OIDC in <Job>' -ForEach @(
        @{ Job = 'unit-test' }
        @{ Job = 'pr-check-fork' }
    ) {
        $environment = $script:definition.jobs[$Job].env
        @($environment.Keys | Sort-Object) | Should -Be @('ARM_USE_OIDC', 'SECRETS_CONTEXT', 'VARS_CONTEXT')
        $environment.SECRETS_CONTEXT | Should -BeExactly '{}'
        $environment.VARS_CONTEXT | Should -BeExactly '{}'
        $environment.ARM_USE_OIDC | Should -BeExactly 'false'
    }

    It 'runs exactly one unit-test job on every invocation without branch, draft, or event gates' {
        @($script:definition.jobs.Keys | Where-Object { $_ -like 'unit-test*' }) | Should -Be @('unit-test')
        $job = $script:definition.jobs['unit-test']
        foreach ($key in @('environment', 'continue-on-error')) {
            $job.Contains($key) | Should -BeFalse
        }
        $job.steps | Should -HaveCount 4
        foreach ($step in $job.steps) {
            $step.Contains('if') | Should -BeFalse
            $step.Contains('continue-on-error') | Should -BeFalse
        }
        $script:jobs['unit-test'] | Should -Not -Match 'Prepare test environment|ConvertFrom-Context|github\.event'
        $script:jobs['unit-test'] | Should -Match '(?m)^\s+avm -SkipModuleVersionCheck test unit\r?$'
        $script:jobs['unit-test'] | Should -Match '(?m)^          persist-credentials: false\r?$'
    }

    It 'removes the workflow telemetry opt-out for the unit test command only' {
        $previousTelemetry = [Environment]::GetEnvironmentVariable('TF_VAR_enable_telemetry', 'Process')
        try {
            [Environment]::SetEnvironmentVariable('TF_VAR_enable_telemetry', 'false', 'Process')
            $script:unitTestTelemetry = $null
            $result = & {
                function Import-Module {
                    param([string] $Name)
                    $Name | Should -BeExactly (Join-Path $env:RUNNER_TEMP 'avm-authoring' 'Avm.Authoring.psd1')
                }
                function Invoke-UnitTestCommand {
                    param([switch] $SkipModuleVersionCheck, [string] $Verb, [string] $Tier)
                    $SkipModuleVersionCheck | Should -BeTrue
                    $script:unitTestTelemetry = [Environment]::GetEnvironmentVariable('TF_VAR_enable_telemetry', 'Process')
                    [pscustomobject]@{
                        Verb = $Verb
                        Tier = $Tier
                    }
                }
                Set-Alias -Name avm -Value Invoke-UnitTestCommand -Scope Local

                & $script:unitTestScript
            }

            $result.Verb | Should -BeExactly 'test'
            $result.Tier | Should -BeExactly 'unit'
            $script:unitTestTelemetry | Should -BeNullOrEmpty
            $script:definition.env.TF_VAR_enable_telemetry | Should -BeExactly 'false'
        }
        finally {
            $restore = if ($null -eq $previousTelemetry) { [NullString]::Value } else { $previousTelemetry }
            [Environment]::SetEnvironmentVariable('TF_VAR_enable_telemetry', $restore, 'Process')
        }
    }

    It 'binds subscription selection to the validated module context and protected environment' {
        $script:definition.jobs.subscriptions.environment |
            Should -BeExactly 'no-approval'
        $script:definition.jobs.subscriptions.needs | Should -Be 'validate-inputs'
        foreach ($job in @('pr-check', 'pr-check-fork')) {
            foreach ($step in $script:definition.jobs[$job].steps) {
                $step.Contains('if') | Should -BeFalse
                $step.Contains('continue-on-error') | Should -BeFalse
            }
        }
    }

    It 'uses the existing cache setup and non-persistent checkout for fork pr-check' {
        $script:jobs['unit-test'] | Should -Match '(?m)^        run: &configure-avm-tool-cache \|\r?$'
        $script:jobs['pr-check-fork'] | Should -Match '(?m)^        run: \*configure-avm-tool-cache\r?$'
        $script:jobs['pr-check-fork'] | Should -Match '(?m)^          persist-credentials: false\r?$'
        $script:jobs['pr-check-fork'] | Should -Not -Match 'continue-on-error:|Prepare test environment'
    }

    It 'rejects an older module before invoking any checks' {
        & {
            function Import-Module {
                param([string] $Name)
                $Name | Should -BeExactly (Join-Path $env:RUNNER_TEMP 'avm-authoring' 'Avm.Authoring.psd1')
            }
            function Invoke-AvmPrCheck { param([string] $Path) }
            function Invoke-ForkCheckTestCommand { throw 'Checks must not execute with an older module.' }
            Set-Alias -Name avm -Value Invoke-ForkCheckTestCommand -Scope Local

            { & $script:forkCheckScript } | Should -Throw '*Fork checks require an Avm.Authoring release with -ExcludeSteps*'
        }
    }

    It 'runs the composite command excluding only policy with a compatible module and <AliasState>' -ForEach @(
        @{ AliasState = 'no inherited alias'; InheritedAlias = $false }
        @{ AliasState = 'an inherited alias'; InheritedAlias = $true }
    ) {
        param($InheritedAlias)
        $result = & {
            if ($InheritedAlias) {
                function Invoke-UnexpectedForkCheck { throw 'The inherited avm alias must not execute.' }
                Set-Alias -Name avm -Value Invoke-UnexpectedForkCheck -Scope Local
            }
            & {
                function Import-Module {
                    param([string] $Name)
                    $Name | Should -BeExactly (Join-Path $env:RUNNER_TEMP 'avm-authoring' 'Avm.Authoring.psd1')
                }
                function Invoke-AvmPrCheck { param([string[]] $ExcludeSteps) }
                function Invoke-ForkCheckTestCommand {
                    param([switch] $SkipModuleVersionCheck, [string] $Verb, [string[]] $ExcludeSteps)
                    $SkipModuleVersionCheck | Should -BeTrue
                    [pscustomobject]@{ Verb = $Verb; Exclusions = $ExcludeSteps }
                }
                Set-Alias -Name avm -Value Invoke-ForkCheckTestCommand -Scope Local

                & $script:forkCheckScript
            }
        }
        $result.Verb | Should -Be 'pr-check'
        $result.Exclusions | Should -Be @('check policy')
    }

    It 'retains the non-fork gate for <Job>' -ForEach @(
        @{ Job = 'subscriptions' }
        @{ Job = 'pr-check' }
        @{ Job = 'integration-test' }
    ) {
        $script:definition.jobs[$Job].if | Should -Match 'github\.event\.pull_request\.head\.repo\.fork == false'
    }

    It 'preserves normal-branch pr-check credentials, OIDC environment, and the full command' {
        $script:jobs['pr-check'] | Should -Match 'environment: pr-check'
        $script:definition.jobs['pr-check'].needs | Should -Contain 'subscriptions'
        $script:jobs['pr-check'] | Should -Match '(?m)^      id-token: write\r?$'
        $script:jobs['pr-check'] | Should -Match '(?m)^          avm -SkipModuleVersionCheck pr-check\r?$'
        $script:jobs['pr-check'] | Should -Not -Match 'ExcludeSteps|unprivileged-environment'
        $script:jobs['pr-check'] | Should -Match 'ConvertFrom-Context \$env:SECRETS_CONTEXT'
        $script:jobs['pr-check'] | Should -Match 'ConvertFrom-Context \$env:VARS_CONTEXT'
    }
}

Describe 'terraform-module required Azure feature registration' {
    BeforeAll {
        $workflowPath = Join-Path $PSScriptRoot '..' '..' '..' '..' '.github' 'workflows' 'terraform-module.yml'
        $script:workflow = Get-Content -LiteralPath $workflowPath -Raw
        $script:jobs = @{}
        foreach ($name in @('subscriptions', 'unit-test', 'pr-check', 'integration-test', 'e2e-test', 'upgrade-test')) {
            $pattern = '(?ms)^  ' + [regex]::Escape($name) + ':\r?\n.*?(?=^  [A-Za-z][\w-]*:\r?\n|\z)'
            $block = [regex]::Match($script:workflow, $pattern)
            if (-not $block.Success) {
                throw "Could not isolate the $name job block."
            }
            $script:jobs[$name] = $block.Value
        }
    }

    It 'never signs in to Azure or registers features in selector, unit, or pr-check jobs' -ForEach @(
        @{ Job = 'subscriptions' }
        @{ Job = 'unit-test' }
        @{ Job = 'pr-check' }
    ) {
        $script:jobs[$Job] | Should -Not -Match 'azure/login@|register-features|Register required features'
    }

    It 'adds pinned Azure login only to the protected deployment test jobs' {
        ([regex]::Matches($script:workflow, 'uses: azure/login@7ddb5af1ef8758cf1353cf3b42f940aee27ba21c')).Count |
            Should -Be 8
        $script:jobs['integration-test'] |
            Should -Match 'environment: integration-test'
        $script:jobs['e2e-test'] |
            Should -Match 'environment: examples-test-execution'
        $script:jobs['upgrade-test'] |
            Should -Match 'environment: examples-test-execution'
        $script:workflow | Should -Not -Match '(?i)feature unregister|provider unregister'
    }

    It 'uses the effective test identity and the correct selected subscription in <Job>' -ForEach @(
        @{ Job = 'integration-test'; Selection = 'steps.test-environment.outputs.subscriptionId' }
        @{ Job = 'e2e-test'; Selection = '' }
    ) {
        $block = $script:jobs[$Job]
        $block | Should -Match 'client-id: \$\{\{ env\.ARM_CLIENT_ID \}\}'
        $block | Should -Match 'tenant-id: \$\{\{ env\.ARM_TENANT_ID \}\}'
        if ($Job -ceq 'integration-test') {
            $block | Should -Match ('subscription-id: \$\{\{ ' + [regex]::Escape($Selection) + ' \}\}')
            $block | Should -Match ('SELECTED_SUBSCRIPTION_ID: \$\{\{ ' + [regex]::Escape($Selection) + ' \}\}')
        }
        else {
            $conditional =
                'steps.azure-local-lock.outputs.enabled == ''true'' && steps.azure-local-lock.outputs.subscriptionId || steps.test-environment.outputs.subscriptionId'
            $block | Should -Match 'subscription-id: \$\{\{ steps\.azure-local-lock\.outputs\.subscriptionId \}\}'
            $block | Should -Match ('subscription-id: \$\{\{ ' + [regex]::Escape($conditional) + ' \}\}')
            $block | Should -Match ('SELECTED_SUBSCRIPTION_ID: \$\{\{ ' + [regex]::Escape($conditional) + ' \}\}')
        }
        ([regex]::Matches($block, "if: steps.required-features.outputs.required == 'true'")).Count |
            Should -Be 2
    }

    It 'checks manifest shape and effective subscription offline before allowing Azure login' {
        $block = $script:jobs['integration-test']
        $block | Should -Match "Test-Path -LiteralPath '.required-features.json' -PathType Leaf"
        $block | Should -Match 'ConvertFrom-Json.+-NoEnumerate'
        $block | Should -Match '\$features.Count -eq 0\) \{'
        $block | Should -Match '\$selected -ne \$effective'
        $block | Should -Match '\$env:ARM_CLIENT_ID'
        $block | Should -Match '\$env:ARM_TENANT_ID'
        $block | Should -Match 'Register-AvmFeature -SubscriptionId \$env:SELECTED_SUBSCRIPTION_ID -SkipModuleVersionCheck -WhatIf'
        $block | Should -Match '\$preview.FeaturesTotal -ne \$features.Count'
        $block | Should -Match '''required=true'' \| Out-File -FilePath \$env:GITHUB_OUTPUT'
        $script:jobs['e2e-test'] | Should -Match 'run: \*check-required-features'
    }

    It 'installs the module, checks the per-job selection, logs in, registers, then tests in <Job>' -ForEach @(
        @{ Job = 'integration-test'; Test = 'Integration tests' }
        @{ Job = 'e2e-test'; Test = 'Run end-to-end tests' }
    ) {
        $block = $script:jobs[$Job]
        $names = @(
            'Download prepared authoring runtime'
            'Validate required features offline'
            'Azure login for required features'
            'Register required features'
            $Test
        )
        $positions = @($names | ForEach-Object { $block.IndexOf("- name: $_") })
        foreach ($position in $positions) {
            $position | Should -BeGreaterOrEqual 0
        }
        for ($index = 1; $index -lt $positions.Count; $index++) {
            $positions[$index] | Should -BeGreaterThan $positions[$index - 1]
        }
        $block | Should -Match 'avm -SkipModuleVersionCheck register-features --subscription-id \$env:SELECTED_SUBSCRIPTION_ID|run: \*register-required-features'
    }
}

Describe 'Terraform upgrade test jobs' {
    BeforeAll {
        $root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
        $module = Import-Module (Join-Path $root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -PassThru
        $null = & $module { Import-AvmPowerShellModule -Name powershell-yaml -Global }
        $script:upgradeJobs = @{}
        foreach ($name in @('terraform-module.yml', 'terraform-monorepo-upgrade.yml')) {
            $script:upgradeJobs[$name] = (ConvertFrom-Yaml (Get-Content -Raw -LiteralPath (Join-Path $root '.github' 'workflows' $name))).jobs
        }
        $jobs = $script:upgradeJobs['terraform-module.yml']
        $script:listUpgradeScript = [scriptblock]::Create(($jobs['discover-upgrade-tests'].steps | Where-Object name -EQ 'List upgrade test examples').run)
        $script:runUpgradeScript = [scriptblock]::Create(($jobs['upgrade-test'].steps | Where-Object name -EQ 'Run upgrade test').run)
        $script:publishUpgradeScript = [scriptblock]::Create(($jobs['upgrade-test'].steps | Where-Object name -EQ 'Publish upgrade test report').run)
    }

    BeforeEach {
        $script:upgradeEnvironment = @{}
        foreach ($name in @('RUNNER_TEMP', 'GITHUB_OUTPUT', 'GITHUB_STEP_SUMMARY', 'MODULE_ID', 'UPGRADE_EXAMPLE', 'RUN_ATTEMPT')) {
            $script:upgradeEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        $env:RUNNER_TEMP = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $env:RUNNER_TEMP
        $env:GITHUB_OUTPUT = Join-Path $env:RUNNER_TEMP 'output'
        $env:GITHUB_STEP_SUMMARY = Join-Path $env:RUNNER_TEMP 'summary.md'
        $env:MODULE_ID = 'avm-res-a-b'
        $script:upgradeResults = Join-Path $env:RUNNER_TEMP 'upgrade-test-results' $env:MODULE_ID
        Mock Import-Module {}
        Mock Write-Host {}
        Mock avm { $script:listedUpgrades }
    }

    AfterEach {
        foreach ($name in $script:upgradeEnvironment.Keys) {
            $value = $script:upgradeEnvironment[$name]
            [Environment]::SetEnvironmentVariable($name, ($null -eq $value ? [NullString]::Value : $value), 'Process')
        }
    }

    It 'gives <Workflow> only the access each upgrade job needs' -ForEach @(
        @{ Workflow = 'terraform-module.yml'; Environment = 'examples-test-execution'; Id = '${{ github.event.repository.name }}' }
        @{ Workflow = 'terraform-monorepo-upgrade.yml'; Environment = '${{ inputs.environmentName }}'; Id = '${{ inputs.moduleId }}' }
    ) {
        $jobs = $script:upgradeJobs[$Workflow]
        $discover = $jobs['discover-upgrade-tests']
        $discover.Contains('environment') | Should -BeFalse
        @($discover.permissions.Keys) | Should -Be @('contents')
        $discover.permissions.contents | Should -BeExactly 'read'
        $discover.steps[-1].with.name | Should -BeExactly "upgrade-test-list-$Id"

        $test = $jobs['upgrade-test']
        $test.environment | Should -BeExactly $Environment
        @($test.permissions.Keys | Sort-Object) | Should -Be @('contents', 'id-token')
        $test.permissions.contents | Should -BeExactly 'read'
        $test.strategy.'fail-fast' | Should -BeFalse
        $test.steps[-1].if | Should -BeExactly 'always()'
        $test.steps[-1].with.name | Should -BeExactly "upgrade-test-report-$Id.`${{ matrix.testCase.Name }}"
        foreach ($job in $discover, $test) {
            $job.steps[-1].with.path | Should -BeExactly '${{ runner.temp }}/upgrade-test-results'
            ($job.steps | Where-Object { $_['env'] -and $_.env.Contains('MODULE_ID') }).env.MODULE_ID | Should -BeExactly $Id
        }
        @($jobs.Values | Where-Object { $_['permissions'] -and $_.permissions.Contains('pull-requests') -and
                $_.name -like '*upgrade*' -and $_.name -cne 'Report upgrade tests' }) | Should -BeNullOrEmpty
    }

    It 'comments from a job that runs only the workflow revision of Tools' {
        $report = $script:upgradeJobs['terraform-module.yml']['upgrade-report']
        $report.Contains('environment') | Should -BeFalse
        @($report.permissions.Keys | Sort-Object) | Should -Be @('contents', 'pull-requests')
        $report.steps | Should -HaveCount 2
        $report.steps[0].with.repository | Should -BeExactly '${{ job.workflow_repository }}'
        $report.steps[0].with.ref | Should -BeExactly '${{ job.workflow_sha }}'
        $report.steps[1].uses | Should -BeExactly './.avm-tools/.github/actions/report-upgrade-tests'
    }

    It 'signs in again before cleaning up a failed or cancelled upgrade test' {
        $steps = $script:upgradeJobs['terraform-module.yml']['upgrade-test'].steps
        $names = [string[]]@($steps | ForEach-Object name)
        $signIn = [array]::IndexOf($names, 'Renew Azure sign-in to clean up')
        $signIn | Should -BeGreaterThan ([array]::IndexOf($names, 'Run upgrade test'))
        $steps[$signIn].if | Should -BeExactly '${{ always() && (cancelled() || failure()) && steps.upgrade.outcome != ''skipped'' }}'
        $steps[$signIn + 1].name | Should -BeExactly 'Clean up interrupted upgrade test'
        $steps[$signIn + 1].if | Should -BeExactly '${{ always() && steps.cleanup-auth.outcome == ''success'' }}'
        $steps[$signIn + 1].run | Should -Match 'test upgrade --cleanup --workspace-path \$workspace'
    }

    It 'gives each listed example its own subscription and records the list: <Examples>' -ForEach @(
        @{ Examples = '["default","complete"]'; Matrix = '[{"Name":"default","SubscriptionIndex":0},{"Name":"complete","SubscriptionIndex":1}]' }
        @{ Examples = '["default"]'; Matrix = '[{"Name":"default","SubscriptionIndex":0}]' }
        @{ Examples = '[]'; Matrix = '[]' }
    ) {
        $script:listedUpgrades = $Examples
        & $script:listUpgradeScript
        (Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData).upgradeMatrix | Should -BeExactly $Matrix
        Get-Content -LiteralPath (Join-Path $script:upgradeResults 'examples.json') -Raw | Should -BeExactly $Examples
    }

    It 'rejects malformed upgrade test discovery: <Json>' -ForEach @(
        @{ Json = '' }
        @{ Json = '{"name":"default"}' }
        @{ Json = '["default",""]' }
        @{ Json = '[1]' }
        @{ Json = '["default","Default"]' }
        @{ Json = '["../default"]' }
    ) {
        $script:listedUpgrades = $Json
        { & $script:listUpgradeScript } | Should -Throw -ExceptionType ([IO.InvalidDataException])
        Test-Path -LiteralPath $env:GITHUB_OUTPUT | Should -BeFalse
    }

    It 'fails the job unless the upgrade test passed, so cleanup runs too: <Status>' -ForEach @(
        @{ Status = 'pass'; Fails = $false }
        @{ Status = 'inconclusive'; Fails = $true }
        @{ Status = 'skipped'; Fails = $true }
    ) {
        $env:UPGRADE_EXAMPLE = 'default'
        $script:upgradeStatus = $Status
        Mock avm { [pscustomobject]@{ Status = $script:upgradeStatus } } -ParameterFilter { $args -contains '--passthru' }
        if ($Fails) { { & $script:runUpgradeScript } | Should -Throw "*did not pass: $Status*" }
        else { { & $script:runUpgradeScript } | Should -Not -Throw }
    }

    It 'always leaves a report for this attempt to upload' {
        $env:RUN_ATTEMPT = '2'
        $env:UPGRADE_EXAMPLE = 'default'
        & $script:publishUpgradeScript
        Get-Content -LiteralPath (Join-Path $script:upgradeResults 'default.md') -Raw |
            Should -Match '### Upgrade test `default`: NO REPORT\n\n.+\(attempt 2\)'

        $env:UPGRADE_EXAMPLE = 'complete'
        $report = Join-Path $env:RUNNER_TEMP 'avm-upgrade' 'complete' 'upgrade-report.md'
        $null = New-Item -ItemType Directory -Path (Split-Path -Parent $report)
        [IO.File]::WriteAllText($report, "### Upgrade test ``complete``: PASS`n")
        & $script:publishUpgradeScript
        Get-Content -LiteralPath (Join-Path $script:upgradeResults 'complete.md') -Raw | Should -BeExactly "### Upgrade test ``complete``: PASS`n"
        $summary = Get-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Raw
        $summary | Should -Match '`default`: NO REPORT'
        $summary | Should -Match '`complete`: PASS'
    }
}

Describe 'CI workflow' {
    BeforeAll {
        $workflowRoot = Join-Path $PSScriptRoot '..' '..' '..' '..' '.github' 'workflows'
        $script:ciPath = Join-Path $workflowRoot 'ci-authoring.yml'
        $script:ci = Get-Content -LiteralPath $script:ciPath -Raw
        $script:workflowCi = Get-Content -LiteralPath (Join-Path $workflowRoot 'ci-workflows.yml') -Raw
    }

    It 'disables shared startup JIT profiles before CI PowerShell processes start' {
        $globalEnvironment = [regex]::Match($script:ci, '(?ms)^env:\r?\n(?<body>.*?)(?=^\S|\z)')
        $globalEnvironment.Success | Should -BeTrue
        $globalEnvironment.Groups['body'].Value |
            Should -Match "(?m)^  DOTNET_MultiCoreJitMinNumCpus: '7fffffff'\r?$"
        ([regex]::Matches($script:ci, '(?m)^\s*DOTNET_MultiCoreJitMinNumCpus:')).Count | Should -Be 1
        $script:ci | Should -Match 'run: \./build\.ps1 \$\{\{ matrix\.task \}\}'
        $script:ci | Should -Match 'run: \./build\.ps1 ci-component'
        $script:workflowCi | Should -Match 'run: \./build\.ps1 test-workflows'
        $script:ci | Should -Match 'run: \./build\.ps1 integration'
    }

    It 'keeps workflow-definition tests in a dedicated Ubuntu-only job' {
        $jobMatch = [regex]::Match($script:workflowCi, '(?ms)^  workflows:\r?\n.*?(?=^  [A-Za-z][\w-]*:\r?\n|\z)')
        $jobMatch.Success | Should -BeTrue
        $jobBlock = $jobMatch.Value

        $jobBlock | Should -Match '(?m)^    runs-on: ubuntu-latest\r?$'
        $jobBlock | Should -Not -Match 'matrix:'
        $jobBlock | Should -Match 'run: \./build\.ps1 test-workflows'
        $jobBlock | Should -Match 'name: test-results-workflows-ubuntu-latest'

        $script:workflowCi | Should -Match '(?m)^    needs: workflows\r?$'
        $script:ci | Should -Not -Match 'test-workflows'
    }

    It 'authenticates tflint plugin downloads so the shared macOS runner egress does not hit the GitHub API rate limit' {
        $script:ci | Should -Match 'GITHUB_TOKEN:\s*\$\{\{ github\.token \}\}'
    }

    It 'runs lint once in a dedicated Ubuntu job while retaining the three-OS test matrix' {
        $lint = [regex]::Match($script:ci, '(?ms)^  lint:\r?\n.*?(?=^  [A-Za-z][\w-]*:\r?\n|\z)')
        $unit = [regex]::Match($script:ci, '(?ms)^  unit:\r?\n.*?(?=^  [A-Za-z][\w-]*:\r?\n|\z)')
        $component = [regex]::Match($script:ci, '(?ms)^  component:\r?\n.*?(?=^  [A-Za-z][\w-]*:\r?\n|\z)')
        $lint.Success | Should -BeTrue
        $unit.Success | Should -BeTrue
        $component.Success | Should -BeTrue
        $lint.Value | Should -Match '(?m)^    runs-on: ubuntu-latest\r?$'
        $lint.Value | Should -Not -Match 'matrix:'
        $lint.Value | Should -Match 'Install-AvmBuildPrerequisites\.ps1 -IncludePSScriptAnalyzer'
        $lint.Value | Should -Match 'run: \./build\.ps1 lint'
        ([regex]::Matches($script:ci, '(?m)run: \./build\.ps1 lint\r?$')).Count | Should -Be 1
        $unit.Value | Should -Match 'os: ubuntu-latest'
        $unit.Value | Should -Match 'os: windows-latest'
        $unit.Value | Should -Match 'os: macos-latest'
        $unit.Value | Should -Match 'task: ci-coverage'
        $unit.Value | Should -Match 'task: ci-unit'
        $unit.Value | Should -Match 'run: \./build\.ps1 \$\{\{ matrix\.task \}\} -TestGroup Authoring'
        $unit.Value | Should -Match 'Upload coverage to GitHub'
        $unit.Value | Should -Match "matrix\.os == 'ubuntu-latest'"
        $unit.Value | Should -Match 'out/coverage/coverage\.cobertura\.xml'
        $component.Value | Should -Match 'os: \[ubuntu-latest, windows-latest, macos-latest\]'
        foreach ($job in @($unit, $component)) {
            $job.Value | Should -Match '(?m)^    timeout-minutes: 25\r?$'
            $job.Value | Should -Match 'fail-fast:\s*false'
            $job.Value | Should -Not -Match 'continue-on-error:\s*true'
            $job.Value | Should -Match 'Install-AvmBuildPrerequisites\.ps1 -IncludePSScriptAnalyzer'
        }
        $component.Value | Should -Match 'run: \./build\.ps1 ci-component -TestGroup Authoring'
    }

    It 'collects coverage in the Ubuntu unit leg without a duplicate test job' {
        $unit = [regex]::Match($script:ci, '(?ms)^  unit:\r?\n.*?(?=^  [A-Za-z][\w-]*:\r?\n|\z)')
        $unit.Success | Should -BeTrue
        $unit.Value | Should -Match 'task: ci-coverage'
        $unit.Value | Should -Match 'Upload coverage to GitHub'
        $script:ci | Should -Not -Match '(?m)^  coverage:\r?$'
        $script:ci | Should -Not -Match 'coverage-inputs'
        $script:ci | Should -Not -Match 'coverage-input\.zip'
    }

    It 'keeps both unit entry points behind the generated-documentation drift check' {
        $buildPath = Join-Path $PSScriptRoot '..' '..' '..' '..' 'build' 'avm.build.ps1'
        $build = Get-Content -LiteralPath $buildPath -Raw
        $build | Should -Match "(?m)^task 'ci-unit' 'docs-check', layout, test\r?$"
        $build | Should -Match "(?m)^task 'ci-coverage' 'docs-check', layout, coverage\r?$"
    }

    It 'uses the prerequisite installer in every CI test job type' {
        ([regex]::Matches(
            $script:ci,
            '\./scripts/Install-AvmBuildPrerequisites\.ps1')).Count | Should -Be 6
        ([regex]::Matches(
            $script:workflowCi,
            '\./scripts/Install-AvmBuildPrerequisites\.ps1')).Count | Should -Be 1
    }

    It 'installs pinned Bicep policy dependencies before integration acceptance only' {
        $integration = [regex]::Match($script:ci, '(?ms)^  bicep-integration:\r?\n.*?(?=^  [A-Za-z][\w-]*:\r?\n|\z)')
        $integration.Success | Should -BeTrue
        $integration.Value | Should -Match 'Install-AvmBuildPrerequisites\.ps1 -IncludeBicepPolicy -Confirm:\$false'
        ([regex]::Matches($script:ci, '-IncludeBicepPolicy')).Count | Should -Be 1
        $integration.Value.IndexOf('-IncludeBicepPolicy') |
            Should -BeLessThan $integration.Value.IndexOf('./build.ps1 integration')
    }

    It 'runs Bicep once per OS without cloud credentials and reports every integration group' {
        $bicep = [regex]::Match($script:ci, '(?ms)^  bicep-integration:\r?\n.*?(?=^  [A-Za-z][\w-]*:\r?\n|\z)').Value
        $terraform = [regex]::Match($script:ci, '(?ms)^  integration:\r?\n.*?(?=^  [A-Za-z][\w-]*:\r?\n|\z)').Value
        $bicep | Should -Match 'os: \[ubuntu-latest, windows-latest, macos-latest\]'
        $bicep | Should -Match 'integration -IntegrationGroup Bicep'
        $terraform | Should -Match 'integration -IntegrationGroup Terraform'
        $bicep | Should -Not -Match 'environment:|id-token:|azure/login|Add-MpPreference|fixture:'
        $bicep | Should -Match 'if: always\(\)'
        $bicep | Should -Match 'test-results-bicep-integration-'
        $script:ci | Should -Match 'needs: \[unit, component, integration, bicep-integration, native-qualification\]'
    }
}

Describe 'Release workflow' {
    BeforeAll {
        $releasePath = Join-Path $PSScriptRoot '..' '..' '..' '..' '.github' 'workflows' 'release.yml'
        $script:release = Get-Content -LiteralPath $releasePath -Raw
    }

    It 'runs on a schedule and allows manual runs without a release tag' {
        $script:release | Should -Match '(?m)^  schedule:\r?$'
        $script:release | Should -Match '(?m)^  workflow_dispatch:\r?$'
        $script:release | Should -Match '(?ms)^      release_tag:\r?\n' +
        '        description: .+\r?\n' +
        '        required: false\r?\n' +
        '        type: string\r?$'
    }

    It 'checks out trusted default-branch publisher code' {
        $script:release | Should -Match 'ref: \$\{\{ github\.event\.repository\.default_branch \}\}'
    }

    It 'downloads the exact MCR version and delegates publication to the validated script' {
        $script:release | Should -Match '\./scripts/Get-AvmAuthoringGalleryPlan\.ps1'
        $script:release | Should -Match 'Save-PSResource -Name Avm\.Authoring -Version \$version -Repository AvmMcr'
        $script:release | Should -Not -Match 'gh release download'
        $script:release | Should -Match '\./scripts/Publish-AvmAuthoring\.ps1'
    }

    It 'preserves environment protection and serializes Gallery runs' {
        $script:release | Should -Match '(?m)^\s+environment: psgallery\r?$'
        $script:release | Should -Match '(?m)^\s+group: psgallery\r?$'
        $script:release | Should -Match '(?m)^\s+cancel-in-progress: false\r?$'
    }

    It 'does not rebuild, upload, create, edit, or promote the release' {
        $script:release | Should -Not -Match '\./build\.ps1'
        $script:release | Should -Not -Match 'gh release (create|upload|edit)'
        $script:release | Should -Not -Match 'contents: write'
    }
}
