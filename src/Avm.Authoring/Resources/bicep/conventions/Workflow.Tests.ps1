#Requires -Version 7.4
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'environment', Justification = 'Pester BeforeAll shares this value with It blocks.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'inputs', Justification = 'Pester BeforeAll shares this value with It blocks.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'paths', Justification = 'Pester BeforeAll shares this value with It blocks.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'expectedPaths', Justification = 'Pester BeforeAll shares this value with It blocks.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'initializer', Justification = 'Pester BeforeAll shares this value with It blocks.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'reporters', Justification = 'Pester BeforeAll shares this value with It blocks.')]
param(
    [Parameter(Mandatory)]
    [System.Collections.IDictionary] $Convention
)

$cases = @($Convention.Workflows | ForEach-Object {
        @{ Scope = $_.Scope; WorkflowInput = $_.Input; Label = $_.Scope.ModuleRelativePath; IssuePath = $_.Input.Path; IssueRoot = $_.Scope.RepositoryRoot }
    })
$Convention.NativeWorkflowExpected = 0
$sharedCases = @($cases | Where-Object { $_.WorkflowInput.FileName -ceq 'pr-check.yml' })
$cases = @($cases | Where-Object { $_.WorkflowInput.FileName -cne 'pr-check.yml' })

Describe 'Shared Bicep workflow: <Label>' -ForEach $sharedCases {
    $Convention.NativeWorkflowExpected++
    $inputCode = if ($WorkflowInput.Issues.Count -gt 0) { $WorkflowInput.Issues[0].Code } else { 'avm.bicep.workflow-file' }
    It 'loads a regular, exact-case shared workflow as YAML' -Tag $inputCode {
        @($WorkflowInput.Issues) | Should -HaveCount 0 -Because (@($WorkflowInput.Issues | ForEach-Object Message) -join '; ')
        $WorkflowInput.Workflow | Should -BeOfType ([System.Collections.IDictionary])
    }
    if ($WorkflowInput.Issues.Count -eq 0 -and $WorkflowInput.Workflow -is [System.Collections.IDictionary]) {
        $Convention.NativeWorkflowExpected += 8
        BeforeAll {
            $workflow = $WorkflowInput.Workflow
            $events = if ($workflow['on'] -is [System.Collections.IDictionary]) { $workflow['on'] } else { @{} }
            $dispatch = if ($events['workflow_dispatch'] -is [System.Collections.IDictionary]) { $events['workflow_dispatch'] } else { @{} }
            $inputs = if ($dispatch['inputs'] -is [System.Collections.IDictionary]) { $dispatch['inputs'] } else { @{} }
            $jobs = if ($workflow['jobs'] -is [System.Collections.IDictionary]) { $workflow['jobs'] } else { @{} }
            $initialize = if ($jobs['initialize'] -is [System.Collections.IDictionary]) { $jobs['initialize'] } else { @{} }
            $initializers = @($initialize['steps'] | Where-Object { $_ -is [System.Collections.IDictionary] -and $_['id'] -ceq 'initialize' })
            $initializer = if ($initializers.Count -eq 1) { $initializers[0] } else { @{} }
            $runtimeNames = @('check')
            if ($jobs.Contains('check-fork')) { $runtimeNames += 'check-fork' }
            $gate = if ($jobs['module-gate'] -is [System.Collections.IDictionary]) { $jobs['module-gate'] } else { @{} }
            $reporters = @($gate['steps'] | Where-Object {
                    $_ -is [System.Collections.IDictionary] -and
                    $_['uses'] -cmatch '^Azure/azure-verified-modules-tools/\.github/actions/report-check-status@[0-9a-f]{40}$'
                })
        }
        It 'runs shared validation on pull requests and manual dispatch' -Tag 'avm.bicep.workflow-trigger' {
            @($events.psbase.Keys | Sort-Object) | Should -Be @('pull_request', 'workflow_dispatch')
            $events['pull_request'] | Should -BeOfType ([System.Collections.IDictionary])
            @('opened', 'reopened', 'synchronize') | ForEach-Object {
                $events['pull_request']['types'] | Should -Contain $_
            }
        }
        It 'exposes module selection and keeps manual deployment and retention opt-in' -Tag 'avm.bicep.workflow-dispatch' {
            $inputs['modulePaths']['type'] | Should -BeExactly 'string'
            $inputs['modulePaths']['required'] | Should -BeTrue
            foreach ($name in @('runE2E', 'keepResources')) {
                $inputs[$name]['type'] | Should -BeExactly 'boolean'
                $inputs[$name]['default'] | Should -BeOfType ([bool])
                $inputs[$name]['default'] | Should -BeFalse
            }
        }
        It 'uses the shared initializer and forwards selection and cleanup inputs' -Tag 'avm.bicep.workflow-initializer' {
            $initializers | Should -HaveCount 1
            $initializer['uses'] | Should -MatchExactly '^Azure/azure-verified-modules-tools/\.github/actions/bicep-pr-check-initializer@[0-9a-f]{40}$'
            $initializer.Contains('if') | Should -BeFalse
            $initialize.Contains('if') | Should -BeFalse
            $initializer['with']['modulePaths'] | Should -BeExactly '${{ inputs.modulePaths || '''' }}'
            $initializer['with']['deploymentValidation'] | Should -BeExactly '${{ inputs.runE2E && ''true'' || ''false'' }}'
            $initializer['with']['keepResources'] | Should -BeExactly '${{ github.event_name == ''workflow_dispatch'' && inputs.runE2E && inputs.keepResources && ''true'' || ''false'' }}'
            foreach ($name in @('hasModules', 'baseCommit', 'targetCommit', 'workflowInput', 'authoringArtifact',
                    'hasRequiredModules', 'requiredRequested', 'requiredErrors', 'hasOptionalModules', 'optionalRequested')) {
                $initialize['outputs'][$name] | Should -BeExactly ('${{ steps.initialize.outputs.' + $name + ' }}')
            }
            $initialize['outputs']['moduleMatrix'] | Should -BeIn @(
                '${{ steps.initialize.outputs.moduleMatrix }}',
                '${{ steps.route.outputs.moduleMatrix || steps.initialize.outputs.moduleMatrix }}'
            )
        }
        It 'runs each selected module through the shared runtime at its matching tools revision' -Tag 'avm.bicep.workflow-runtime' {
            foreach ($name in $runtimeNames) {
                $job = $jobs[$name]
                $job | Should -BeOfType ([System.Collections.IDictionary])
                $job['uses'] | Should -MatchExactly '^[A-Za-z0-9_.-]+/azure-verified-modules-tools/\.github/workflows/bicep-module-runtime\.yml@[0-9a-f]{40}$'
                $job['with']['tools-ref'] | Should -BeExactly ($job['uses'].Split('@')[-1])
                @($job['needs']) | Should -Be @('initialize')
                $job['strategy']['fail-fast'] | Should -BeOfType ([bool])
                $job['strategy']['fail-fast'] | Should -BeFalse
                $job['strategy']['matrix'] | Should -BeExactly '${{ fromJSON(needs.initialize.outputs.moduleMatrix) }}'
            }
        }
        It 'keeps upstream and manual fork runtime selection mutually exclusive' -Tag 'avm.bicep.workflow-condition' {
            $condition = [string]$jobs['check']['if']
            if ($runtimeNames -contains 'check-fork') {
                $condition | Should -BeExactly 'needs.initialize.outputs.hasModules == ''true'' && !(github.event_name == ''workflow_dispatch'' && github.event.repository.fork)'
                $jobs['check-fork']['if'] | Should -BeExactly 'needs.initialize.outputs.hasModules == ''true'' && github.event_name == ''workflow_dispatch'' && github.event.repository.fork'
            }
            else {
                $condition | Should -BeExactly 'needs.initialize.outputs.hasModules == ''true'''
            }
        }
        It 'forwards module, selected scenarios, route and initializer context without substitution' -Tag 'avm.bicep.workflow-module-path' {
            foreach ($name in $runtimeNames) {
                $parameters = $jobs[$name]['with']
                foreach ($field in @('modulePath', 'moduleTestFilePaths', 'psRuleModuleTestFilePaths', 'e2eRoute')) {
                    $parameters[$field] | Should -BeExactly ('${{ matrix.' + $field + ' }}')
                }
                foreach ($field in @('baseCommit', 'workflowInput', 'targetCommit', 'authoringArtifact')) {
                    $parameters[$field] | Should -BeExactly ('${{ needs.initialize.outputs.' + $field + ' }}')
                }
            }
        }
        It 'always evaluates the merge gate after initialization and all runtime jobs' -Tag 'avm.bicep.workflow-gate' {
            $gate['if'] | Should -BeIn @('always()', '${{ always() }}')
            @($gate['needs'] | Sort-Object) | Should -Be (@('initialize') + $runtimeNames | Sort-Object)
            $gate['continue-on-error'] | Should -Not -BeTrue
            foreach ($name in @('initialize') + $runtimeNames) {
                $jobs[$name]['continue-on-error'] | Should -Not -BeTrue
            }
        }
        It 'reports actual job results and requires the selected E2E outcomes' -Tag 'avm.bicep.workflow-gate' {
            $reporters | Should -HaveCount 1
            $reporter = $reporters[0]
            $reporter.Contains('if') | Should -BeFalse
            $reporter['continue-on-error'] | Should -Not -BeTrue
            $reporter['with']['ecosystem'] | Should -BeExactly 'bicep'
            $reporter['with']['results'] | Should -BeExactly '${{ toJSON(needs) }}'
            $reporter['with']['require-e2e'] | Should -BeExactly '${{ github.event_name == ''pull_request'' || inputs.runE2E }}'
        }
        if ($WorkflowInput.SubscriptionTag -ceq 'Azure Local') {
            $Convention.NativeWorkflowExpected++
            It 'routes Azure Local reservations through the prepared-fixture runtime' -Tag 'avm.bicep.workflow-azure-local-route' {
                $routes = @($initialize['steps'] | Where-Object { $_ -is [System.Collections.IDictionary] -and $_['id'] -ceq 'route' })
                $routes | Should -HaveCount 1
                $route = $routes[0]
                $route['if'] | Should -BeExactly 'steps.initialize.outputs.hasModules == ''true'''
                $route['shell'] | Should -BeExactly 'pwsh'
                $route['env']['MODULE_MATRIX'] | Should -BeExactly '${{ steps.initialize.outputs.moduleMatrix }}'
                $initialize['outputs']['moduleMatrix'] | Should -BeExactly '${{ steps.route.outputs.moduleMatrix || steps.initialize.outputs.moduleMatrix }}'
                $route['run'] | Should -MatchExactly ([regex]::Escape("'.reserved-test-subscriptions.json'"))
                $route['run'] | Should -MatchExactly ([regex]::Escape('if ($module.e2eRoute -ceq ''native'' -and $reserved[$module.modulePath] -ceq ''Azure Local'')'))
                $route['run'] | Should -MatchExactly ([regex]::Escape('$module.e2eRoute = ''azure-local'''))
                $route['run'] | Should -MatchExactly ([regex]::Escape('"moduleMatrix=$(ConvertTo-Json -InputObject $matrix -Depth 20 -Compress)" >> $env:GITHUB_OUTPUT'))
            }
        }
    }
}
Describe 'Bicep workflow: <Label>' -ForEach $cases {
    $Convention.NativeWorkflowExpected++
    $inputCode = if ($WorkflowInput.Issues.Count -gt 0) { $WorkflowInput.Issues[0].Code } else { 'avm.bicep.workflow-file' }
    It 'loads a regular, exact-case workflow as YAML' -Tag $inputCode {
        @($WorkflowInput.Issues) | Should -HaveCount 0 -Because (@($WorkflowInput.Issues | ForEach-Object Message) -join '; ')
        $WorkflowInput.Workflow | Should -BeOfType ([System.Collections.IDictionary])
    }
    if ($WorkflowInput.Issues.Count -eq 0 -and $WorkflowInput.Workflow -is [System.Collections.IDictionary]) {
        $Convention.NativeWorkflowExpected += 19
        BeforeAll {
            $workflow = $WorkflowInput.Workflow
            $environment = if ($workflow['env'] -is [System.Collections.IDictionary]) { $workflow['env'] } else { @{} }
            $events = if ($workflow['on'] -is [System.Collections.IDictionary]) { $workflow['on'] } else { @{} }
            $dispatch = if ($events['workflow_dispatch'] -is [System.Collections.IDictionary]) { $events['workflow_dispatch'] } else { @{} }
            $inputs = if ($dispatch['inputs'] -is [System.Collections.IDictionary]) { $dispatch['inputs'] } else { @{} }
            $push = if ($events['push'] -is [System.Collections.IDictionary]) { $events['push'] } else { @{} }
            $paths = @(if ($push.Contains('paths')) { $push['paths'] })
            $expectedPaths = @(".github/workflows/$($WorkflowInput.FileName)", "$($Scope.ModuleRelativePath)/**", '!*/**/README.md', '!avm/**/metadata.json')
        }
        It 'declares env.<Name>' -ForEach @(@{ Name = 'workflowPath' }, @{ Name = 'modulePath' }) -Tag 'avm.bicep.workflow-env' {
            $environment.Contains($Name) | Should -BeTrue
        }
        It 'sets the canonical workflow path' -Tag 'avm.bicep.workflow-path' {
            $environment['workflowPath'] | Should -BeOfType ([string])
            $environment['workflowPath'] | Should -BeExactly ".github/workflows/$($WorkflowInput.FileName)"
        }
        It 'sets the canonical module path' -Tag 'avm.bicep.workflow-module-path' {
            $environment['modulePath'] | Should -BeOfType ([string])
            $environment['modulePath'] | Should -BeExactly $Scope.ModuleRelativePath
        }
        It 'permits only manual and push triggers' -Tag 'avm.bicep.workflow-trigger' {
            @($events.psbase.Keys | Where-Object { $_ -cnotin @('workflow_dispatch', 'push') }) | Should -HaveCount 0
        }
        It 'declares dispatch input <Name>' -ForEach @(
            @{ Name = 'customLocation' }, @{ Name = 'staticValidation' },
            @{ Name = 'deploymentValidation' }, @{ Name = 'removeDeployment' }
        ) -Tag 'avm.bicep.workflow-dispatch' {
            $inputs[$Name] | Should -BeOfType ([System.Collections.IDictionary])
        }
        It 'enables static validation by default' -Tag 'avm.bicep.workflow-staticValidation-default' {
            $inputs['staticValidation'] | Should -BeOfType ([System.Collections.IDictionary])
            $inputs['staticValidation']['default'] | Should -BeOfType ([bool])
            $inputs['staticValidation']['default'] | Should -BeTrue
        }
        It 'enables deployment validation by default' -Tag 'avm.bicep.workflow-deploymentValidation-default' {
            $inputs['deploymentValidation'] | Should -BeOfType ([System.Collections.IDictionary])
            $inputs['deploymentValidation']['default'] | Should -BeOfType ([bool])
            $inputs['deploymentValidation']['default'] | Should -BeTrue
        }
        It 'does not default the custom location' -Tag 'avm.bicep.workflow-custom-location' {
            $inputs['customLocation'] | Should -BeOfType ([System.Collections.IDictionary])
            $inputs['customLocation'].Contains('default') | Should -BeFalse
        }
        It 'limits push options to branches and paths' -Tag 'avm.bicep.workflow-push-options' {
            @($push.psbase.Keys | Where-Object { $_ -cnotin @('branches', 'paths') }) | Should -HaveCount 0
        }
        It 'runs automatically only on main' -Tag 'avm.bicep.workflow-push-branches' {
            $branches = @(if ($push.Contains('branches')) { $push['branches'] })
            @($branches) | Should -HaveCount 1
            $branches[0] | Should -BeOfType ([string])
            $branches[0] | Should -BeExactly 'main'
        }
        It 'includes every canonical push filter' -Tag 'avm.bicep.workflow-push-paths-missing' {
            @($expectedPaths | Where-Object { $paths -cnotcontains $_ }) | Should -HaveCount 0
        }
        It 'has exactly four canonical push filters' -Tag 'avm.bicep.workflow-push-paths-excess' {
            @($paths) | Should -HaveCount 4
            @($paths | Where-Object { $_ -isnot [string] -or $_ -cnotin $expectedPaths }) | Should -HaveCount 0
            @($paths | Select-Object -Unique) | Should -HaveCount 4
        }
        It 'excludes metadata after all positive filters' -Tag 'avm.bicep.workflow-push-metadata-last' {
            @($paths) | Should -Not -BeNullOrEmpty
            $paths[-1] | Should -BeExactly '!avm/**/metadata.json'
        }
        It 'orders push filters canonically' -Tag 'avm.bicep.workflow-push-paths-order' {
            @($paths) | Should -HaveCount 4
            for ($index = 0; $index -lt 4; $index++) {
                $paths[$index] | Should -BeExactly $expectedPaths[$index]
            }
        }
        It 'guards initialization against cancellation and automatic fork runs' -Tag 'avm.bicep.workflow-condition' {
            $workflow['jobs'] | Should -BeOfType ([System.Collections.IDictionary])
            $workflow['jobs']['job_initialize_pipeline'] | Should -BeOfType ([System.Collections.IDictionary])
            $condition = $workflow['jobs']['job_initialize_pipeline']['if']
            $condition | Should -BeOfType ([string])
            $expression = $condition.Trim()
            if ($expression.StartsWith('${{', [System.StringComparison]::Ordinal) -and
                $expression.EndsWith('}}', [System.StringComparison]::Ordinal)) {
                $expression = $expression.Substring(3, $expression.Length - 5).Trim()
            }
            $expression | Should -MatchExactly "^\s*!cancelled\(\)\s*&&\s*!\(\s*github\.repository\s*!=\s*'Azure/bicep-registry-modules'\s*&&\s*github\.event_name\s*!=\s*'workflow_dispatch'\s*\)\s*$"
        }
    }
}
