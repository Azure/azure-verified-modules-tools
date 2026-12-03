#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

Describe 'terraform-module reusable workflow' {
    BeforeAll {
        $script:workflowPath = Join-Path $PSScriptRoot '..' '..' '..' '..' '.github' 'workflows' 'terraform-module.yml'
        $script:workflow = Get-Content -LiteralPath $script:workflowPath -Raw

        $jobMatch = [regex]::Match($script:workflow, '(?ms)^  e2e-test:\r?\n.*?(?=^  [A-Za-z][\w-]*:\r?\n|\z)')
        if (-not $jobMatch.Success) { throw 'Could not isolate the e2e-test job block.' }
        $script:e2eJob = $jobMatch.Value
        $discoveryMatch = [regex]::Match($script:workflow, '(?ms)^  discover-examples:\r?\n.*?(?=^  [A-Za-z][\w-]*:\r?\n|\z)')
        if (-not $discoveryMatch.Success) { throw 'Could not isolate the discover-examples job block.' }
        $script:discoveryJob = $discoveryMatch.Value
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

    It 'fans e2e out across a per-example matrix that does not fail fast' {
        $script:workflow | Should -Match 'fail-fast:\s*false'
        $script:workflow | Should -Match 'testCase:\s*\$\{\{ fromJson\(needs\.select-e2e-tests\.outputs\.deploymentMatrix\) \}\}'
        $script:workflow | Should -Match "E2E test \(\$\{\{ matrix\.testCase\.IsRequired && 'required' \|\| 'optional' \}\}\): \$\{\{ matrix\.testCase\.Name \}\} - \$\{\{ matrix\.testCase\.SubscriptionName \}\}"
        $script:workflow | Should -Match 'avm -SkipModuleVersionCheck test e2e --example'
    }

    It 'skips the e2e matrix when no runnable examples were discovered' {
        $script:e2eJob | Should -Match "needs\.select-e2e-tests\.outputs\.deploymentMatrix != '\[\]'"
    }

    It 'keeps e2e execution on a static environment separate from unprivileged discovery' {
        $script:e2eJob | Should -Match '(?m)^    environment: examples-test-execution\r?$'
        $script:workflow | Should -Not -Match 'environment:\s*.*\$\{\{\s*matrix\.'
    }

    It 'keeps the whole e2e matrix dependent on successful discovery' {
        $script:e2eJob | Should -Match 'needs:\s*\[bootstrap, subscriptions, discover-examples, select-e2e-tests\]'
        $script:e2eJob | Should -Not -Match 'always\(\)|cancelled\(\)|failure\(\)|continue-on-error:'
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

    It 'delegates Terraform module-gate reporting and enforcement to the immutable shared action' {
        $gateMatch = [regex]::Match($script:workflow, '(?ms)^  module-gate:\r?\n.*?(?=^  [A-Za-z][\w-]*:\r?\n|\z)')
        $gateMatch.Success | Should -BeTrue
        $gate = $gateMatch.Value

        $gate | Should -Match '(?m)^    name: Report check status\r?$'
        $gate | Should -Match '(?m)^    if: always\(\)\r?$'
        $gate | Should -Match '(?m)^    needs: \[bootstrap, subscriptions, unit-test, pr-check, pr-check-fork, integration-test, discover-examples, select-e2e-tests, e2e-test\]\r?$'
        $gate | Should -Match '(?m)^    permissions:\r?\n      pull-requests: write\r?$'
        ([regex]::Matches($gate, '(?m)^      - name:')).Count | Should -Be 1
        ([regex]::Matches($gate, '(?m)^\s+uses:\s+Azure/azure-verified-modules-tools/\.github/actions/report-check-status@[0-9a-f]{40}\r?$')).Count | Should -Be 1
        $gate | Should -Match '(?m)^          ecosystem: terraform\r?$'
        $gate | Should -Match '(?m)^          results: \$\{\{ toJSON\(needs\) \}\}\r?$'
        $gate | Should -Not -Match '(?m)^        (run|shell):|actions/github-script|azure/login|actions/checkout|ACTIONS_ID_TOKEN|secrets:|id-token:'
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
        $script:exampleScript = [scriptblock]::Create($script:gatesWorkflow.jobs['e2e-test'].steps[-1].run)
    }

    BeforeEach {
        $script:gateEnvironment = @{}
        foreach ($name in @(
            'EVENT_NAME', 'PR_LABELS', 'IS_FORK', 'UPGRADE_TESTS', 'RUNNER_TEMP', 'GITHUB_OUTPUT', 'GITHUB_REPOSITORY',
            'E2E_EXAMPLE', 'SUBSCRIPTIONS', 'SUBSCRIPTION_OVERRIDE', 'REQUIRED_EXAMPLES', 'OPTIONAL_EXAMPLES', 'RUN_OPTIONAL'
        )) {
            $script:gateEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        $env:EVENT_NAME = 'pull_request'
        $env:PR_LABELS = '[]'
        $env:IS_FORK = 'false'
        $env:UPGRADE_TESTS = 'false'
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

    It 'refuses merge-group deployment authorization and preserves privileged job trust guards' {
        $env:EVENT_NAME = 'merge_group'
        $env:PR_LABELS = '["PR: Run Required E2E Tests","PR: Run All E2E Tests"]'
        & $script:listScript
        $outputs = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData
        $outputs.runRequired | Should -BeExactly 'false'
        $outputs.runOptional | Should -BeExactly 'false'
        foreach ($name in @('subscriptions', 'pr-check', 'integration-test')) {
            $script:gatesWorkflow.jobs[$name]['if'] | Should -BeExactly "github.event_name == 'workflow_dispatch' || (github.event_name == 'pull_request' && github.event.pull_request.head.repo.fork == false)"
        }
    }

    It 'authorizes upgrade tests for a labeled same-repository pull request or an opted-in dispatch: <Case>' -ForEach @(
        @{ Case = 'upgrade label'; Event = 'pull_request'; Fork = 'false'; Labels = '["PR: Run Upgrade Tests"]'; Opted = 'false'; Expected = 'true' }
        @{ Case = 'E2E label only'; Event = 'pull_request'; Fork = 'false'; Labels = '["PR: Run All E2E Tests"]'; Opted = 'false'; Expected = 'false' }
        @{ Case = 'fork'; Event = 'pull_request'; Fork = 'true'; Labels = '["PR: Run Upgrade Tests"]'; Opted = 'false'; Expected = 'false' }
        @{ Case = 'input without label'; Event = 'pull_request'; Fork = 'false'; Labels = '[]'; Opted = 'true'; Expected = 'false' }
        @{ Case = 'manual run'; Event = 'workflow_dispatch'; Fork = 'false'; Labels = 'null'; Opted = 'false'; Expected = 'false' }
        @{ Case = 'opted-in manual run'; Event = 'workflow_dispatch'; Fork = 'false'; Labels = 'null'; Opted = 'true'; Expected = 'true' }
        @{ Case = 'merge group'; Event = 'merge_group'; Fork = 'false'; Labels = '["PR: Run Upgrade Tests"]'; Opted = 'true'; Expected = 'false' }
    ) {
        $env:EVENT_NAME = $Event
        $env:IS_FORK = $Fork
        $env:PR_LABELS = $Labels
        $env:UPGRADE_TESTS = $Opted
        & $script:listScript
        $outputs = Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData
        $outputs.runUpgrade | Should -BeExactly $Expected
        if ($Case -ceq 'upgrade label') {
            $outputs.runRequired | Should -BeExactly 'false'
            $outputs.runOptional | Should -BeExactly 'false'
        }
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
            'fixture-output' = [System.Collections.Generic.List[string]]::new()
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
            ARM_CLIENT_ID = 'standard-client'
            ARM_TENANT_ID = 'standard-tenant'
            ARM_SUBSCRIPTION_ID = $script:reserved.id
            MODULE_SETTING = 'variable-value'
            PATH = 'unsafe-path'
        }
        $secrets = @{
            ARM_CLIENT_ID = 'legacy-client'
            ARM_TENANT_ID = 'legacy-tenant'
            MODULE_SETTING = 'secret-value'
            TEST_SUBSCRIPTION_IDS = (ConvertTo-Json -InputObject @($script:reserved, $script:general, $script:untagged) -Compress)
        }
        $overrides = @{
            ARM_CLIENT_ID_OVERRIDE = 'untrusted-client'
            ARM_TENANT_ID_OVERRIDE = 'untrusted-tenant'
            ARM_SUBSCRIPTION_ID_OVERRIDE = $(if ($Pool -eq 'inside') { $script:untagged.id } else { $script:reserved.id })
            TF_VAR_arm_client_id_override = 'untrusted-tf-client'
            TF_VAR_ARM_TENANT_ID_OVERRIDE = 'untrusted-tf-tenant'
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
            ARM_CLIENT_ID = 'variable-client'
            ARM_TENANT_ID = 'variable-tenant'
            TEST_SUBSCRIPTION_IDS = $env:SUBSCRIPTION_IDS
            ARM_CLIENT_SECRET = 'variable-placeholder'
            MODULE_SETTING = 'variable-setting'
        } -Compress
        $env:SECRETS_CONTEXT = ConvertTo-Json -InputObject @{
            ARM_CLIENT_ID = 'stale-secret-client'
            ARM_TENANT_ID = 'stale-secret-tenant'
            TEST_SUBSCRIPTION_IDS = 'stale-secret-pool'
            ARM_CLIENT_SECRET = 'fixture-secret'
            MODULE_SETTING = 'secret-setting'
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
            ARM_SUBSCRIPTION_ID = $script:reserved.id
            ARM_SUBSCRIPTION_ID_OVERRIDE = $script:untagged.id
            ARM_CLIENT_ID_OVERRIDE = 'variable-client'
            ARM_TENANT_ID_OVERRIDE = 'variable-tenant'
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
            TF_VAR_AKS_ARC_NAME = 'policy-only-cluster'
            TF_VAR_RESOURCE_GROUP_NAME = 'policy-only-rg'
            TF_VAR_lowercase = 'already-lowercase'
            TF_VAR_SUBSCRIPTION_ID = $script:reserved.id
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
        $script:definition.jobs[$Job].needs | Should -BeExactly 'bootstrap'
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
        foreach ($key in @('if', 'environment', 'continue-on-error')) {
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

    It 'selects the appropriate PR check using only the fork status' {
        $script:definition.jobs['pr-check-fork']['if'] |
            Should -BeExactly 'github.event.pull_request.head.repo.fork == true'
        $script:definition.jobs['pr-check']['if'] |
            Should -Match 'github.event.pull_request.head.repo.fork == false'
        $script:definition.jobs.subscriptions['if'] |
            Should -Match 'github.event.pull_request.head.repo.fork == false'
        $script:definition.jobs['pr-check'].needs | Should -Be @('bootstrap', 'subscriptions')
        $script:definition.jobs.subscriptions.environment | Should -BeExactly 'no-approval'
        $script:definition.jobs.subscriptions.Contains('needs') | Should -BeFalse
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
        $script:jobs[$Job] | Should -Match 'github\.event\.pull_request\.head\.repo\.fork == false'
    }

    It 'preserves normal-branch pr-check credentials, OIDC environment, and the full command' {
        $script:jobs['pr-check'] | Should -Match '(?m)^    environment: pr-check\r?$'
        $script:jobs['pr-check'] | Should -Match '(?m)^    needs: \[bootstrap, subscriptions\]\r?$'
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
            Should -Be 3
        $script:jobs['integration-test'] | Should -Match '(?m)^    environment: integration-test\r?$'
        $script:jobs['e2e-test'] | Should -Match '(?m)^    environment: examples-test-execution\r?$'
        $script:jobs['upgrade-test'] | Should -Match '(?m)^    environment: examples-test-execution\r?$'
        $script:workflow | Should -Not -Match '(?i)feature unregister|provider unregister'
    }

    It 'uses the effective test identity and the correct selected subscription in <Job>' -ForEach @(
        @{ Job = 'integration-test'; Selection = 'steps.test-environment.outputs.subscriptionId' }
        @{ Job = 'e2e-test'; Selection = 'steps.test-environment.outputs.subscriptionId' }
    ) {
        $block = $script:jobs[$Job]
        $block | Should -Match 'client-id: \$\{\{ env\.ARM_CLIENT_ID \}\}'
        $block | Should -Match 'tenant-id: \$\{\{ env\.ARM_TENANT_ID \}\}'
        $block | Should -Match ('subscription-id: \$\{\{ ' + [regex]::Escape($Selection) + ' \}\}')
        $block | Should -Match ('SELECTED_SUBSCRIPTION_ID: \$\{\{ ' + [regex]::Escape($Selection) + ' \}\}')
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

Describe 'terraform-module upgrade tests' {
    BeforeAll {
        $root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
        $module = Import-Module (Join-Path $root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -PassThru
        $null = & $module { Import-AvmPowerShellModule -Name powershell-yaml -Global }
        $script:upgradeWorkflow = ConvertFrom-Yaml (Get-Content -LiteralPath (Join-Path $root '.github' 'workflows' 'terraform-module.yml') -Raw)
        $script:upgradeJobs = $script:upgradeWorkflow.jobs
        $script:discoverUpgrade = $script:upgradeJobs['discover-upgrade-tests']
        $script:upgradeTest = $script:upgradeJobs['upgrade-test']
        $script:upgradeReport = $script:upgradeJobs['upgrade-report']
        $script:upgradeListScript = [scriptblock]::Create(@($script:discoverUpgrade.steps | Where-Object name -EQ 'List upgrade test examples')[0].run)
        $script:upgradeCommentScript = [scriptblock]::Create(@($script:upgradeReport.steps | Where-Object name -EQ 'Publish upgrade test comment')[0].run)
        $script:upgradePublishScript = [scriptblock]::Create(@($script:upgradeTest.steps | Where-Object name -EQ 'Publish upgrade test report')[0].run)
    }

    BeforeEach {
        $script:savedEnvironment = @{}
        foreach ($name in @('RUNNER_TEMP', 'GITHUB_OUTPUT', 'GITHUB_STEP_SUMMARY', 'GITHUB_REPOSITORY', 'PULL_REQUEST_NUMBER', 'HEAD_SHA', 'DISCOVERY_RESULT',
                'UPGRADE_MATRIX', 'TEST_RESULT', 'RUN_URL', 'UPGRADE_EXAMPLE', 'RUN_ATTEMPT')) {
            $script:savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        $fixture = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $fixture
        $env:RUNNER_TEMP = $fixture
        $env:GITHUB_OUTPUT = Join-Path $fixture 'output'
        $env:GITHUB_STEP_SUMMARY = Join-Path $fixture 'summary.md'
        $env:GITHUB_REPOSITORY = 'Azure/terraform-azurerm-avm-res-mock'
        $env:PULL_REQUEST_NUMBER = '42'
        $env:HEAD_SHA = 'a' * 40
        $script:liveHead = $env:HEAD_SHA
        $env:DISCOVERY_RESULT = 'success'
        $env:UPGRADE_MATRIX = '[]'
        $env:TEST_RESULT = 'success'
        $env:RUN_URL = 'https://github.com/Azure/terraform-azurerm-avm-res-mock/actions/runs/1'
        Mock Import-Module {}
        Mock Write-Host {}
    }

    AfterEach {
        foreach ($name in $script:savedEnvironment.Keys) {
            $value = $script:savedEnvironment[$name]
            [Environment]::SetEnvironmentVariable($name, ($null -eq $value ? [NullString]::Value : $value), 'Process')
        }
    }

    It 'discovers upgrade tests from full history without an environment, OIDC or write access' {
        $job = $script:discoverUpgrade
        $job.if | Should -BeExactly "needs.discover-examples.outputs.runUpgrade == 'true'"
        $job.needs | Should -Be @('bootstrap', 'discover-examples')
        $job.Contains('environment') | Should -BeFalse
        @($job.permissions.Keys) | Should -Be @('contents')
        $job.permissions.contents | Should -BeExactly 'read'
        $checkout = @($job.steps | Where-Object name -EQ 'Checkout')[0]
        $checkout.with.'fetch-depth' | Should -Be 0
        $checkout.with.'persist-credentials' | Should -BeFalse
    }

    It 'lets a manual dispatch opt in through a boolean input that is off by default' {
        $definition = $script:upgradeWorkflow.on.workflow_call.inputs.upgradeTests
        $definition.type | Should -BeExactly 'boolean'
        $definition.default | Should -BeFalse
        $list = @($script:upgradeJobs['discover-examples'].steps | Where-Object { $_['id'] -ceq 'list' })[0]
        $list.env.UPGRADE_TESTS | Should -BeExactly '${{ inputs.upgradeTests }}'
    }

    It 'gives each selected example its own subscription index: <Examples>' -ForEach @(
        @{ Examples = '["default","complete"]'; Matrix = '[{"Name":"default","SubscriptionIndex":0},{"Name":"complete","SubscriptionIndex":1}]' }
        @{ Examples = '["default"]'; Matrix = '[{"Name":"default","SubscriptionIndex":0}]' }
        @{ Examples = '[]'; Matrix = '[]' }
    ) {
        $script:listed = $Examples
        Mock avm {
            param([switch] $SkipModuleVersionCheck)
            $script:skippedVersionCheck = $SkipModuleVersionCheck.IsPresent
            $script:avmArguments = @($args)
            $script:listed
        }
        & $script:upgradeListScript
        $script:skippedVersionCheck | Should -BeTrue
        ($script:avmArguments -join ' ') | Should -BeExactly 'test upgrade --list'
        (Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw | ConvertFrom-StringData).upgradeMatrix | Should -BeExactly $Matrix
    }

    It 'rejects malformed upgrade test discovery: <Json>' -ForEach @(
        @{ Json = '' }
        @{ Json = '{"name":"default"}' }
        @{ Json = '["default",""]' }
        @{ Json = '[1]' }
        @{ Json = '["default","Default"]' }
        @{ Json = '["../default"]' }
    ) {
        $script:listed = $Json
        Mock avm { $script:listed }
        { & $script:upgradeListScript } | Should -Throw
    }

    It 'runs each example in the protected e2e environment with only OIDC and read access' {
        $job = $script:upgradeTest
        $job.if | Should -BeExactly "needs.discover-upgrade-tests.outputs.upgradeMatrix != '[]'"
        $job.needs | Should -Be @('bootstrap', 'subscriptions', 'discover-upgrade-tests')
        $job.environment | Should -BeExactly 'examples-test-execution'
        @($job.permissions.Keys | Sort-Object) | Should -Be @('contents', 'id-token')
        $job.permissions.'id-token' | Should -BeExactly 'write'
        $job.permissions.contents | Should -BeExactly 'read'
        $job.strategy.'fail-fast' | Should -BeFalse
        $job.strategy.matrix.testCase | Should -BeExactly '${{ fromJson(needs.discover-upgrade-tests.outputs.upgradeMatrix) }}'
    }

    It 'prepares the test environment exactly as the e2e tests do' {
        $upgrade = @($script:upgradeTest.steps | Where-Object name -EQ 'Prepare test environment')[0]
        $e2e = @($script:upgradeJobs['e2e-test'].steps | Where-Object name -EQ 'Prepare test environment')[0]
        $upgrade.run | Should -BeExactly $e2e.run
        $upgrade.env.SELECTED_SUBSCRIPTION_ID | Should -BeExactly '${{ steps.leg.outputs.subscriptionId }}'
    }

    It 'signs in, runs the example, cleans up after an interruption and uploads only the Markdown report' {
        $names = [string[]]@($script:upgradeTest.steps | ForEach-Object name)
        [array]::IndexOf($names, 'Azure login') | Should -BeLessThan ([array]::IndexOf($names, 'Run upgrade test'))
        @($script:upgradeTest.steps | Where-Object name -EQ 'Azure login')[0].Contains('if') | Should -BeFalse
        $run = @($script:upgradeTest.steps | Where-Object name -EQ 'Run upgrade test')[0]
        $run.run | Should -Match 'avm -SkipModuleVersionCheck test upgrade --example \$env:UPGRADE_EXAMPLE --workspace-path'
        $run.env.UPGRADE_EXAMPLE | Should -BeExactly '${{ matrix.testCase.Name }}'
        $cleanup = @($script:upgradeTest.steps | Where-Object name -EQ 'Clean up interrupted upgrade test')[0]
        $cleanup.if | Should -BeExactly 'cancelled() || failure()'
        $cleanup.run | Should -Match 'test upgrade --cleanup --workspace-path'
        $upload = @($script:upgradeTest.steps | Where-Object name -EQ 'Upload upgrade test report')[0]
        $upload.if | Should -BeExactly 'always()'
        $upload.with.name | Should -BeExactly 'upgrade-test-report-${{ matrix.testCase.Name }}'
        $upload.with.path | Should -BeExactly '${{ runner.temp }}/avm-upgrade/*/upgrade-report.md'
    }

    It 'comments from a separate job that holds no Azure access and runs no pull request code' {
        $job = $script:upgradeReport
        $job.needs | Should -Be @('discover-upgrade-tests', 'upgrade-test')
        $job.if | Should -Match 'always\(\)'
        $job.if | Should -Match "github\.event_name == 'pull_request'"
        $job.if | Should -Match 'head\.repo\.fork == false'
        $job.if | Should -Match "needs\.discover-upgrade-tests\.result != 'skipped'"
        @($job.permissions.Keys) | Should -Be @('pull-requests')
        $job.permissions.'pull-requests' | Should -BeExactly 'write'
        $job.Contains('environment') | Should -BeFalse
        foreach ($step in $job.steps) {
            [string]$step['uses'] | Should -Not -Match 'actions/checkout|azure/login'
        }
        $publish = @($job.steps | Where-Object name -EQ 'Publish upgrade test comment')[0]
        $publish.env.GH_TOKEN | Should -BeExactly '${{ github.token }}'
        $publish.env.UPGRADE_MATRIX | Should -BeExactly '${{ needs.discover-upgrade-tests.outputs.upgradeMatrix }}'
    }

    It 'creates one sticky comment with the current examples in order and mentions neutralized' {
        $env:UPGRADE_MATRIX = '[{"Name":"default","SubscriptionIndex":0},{"Name":"complete","SubscriptionIndex":1}]'
        foreach ($name in 'default', 'complete', 'retired') {
            $directory = Join-Path $env:RUNNER_TEMP 'upgrade-reports' $name
            $null = New-Item -ItemType Directory -Path $directory -Force
            [System.IO.File]::WriteAllText((Join-Path $directory 'upgrade-report.md'),
                "### Upgrade test ``$name``: PASS`n`nAsk @someone. Azure said {`"@odata.type`": 1}, **@bold**, >@quoted and &#64;entity; mail a.user@example.com.`n")
        }
        $script:ghCalls = [System.Collections.Generic.List[object]]::new()
        function gh { $script:ghCalls.Add(@($args)); $global:LASTEXITCODE = 0; if ($args -contains '--method') { '{}' } elseif ($args[1] -match '/pulls/\d+$') { $script:liveHead } else { '[]' } }
        & $script:upgradeCommentScript
        $writes = @($script:ghCalls | Where-Object { $_ -contains '--method' })
        $writes | Should -HaveCount 1
        $writes[0] | Should -Contain 'POST'
        $writes[0] | Should -Contain 'repos/Azure/terraform-azurerm-avm-res-mock/issues/42/comments'
        $body = [System.IO.File]::ReadAllText((@($writes[0] | Where-Object { $_ -like 'body=@*' })[0]).Substring(6))
        $body.StartsWith('<!-- avm-terraform-upgrade-test -->') | Should -BeTrue
        $body | Should -Match '## Upgrade test results for `aaaaaaa`'
        $body.IndexOf('`default`') | Should -BeLessThan $body.IndexOf('`complete`')
        $body | Should -Not -Match 'retired'
        $body | Should -Not -Match 'No report was produced'
        $body.Contains("Ask @$([char]0x200B)someone.") | Should -BeTrue
        $body | Should -Not -Match '(?<![A-Za-z0-9_])@(?=[A-Za-z0-9])|&#64;'
        $body | Should -Match 'a\.user@example\.com'
        $body | Should -Match '\[View the run\]\(https://github\.com/Azure/terraform-azurerm-avm-res-mock/actions/runs/1\)'
    }

    It 'names the selected examples that produced no report' {
        $env:UPGRADE_MATRIX = '[{"Name":"default","SubscriptionIndex":0},{"Name":"complete","SubscriptionIndex":1}]'
        $env:TEST_RESULT = 'failure'
        $directory = Join-Path $env:RUNNER_TEMP 'upgrade-reports' 'default'
        $null = New-Item -ItemType Directory -Path $directory -Force
        [System.IO.File]::WriteAllText((Join-Path $directory 'upgrade-report.md'), "### Upgrade test ``default``: PASS`n")
        $script:ghCalls = [System.Collections.Generic.List[object]]::new()
        function gh { $script:ghCalls.Add(@($args)); $global:LASTEXITCODE = 0; if ($args -contains '--method') { '{}' } elseif ($args[1] -match '/pulls/\d+$') { $script:liveHead } else { '[]' } }
        & $script:upgradeCommentScript
        $writes = @($script:ghCalls | Where-Object { $_ -contains '--method' })
        $body = [System.IO.File]::ReadAllText((@($writes[0] | Where-Object { $_ -like 'body=@*' })[0]).Substring(6))
        $body | Should -Match '### Upgrade test `default`: PASS'
        $body | Should -Match "No report was produced for ``complete``; the upgrade test jobs ended 'failure'\."
    }

    It 'updates its own earlier comment instead of adding another' {
        $script:ghCalls = [System.Collections.Generic.List[object]]::new()
        $env:TEST_RESULT = 'skipped'
        function gh {
            $script:ghCalls.Add(@($args))
            $global:LASTEXITCODE = 0
            if ($args -contains '--method') { return '{}' }
            if ($args[1] -match '/pulls/\d+$') { return $script:liveHead }
            '[{"id":5,"user":{"login":"someone"},"body":"<!-- avm-terraform-upgrade-test -->"},{"id":7,"user":{"login":"github-actions[bot]"},"body":"<!-- avm-terraform-upgrade-test -->\n\nold"}]'
        }
        & $script:upgradeCommentScript
        $writes = @($script:ghCalls | Where-Object { $_ -contains '--method' })
        $writes | Should -HaveCount 1
        $writes[0] | Should -Contain 'PATCH'
        $writes[0] | Should -Contain 'repos/Azure/terraform-azurerm-avm-res-mock/issues/comments/7'
        $body = [System.IO.File]::ReadAllText((@($writes[0] | Where-Object { $_ -like 'body=@*' })[0]).Substring(6))
        $body | Should -Match 'No release examples were selected'
    }

    It 'falls back to a short comment when the reports exceed the comment size limit' {
        $env:UPGRADE_MATRIX = '[{"Name":"default","SubscriptionIndex":0}]'
        $directory = Join-Path $env:RUNNER_TEMP 'upgrade-reports' 'default'
        $null = New-Item -ItemType Directory -Path $directory -Force
        [System.IO.File]::WriteAllText((Join-Path $directory 'upgrade-report.md'), ('x' * 70000))
        $script:ghCalls = [System.Collections.Generic.List[object]]::new()
        function gh { $script:ghCalls.Add(@($args)); $global:LASTEXITCODE = 0; if ($args -contains '--method') { '{}' } elseif ($args[1] -match '/pulls/\d+$') { $script:liveHead } else { '[]' } }
        & $script:upgradeCommentScript
        $writes = @($script:ghCalls | Where-Object { $_ -contains '--method' })
        $body = [System.IO.File]::ReadAllText((@($writes[0] | Where-Object { $_ -like 'body=@*' })[0]).Substring(6))
        $body.Length | Should -BeLessThan 1000
        $body | Should -Match 'too long for a comment'
    }

    It 'leaves the comment to the newer run when the pull request has moved on' {
        $script:liveHead = 'b' * 40
        $script:ghCalls = [System.Collections.Generic.List[object]]::new()
        function gh { $script:ghCalls.Add(@($args)); $global:LASTEXITCODE = 0; if ($args -contains '--method') { '{}' } elseif ($args[1] -match '/pulls/\d+$') { $script:liveHead } else { '[]' } }
        & $script:upgradeCommentScript
        @($script:ghCalls | Where-Object { $_ -contains '--method' -or $_[1] -match '/comments' }) | Should -BeNullOrEmpty
        Get-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Raw | Should -Match 'moved on to `bbbbbbb`'
    }

    It 'uploads a report from every attempt, writing one when the job ended before the test did' {
        $env:RUN_ATTEMPT = '2'
        $env:UPGRADE_EXAMPLE = 'default'
        & $script:upgradePublishScript
        $placeholder = Get-Content -LiteralPath (Join-Path $env:RUNNER_TEMP 'avm-upgrade' 'default' 'upgrade-report.md') -Raw
        $placeholder | Should -Match '### Upgrade test `default`: NO REPORT'
        $placeholder | Should -Match '\(attempt 2\)'
        $env:UPGRADE_EXAMPLE = 'complete'
        $report = Join-Path $env:RUNNER_TEMP 'avm-upgrade' 'complete' 'upgrade-report.md'
        $null = New-Item -ItemType Directory -Path (Split-Path -Parent $report) -Force
        [System.IO.File]::WriteAllText($report, "### Upgrade test ``complete``: PASS`n")
        & $script:upgradePublishScript
        Get-Content -LiteralPath $report -Raw | Should -BeExactly "### Upgrade test ``complete``: PASS`n"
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
