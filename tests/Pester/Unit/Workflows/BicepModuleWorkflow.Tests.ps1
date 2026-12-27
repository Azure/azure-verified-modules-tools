#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    . (Join-Path $script:root 'scripts' 'bicep-workflows' 'Common.ps1')
    Import-Module -FullyQualifiedName @{ ModuleName = 'powershell-yaml'; RequiredVersion = '0.4.12' }
    Import-Module (Join-Path $script:root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force
    $script:workflows = @{}
    foreach ($file in Get-ChildItem -LiteralPath (Join-Path $script:root '.github' 'workflows') -Filter 'bicep-module*.yml') {
        $script:workflows[$file.BaseName] = ConvertFrom-Yaml (Get-Content -LiteralPath $file.FullName -Raw)
    }
    $script:entrypoints = @(Get-ChildItem -LiteralPath (Join-Path $script:root '.github' 'workflows') -Filter 'bicep-*.yml' |
            Where-Object BaseName -In @('bicep-pr-check', 'bicep-release') |
            ForEach-Object { ConvertFrom-Yaml (Get-Content -LiteralPath $_.FullName -Raw) })
    $script:actions = @{}
    foreach ($directory in Get-ChildItem -LiteralPath (Join-Path $script:root '.github' 'actions') -Directory -Filter 'bicep-*') {
        $script:actions[$directory.Name] = ConvertFrom-Yaml (Get-Content -LiteralPath (Join-Path $directory.FullName 'action.yml') -Raw)
    }
    $runtimeContext = $script:workflows['bicep-module-runtime-deployment'].jobs.deploy.steps |
        Where-Object { $_['id'] -ceq 'context' }
    $tokens = $null
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseInput($runtimeContext.run, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) { throw 'The runtime deployment context script is invalid.' }
    $statements = @($ast.EndBlock.Statements)
    $start = @($statements | Where-Object { $_.Extent.Text -match '^\$capabilities\s*=' })[0].Extent.StartOffset
    $end = @($statements | Where-Object { $_.Extent.Text -match '^\$testCase\s*=' })[0].Extent.StartOffset
    $script:dependencyBootstrap = [scriptblock]::Create($runtimeContext.run.Substring($start, $end - $start))
    $resourceBootstrap = @($statements | Where-Object {
            $_.Extent.Text -match '^if \(-not \(Get-Module -ListAvailable -Name Microsoft\.PowerShell\.PSResourceGet\)\)'
        })[0]
    $script:resourceBootstrap = [scriptblock]::Create($resourceBootstrap.Extent.Text)

    function Get-AvmBicepAzureDependency {
        [CmdletBinding()]
        param([switch] $SkipModuleVersionCheck)
        throw 'Dependency inventory must be mocked.'
    }
    function Get-PSResourceRepository {
        [CmdletBinding()]
        param([string] $Name)
        throw 'Gallery lookup must be mocked.'
    }
    function Install-PSResource {
        [CmdletBinding()]
        param([string] $Name, [string] $Version, [string] $Repository, [string] $Scope, [switch] $TrustRepository, [switch] $Quiet)
        throw 'Dependency provisioning must be mocked.'
    }
    function Install-Module {
        [CmdletBinding()]
        param([string] $Name, [string] $Scope, [switch] $Force, [switch] $AllowClobber)
        throw 'Package manager provisioning must be mocked.'
    }
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Bicep runtime resource retention' {
    BeforeEach {
        $saved = @{}
        foreach ($name in @(
                'TOOLS_REF', 'EVENT_NAME', 'REMOVE_DEPLOYMENT', 'ISOLATION_MODE', 'E2E_ROUTE',
                'HCI_DATA_PATH', 'RUNNER_TEMP', 'HCI_GENERATION', 'HCI_LOCK_CONFIG',
                'HCI_RUN_IDENTITY', 'MODULE_PATH', 'TEST_CASE', 'GITHUB_ENV'
            )) {
            $saved[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        $env:TOOLS_REF = 'a' * 40
        $env:E2E_ROUTE = 'native'
        $steps = $script:workflows['bicep-module-runtime-deployment'].jobs.deploy.steps
    }

    AfterEach {
        foreach ($name in $saved.Keys) {
            $value = $saved[$name]
            [Environment]::SetEnvironmentVariable($name, $(if ($null -eq $value) { [NullString]::Value } else { $value }))
        }
    }

    It 'validates removal <Remove> for <Event> in <Mode> mode before Azure login' -ForEach @(
        @{ Remove = 'true'; Event = 'pull_request'; Mode = 'shared'; ExpectedError = '' }
        @{ Remove = 'false'; Event = 'pull_request'; Mode = 'fallback'; ExpectedError = '*requires manual dispatch*' }
        @{ Remove = 'false'; Event = 'workflow_dispatch'; Mode = 'shared'; ExpectedError = '*Shared-target execution requires cleanup*' }
        @{ Remove = 'false'; Event = 'workflow_dispatch'; Mode = 'fallback'; ExpectedError = '' }
        @{ Remove = 'false'; Event = 'workflow_dispatch'; Mode = 'isolated'; ExpectedError = '' }
    ) {
        $env:REMOVE_DEPLOYMENT = $Remove
        $env:EVENT_NAME = $Event
        $env:ISOLATION_MODE = $Mode
        $validate = $steps | Where-Object name -EQ 'Validate tools revision'
        $validate.env.EVENT_NAME | Should -BeExactly '${{ github.event_name }}'
        $validate.env.REMOVE_DEPLOYMENT | Should -BeExactly '${{ fromJSON(inputs.workflowInput).removeDeployment }}'
        $validate.env.ISOLATION_MODE | Should -BeExactly '${{ fromJSON(inputs.testCase).IsolationMode }}'
        $script = [scriptblock]::Create($validate.run)
        if ($ExpectedError) { { & $script } | Should -Throw $ExpectedError }
        else { { & $script } | Should -Not -Throw }
        $login = $steps | Where-Object name -EQ 'Sign in to Azure'
        [array]::IndexOf(@($steps), $validate) | Should -BeLessThan ([array]::IndexOf(@($steps), $login))
    }

    It 'passes native retention <Keep> in both phases when removeDeployment is <Remove>' -ForEach @(
        @{ Remove = 'true'; Keep = 'False' }
        @{ Remove = 'false'; Keep = 'True' }
        @{ Remove = ''; Keep = 'False' }
    ) {
        $env:REMOVE_DEPLOYMENT = $Remove
        function Invoke-TestAvm {
            param([switch] $SkipModuleVersionCheck)
            $script:cliArguments = @($args)
        }
        Set-Alias -Name avm -Value Invoke-TestAvm -Scope Local
        $deploy = $steps | Where-Object { $_['id'] -eq 'deploy' }
        $complete = $steps | Where-Object name -EQ 'Run post-deployment tests, then clean up if enabled'
        $commands = @(
            $deploy.run.Substring($deploy.run.IndexOf('$arguments = @('))
            $complete.run.Substring($complete.run.IndexOf('$result = avm -SkipModuleVersionCheck'))
        )
        foreach ($command in $commands) {
            & ([scriptblock]::Create($command))
            $script:cliArguments | Should -Contain "--keep-resources=$Keep"
            $script:cliArguments | Should -Contain '--cleanup-state-path'
            $script:cliArguments | Should -Not -Contain '--management-group-id='
        }
    }

    It 'binds the Azure Local engine handoff to the acquired lease and initialized consumer' {
        $env:RUNNER_TEMP = $TestDrive
        $env:GITHUB_ENV = Join-Path $TestDrive 'env'
        $env:HCI_GENERATION = 'd' * 32
        $env:HCI_RUN_IDENTITY = 'Azure/bicep-registry-modules|123'
        $env:MODULE_PATH = 'avm/res/test/widget'
        $env:TEST_CASE = '{"Path":"tests/e2e/defaults/main.test.bicep"}'
        $env:HCI_LOCK_CONFIG = '{"storageAccountResourceId":"storage","fixtureResourceGroupId":"control","containerName":"locks","blobName":"lock"}'
        @{
            SubscriptionId = 'subscription'; TenantId = 'tenant'; Owner = 'a' * 64
            TestResourceGroupId = 'disposable'; ImageVersionResourceId = 'image'
            Tags = @{ 'avm-contract' = 'c' * 64 }
        } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $TestDrive 'avm-hci-test-context.json')
        $initializer = $steps | Where-Object { $_['id'] -ceq 'hci-consumer' }
        & ([scriptblock]::Create($initializer.run.Substring($initializer.run.IndexOf('$consumer = Get-Content'))))
        $contextPath = Join-Path $TestDrive 'avm-azure-local-consumer.json'
        $context = Get-Content -LiteralPath $contextPath -Raw | ConvertFrom-Json -AsHashtable
        $context.ownerHash | Should -BeExactly ('a' * 64)
        $context.generation | Should -BeExactly $env:HCI_GENERATION
        $context.runIdentity | Should -BeExactly $env:HCI_RUN_IDENTITY
        $context.testPath | Should -BeExactly 'tests/e2e/defaults/main.test.bicep'
        $context.testResourceGroupId | Should -BeExactly 'disposable'
        (Get-Content -LiteralPath $env:GITHUB_ENV -Raw).Trim() | Should -BeExactly "AVM_AZURE_LOCAL_CONSUMER_CONTEXT=$contextPath"
    }

    It 'converts the Azure Local environment projection to a typed Bicep parameter' {
        $env:E2E_ROUTE = 'azure-local'
        $env:RUNNER_TEMP = $TestDrive
        $env:HCI_DATA_PATH = Join-Path $TestDrive 'avm-module-deployment-data.json'
        @{
            parameterOverrides = @{
                resourceGroupName = 'dep-avm-hci-fixture'
                hciHostImageReferenceId = '/subscriptions/fixture/resourceGroups/image/providers/Microsoft.Compute/galleries/test/images/host/versions/1.0.0'
                preparedHciEnvironment = '{"customLocationResourceId":"/subscriptions/fixture/resourceGroups/control/providers/Microsoft.ExtendedLocation/customLocations/test","vSwitchName":"vmswitch","kubernetesVersion":"1.30"}'
            }
            protectedResourceIds = @(
                '/subscriptions/fixture/resourceGroups/control'
            )
        } | ConvertTo-Json -Depth 10 |
            Set-Content -LiteralPath $env:HCI_DATA_PATH -Encoding utf8NoBOM
        function Invoke-TestAvm {
            param([switch] $SkipModuleVersionCheck)
            $script:cliArguments = @($args)
        }
        Set-Alias -Name avm -Value Invoke-TestAvm -Scope Local
        $deploy = $steps | Where-Object { $_['id'] -eq 'deploy' }
        $command = $deploy.run.Substring($deploy.run.IndexOf('$arguments = @('))
        & ([scriptblock]::Create($command))

        $parameterFile = Join-Path $env:RUNNER_TEMP 'avm-hci-deployment-parameters.json'
        $document = Get-Content -LiteralPath $parameterFile -Raw | ConvertFrom-Json -AsHashtable
        $document.parameters.resourceGroupName.value | Should -BeExactly 'dep-avm-hci-fixture'
        $document.parameters.hciHostImageReferenceId.value | Should -Match '/versions/1\.0\.0$'
        $document.parameters.preparedHciEnvironment.value | Should -BeOfType ([System.Collections.IDictionary])
        $document.parameters.preparedHciEnvironment.value.vSwitchName | Should -BeExactly 'vmswitch'
        $script:cliArguments | Should -Contain '--protected-resource-ids'
        $script:cliArguments | Should -Contain '["/subscriptions/fixture/resourceGroups/control"]'
        $script:cliArguments | Should -Contain '--management-group-id='
    }
}

Describe 'Bicep prepared runtime package manager bootstrap' {
    BeforeEach {
        Mock Get-Module { [pscustomobject]@{ Name = 'Microsoft.PowerShell.PSResourceGet' } }
        Mock Install-Module {}
        Mock Start-Sleep {}
        Mock Write-Warning {}
    }

    It 'reuses an available package manager' {
        & $script:resourceBootstrap
        Should -Invoke Install-Module -Exactly 0
    }

    It 'retries provisioning when the prepared runtime has no package manager' {
        Mock Get-Module {}
        $script:attempts = 0
        Mock Install-Module {
            $script:attempts++
            if ($script:attempts -eq 1) { throw 'HTTP 503' }
        }
        & $script:resourceBootstrap
        Should -Invoke Install-Module -Exactly 2 -ParameterFilter {
            $Name -eq 'Microsoft.PowerShell.PSResourceGet' -and $Scope -eq 'CurrentUser' -and $ErrorAction -eq 'Stop'
        }
        Should -Invoke Start-Sleep -Exactly 1 -ParameterFilter { $Seconds -eq 5 }
    }

    It 'fails closed when the package manager cannot be provisioned' {
        Mock Get-Module {}
        Mock Install-Module { throw 'HTTP 503' }
        { & $script:resourceBootstrap } | Should -Throw '*503*'
        Should -Invoke Install-Module -Exactly 3
    }
}

Describe 'Bicep runtime dependency qualification' {
    BeforeEach {
        $script:dependencyCapability = 1
        Mock Get-Module {
            [pscustomobject]@{ PrivateData = @{ AvmCapabilities = @{
                        BicepAzureDependencyInventory = $script:dependencyCapability
                    } } }
        } -ParameterFilter { $Name -eq 'Avm.Authoring' }
        Mock Get-AvmBicepAzureDependency { throw 'Runtime qualification must not enumerate Azure modules eagerly.' }
        Mock Install-PSResource { throw 'Runtime qualification must not install Azure modules eagerly.' }
    }

    It 'defers Azure module resolution until Bicep deployment' {
        & $script:dependencyBootstrap
        Should -Invoke Get-AvmBicepAzureDependency -Exactly 0
        Should -Invoke Install-PSResource -Exactly 0
    }

    It 'rejects <Label> dependency inventory capability without provisioning' -ForEach @(
        @{ Label = 'missing'; Value = $null }
        @{ Label = 'string'; Value = '1' }
        @{ Label = 'boolean'; Value = $true }
        @{ Label = 'unsupported'; Value = 2 }
    ) {
        $script:dependencyCapability = $Value
        { & $script:dependencyBootstrap } | Should -Throw '*BicepAzureDependencyInventory*'
        Should -Invoke Install-PSResource -Exactly 0
    }
}

Describe 'Bicep reusable workflow ownership and syntax' {
    It 'exposes the same source selection on both entrypoints' {
        $script:entrypoints.Count | Should -Be 2
        foreach ($entrypoint in $script:entrypoints) {
            @($entrypoint.on.Keys) | Should -Be @('workflow_call')
            $expectedInputs = if ($entrypoint.name -eq 'Reusable: Bicep PR check') {
                @('authoringRef', 'authoringSource', 'initializeOnly', 'tools-ref')
            }
            else {
                @('authoringRef', 'authoringSource', 'baseCommit', 'initializeOnly', 'targetCommit')
            }
            @($entrypoint.on.workflow_call.inputs.Keys | Sort-Object) | Should -Be $expectedInputs
            $entrypoint.on.workflow_call.inputs.authoringSource.default | Should -BeExactly 'gallery'
            $entrypoint.permissions.Count | Should -Be 0
        }
        $prCheck = $script:entrypoints | Where-Object name -EQ 'Reusable: Bicep PR check'
        $prCheck.on.workflow_call.inputs['tools-ref'].required | Should -BeTrue
        $prCheck.on.workflow_call.inputs['tools-ref'].Contains('default') | Should -BeFalse
    }

    It 'keeps legacy reusable workflows on their established tools contract' {
        $legacyNames = @(
            'bicep-module', 'bicep-module-deployment', 'bicep-module-preview', 'bicep-module-static'
        )
        @($script:workflows.Keys | Where-Object { $_ -in $legacyNames }) | Should -HaveCount 4
        foreach ($workflow in $legacyNames | ForEach-Object { $script:workflows[$_] }) {
            @($workflow.on.Keys) | Should -Be @('workflow_call')
            $workflow.name | Should -Match '^Reusable: Bicep Module'
            $workflow.permissions.Count | Should -Be 0
            $workflow.on.workflow_call.inputs['tools-ref'].required | Should -BeTrue
            $workflow.on.workflow_call.inputs['tools-ref'].Contains('default') | Should -BeFalse
            $workflow.on.workflow_call.inputs.Contains('avm-authoring-version') | Should -BeFalse
        }
    }

    It 'uses tools-owned support at the explicit immutable revision in every legacy executable job' {
        $legacyNames = @(
            'bicep-module', 'bicep-module-deployment', 'bicep-module-preview', 'bicep-module-static'
        )
        foreach ($workflow in $legacyNames | ForEach-Object { $script:workflows[$_] }) {
            foreach ($job in $workflow.jobs.Values) {
                if (-not $job.Contains('steps')) { continue }
                $usesSupport = @($job.steps | Where-Object { $_['uses'] -like './.avm-tools/*' })
                if ($usesSupport.Count -eq 0) { continue }
                foreach ($caller in $job.steps | Where-Object { $_['name'] -in @('Check out caller', 'Check out module repository') }) {
                    $caller.with.Contains('sparse-checkout') | Should -BeFalse
                }
                $checkout = @($job.steps | Where-Object { $_.Contains('with') -and $_.with['repository'] -eq 'Azure/azure-verified-modules-tools' })
                $checkout.Count | Should -Be 1
                $checkout[0].with.ref | Should -BeExactly '${{ inputs.tools-ref }}'
                $checkout[0].with.path | Should -BeExactly '.avm-tools'
                $checkout[0].with.'persist-credentials' | Should -BeFalse
                $checkout[0].with.'sparse-checkout' | Should -Match 'scripts/bicep-workflows'
                $checkout[0].with.'sparse-checkout' | Should -Match 'repository-management/shared'
                $checkout[0].with.'sparse-checkout' | Should -Not -Match '(?m)^src$|^tests$'
                foreach ($step in $usesSupport) {
                    $actionName = $step.uses.Split('/')[-1]
                    $script:actions.ContainsKey($actionName) | Should -BeTrue
                    foreach ($key in $step.with.Keys) {
                        $script:actions[$actionName].inputs.Contains($key) | Should -BeTrue
                    }
                }
            }
        }
    }

    It 'declares validation and ARM override secrets at every reusable E2E boundary' {
        $secretNames = @(
            'ARM_CLIENT_ID_OVERRIDE', 'ARM_TENANT_ID_OVERRIDE', 'ARM_SUBSCRIPTION_ID_OVERRIDE',
            'VALIDATE_SUBSCRIPTION_IDS', 'TEST_SUBSCRIPTION_IDS', 'VALIDATE_SUBSCRIPTION_ID',
            'VALIDATE_TENANT_ID', 'VALIDATE_MANAGEMENT_GROUP_ID', 'ARM_MGMTGROUP_ID', 'TOKEN_NAMEPREFIX'
        )
        $definitions = @(
            ($script:entrypoints | Where-Object name -EQ 'Reusable: Bicep PR check')
            $script:workflows['bicep-module']
            $script:workflows['bicep-module-preview']
            $script:workflows['bicep-module-deployment']
            $script:workflows['bicep-module-runtime']
            $script:workflows['bicep-module-runtime-e2e']
            $script:workflows['bicep-module-runtime-deployment']
        )
        foreach ($definition in $definitions) {
            $expected = @($secretNames)
            if ($definition.name -in @('Reusable: Bicep Module Deployment', 'Reusable: Bicep Module Runtime Deployment')) {
                $expected += 'AVM_SECRETS_CONTEXT'
            }
            @($definition.on.workflow_call.secrets.Keys | Sort-Object) | Should -Be ($expected | Sort-Object)
            foreach ($secretName in $secretNames) {
                $definition.on.workflow_call.secrets[$secretName].required | Should -BeFalse
            }
        }
    }

    It 'packs all caller secrets across nested deployment reusable workflows' {
        foreach ($entry in @(
                @{ Workflow = 'bicep-module-runtime'; Job = 'e2e-test' }
                @{ Workflow = 'bicep-module-runtime-e2e'; Job = 'deploy' }
                @{ Workflow = 'bicep-module'; Job = 'job_module_deploy_validation' }
                @{ Workflow = 'bicep-module-preview'; Job = 'job_module_deploy_validation' }
            )) {
            $job = $script:workflows[$entry.Workflow].jobs[$entry.Job]
            @($job.secrets.Keys) | Should -Be @('AVM_SECRETS_CONTEXT')
            $job.secrets.AVM_SECRETS_CONTEXT | Should -BeExactly '${{ toJSON(secrets) }}'
        }
        $runtimeLeaf = $script:workflows['bicep-module-runtime-deployment']
        $runtimeLeaf.on.workflow_call.secrets.AVM_SECRETS_CONTEXT.required | Should -BeFalse
        $deploy = $runtimeLeaf.jobs.deploy.steps | Where-Object { $_['id'] -ceq 'deploy' }
        $deploy.env.AVM_CI_SECRETS | Should -BeExactly '${{ toJSON(secrets) }}'
        $deploy.env.AVM_SECRETS_CONTEXT | Should -BeExactly '${{ secrets.AVM_SECRETS_CONTEXT }}'
        $deploy.run | Should -Match 'Resolve-AvmWorkflowSecretsJson'
        $moduleLeaf = $script:workflows['bicep-module-deployment']
        $moduleLeaf.on.workflow_call.secrets.AVM_SECRETS_CONTEXT.required | Should -BeFalse
        $moduleDeployment = $moduleLeaf.jobs.job_module_deploy_validation.steps[-1].with
        $moduleDeployment.githubSecrets | Should -BeExactly '${{ toJSON(secrets) }}'
        $moduleDeployment.githubSecretsContext | Should -BeExactly '${{ secrets.AVM_SECRETS_CONTEXT }}'
    }

    It 'uses the shared pinned installer' {
        $runtimeNames = @(
            'bicep-module-runtime', 'bicep-module-runtime-deployment',
            'bicep-module-runtime-e2e', 'bicep-module-runtime-release',
            'bicep-module-runtime-static'
        )
        @($script:workflows.Keys | Where-Object { $_ -in $runtimeNames }) | Should -HaveCount 5
        foreach ($workflow in $runtimeNames | ForEach-Object { $script:workflows[$_] }) {
            $text = $workflow | ConvertTo-Json -Depth 100
            $text | Should -Not -Match '\.avm-entrypoint|github\.workflow_sha'
            $installers = @(
                foreach ($job in $workflow.jobs.Values) {
                    if (-not $job.Contains('steps')) { continue }
                    $job.steps | Where-Object { $_.name -in @('Install Avm.Authoring', 'Install AVM tools') }
                }
            )
            $installers.Count | Should -BeGreaterThan 0
            foreach ($installer in $installers) {
                $installer.uses | Should -Match '^Azure/azure-verified-modules-tools/\.github/actions/install-avm-authoring@[0-9a-f]{40}$'
            }
            $text | Should -Not -Match 'Install-PSResource -Name Avm\.Authoring'
        }
        $release = $script:workflows['bicep-module-runtime-release'].jobs.release
        $tagging = $release.steps | Where-Object { $_.name -eq 'Create module release tags' }
        $tagging.run | Should -Match 'Set-AvmBicepReleaseTags'
        $tagging.run | Should -Match 'RequireChangelog'
        $tagging.run | Should -Match 'PendingRelease'
    }

    It 'keeps authoring checks secret-free and limits deployment credentials to E2E' {
        $prCheck = $script:entrypoints | Where-Object name -EQ 'Reusable: Bicep PR check'
        $prCheck.jobs.check.permissions.contents | Should -BeExactly 'read'
        $prCheck.jobs.check.permissions.'id-token' | Should -BeExactly 'write'
        $prCheck.jobs.check.secrets | Should -BeExactly 'inherit'

        $runtime = $script:workflows['bicep-module-runtime']
        $runtime.permissions.Count | Should -Be 0
        @($runtime.jobs.Keys | Sort-Object) | Should -Be @(
            'discover-examples', 'e2e-test', 'pr-check', 'unit-test'
        )
        foreach ($job in @($runtime.jobs.'pr-check', $runtime.jobs.'unit-test')) {
            $job.permissions.contents | Should -BeExactly 'read'
            $job.permissions.Contains('id-token') | Should -BeFalse
            ($job | ConvertTo-Json -Depth 20) | Should -Not -Match '\bsecrets\b|AVM_CI_|azure/login|environment:'
        }
        @($runtime.jobs.'pr-check'.permissions.Keys) | Should -Be @('contents')
        foreach ($permission in $runtime.jobs.'pr-check'.permissions.Keys) {
            $prCheck.jobs.check.permissions[$permission] |
                Should -BeExactly $runtime.jobs.'pr-check'.permissions[$permission]
        }
        $runtime.jobs.'unit-test'.permissions.Contains('checks') | Should -BeFalse
        $prCheckRun = $runtime.jobs.'pr-check'.steps[-1].run
        $prCheckRun | Should -Match 'avm -SkipModuleVersionCheck pr-check --passthru'
        $prCheckRun | Should -Not -Match 'Write-PrCheckIssues'
        ($runtime.jobs.'pr-check' | ConvertTo-Json -Depth 20) |
            Should -Not -Match 'GH_TOKEN|AVM_GITHUB_CHECK_RUN_ID'
        $unitResult = @($runtime.jobs.'unit-test'.steps | Where-Object name -EQ 'Unit tests')
        $unitResult | Should -HaveCount 1
        $unitResult[0].id | Should -BeExactly 'unit-result'
        $unitResult[0].run | Should -Match 'Invoke-AvmTestUnit .* -SkipModuleVersionCheck -Recurse'
        $unitResult[0].run | Should -Not -Match '-IncludeCompliance'
        $unitResult[0].run | Should -Match 'ConvertTo-Json'
        $unitResult[0].run | Should -Match 'Normalize-UnitDiagnostic'
        $unitResult[0].run | Should -Not -Match 'Write-AvmLog|::(?:warning|error|notice)'
        $unitResult[0].run | Should -Match '\$authoringModule\.ExportedCommands\[''Write-AvmError''\]'
        $unitResult[0].run | Should -Match '& \$errorReporter -ErrorRecord \$_'
        $unitArtifact = @($runtime.jobs.'unit-test'.steps | Where-Object name -EQ 'Upload unit test result')
        $unitArtifact | Should -HaveCount 1
        $unitArtifact[0].if | Should -BeExactly 'always()'
        $unitArtifact[0].uses | Should -Match '^actions/upload-artifact@[0-9a-f]{40}$'
        $unitArtifact[0].with.'retention-days' | Should -Be 7
        $unitArtifact[0].with.path | Should -BeExactly '${{ steps.unit-result.outputs.resultPath }}'
        @($runtime.jobs.'unit-test'.steps | Where-Object name -EQ 'Report failed unit tests')[0].if |
            Should -BeExactly "steps.unit-result.outputs.failed == 'True'"
        $unitRun = @($runtime.jobs.'unit-test'.steps | Where-Object name -EQ 'Unit tests')[0].run
        $unitRun | Should -Match 'Authored unit tests did not return a validated child identity receipt'
        $unitRun | Should -Match '\$document\.authoring = \[ordered\]@\{'
        foreach ($field in @(
                'ChildProcessId', 'SourceManifest', 'SourceSha256', 'SourceModuleBase',
                'LoadedModuleBase', 'LoadedManifest', 'LoadedSha256', 'DiscoverableModuleBase',
                'Version', 'Guid', 'GetAvmToolModuleBase', 'InstallAvmToolModuleBase'
            )) {
            $unitRun | Should -Match ("(?m)^\s+{0}\s+=\s+\[(?:int|string)\]\`$receipt\.{0}\s*$" -f $field)
        }
        $unitRun | Should -Not -Match 'authoring\s*=\s*\$result\.Authoring'

        $e2e = $script:workflows['bicep-module-runtime-e2e']
        $deployment = $e2e.jobs.deploy
        $deployment.uses | Should -BeExactly './.github/workflows/bicep-module-runtime-deployment.yml'
        @($deployment.permissions.Keys | Sort-Object) | Should -Be @('contents', 'id-token')
        $deployment.permissions.contents | Should -BeExactly 'read'
        $deployment.permissions.'id-token' | Should -BeExactly 'write'
        $e2e.jobs.'select-deployments'.steps[-1].run | Should -Not -Match 'ConvertFrom-Json.*NoEnumerate'
    }

    It 'uses the Terraform-style per-module test hierarchy under one Bicep outer matrix' {
        $terraform = ConvertFrom-Yaml (Get-Content -LiteralPath (
                Join-Path $script:root '.github' 'workflows' 'terraform-module.yml') -Raw)
        $prCheck = $script:entrypoints | Where-Object name -EQ 'Reusable: Bicep PR check'
        $runtime = $script:workflows['bicep-module-runtime']

        @($prCheck.jobs.Keys | Sort-Object) | Should -Be @('bootstrap', 'check', 'initialize')
        $prCheck.jobs.check.name | Should -BeExactly '${{ matrix.modulePath }}'
        $prCheck.jobs.check.strategy.matrix | Should -BeExactly '${{ fromJSON(needs.initialize.outputs.moduleMatrix) }}'
        $prCheck.jobs.check.uses | Should -BeExactly './.github/workflows/bicep-module-runtime.yml'
        $prCheck.jobs.check.with.modulePath | Should -BeExactly '${{ matrix.modulePath }}'
        $prCheck.jobs.check.with.moduleTestFilePaths | Should -BeExactly '${{ matrix.moduleTestFilePaths }}'
        $prCheck.jobs.check.with.psRuleModuleTestFilePaths | Should -BeExactly '${{ matrix.psRuleModuleTestFilePaths }}'
        $prCheck.jobs.check.with.e2eRoute | Should -BeExactly '${{ matrix.e2eRoute }}'
        $prCheck.jobs.check.with.workflowInput | Should -BeExactly '${{ needs.initialize.outputs.workflowInput }}'
        $prCheck.jobs.check.with.baseCommit | Should -BeExactly '${{ needs.initialize.outputs.baseCommit }}'
        $prCheck.jobs.check.with['tools-ref'] | Should -BeExactly '${{ inputs.tools-ref }}'

        $runtime.jobs.'pr-check'.name | Should -BeExactly 'PR check'
        $runtime.jobs.'unit-test'.name | Should -BeExactly 'Unit tests'
        $runtime.jobs.'discover-examples'.name | Should -BeExactly 'Select E2E tests and subscriptions'
        $script:workflows['bicep-module-runtime-e2e'].jobs.'select-deployments'.name |
            Should -BeExactly '${{ inputs.modulePath }}: Select E2E tests and subscriptions'
        foreach ($jobName in @('pr-check', 'unit-test', 'discover-examples')) {
            @($runtime.jobs[$jobName].steps | ForEach-Object name) | Should -Contain 'Check out module repository'
            @($runtime.jobs[$jobName].steps | ForEach-Object name) | Should -Contain 'Download AVM tools from build job'
        }
        @($runtime.jobs.'pr-check'.steps | ForEach-Object name) | Should -Contain 'PR check'
        @($runtime.jobs.'unit-test'.steps | ForEach-Object name) | Should -Contain 'Unit tests'
        @($runtime.jobs.'discover-examples'.steps | ForEach-Object name) | Should -Contain 'Select E2E tests and subscriptions'
        $runtime.jobs.'e2e-test'.needs | Should -BeExactly 'discover-examples'
        $runtime.jobs.'e2e-test'.strategy.'fail-fast' | Should -BeFalse
        $runtime.jobs.'e2e-test'.Contains('continue-on-error') | Should -BeFalse
        $runtime.jobs.'e2e-test'.uses | Should -BeExactly './.github/workflows/bicep-module-runtime-deployment.yml'
        $runtime.jobs.'e2e-test'.with['tools-ref'] | Should -BeExactly '${{ inputs.tools-ref }}'
        $script:workflows['bicep-module-runtime-e2e'].jobs.deploy.with['tools-ref'] |
            Should -BeExactly '${{ inputs.tools-ref }}'
    }

    It 'names both E2E matrix callers and the visible child by classification and scenario' {
        $runtime = $script:workflows['bicep-module-runtime'].jobs.'e2e-test'
        $alternate = $script:workflows['bicep-module-runtime-e2e'].jobs.deploy
        $deployment = $script:workflows['bicep-module-runtime-deployment']

        $runtime.strategy.matrix.testCase | Should -BeExactly '${{ fromJSON(needs.discover-examples.outputs.deploymentMatrix) }}'
        $alternate.strategy.matrix.testCase | Should -BeExactly '${{ fromJSON(needs.select-deployments.outputs.deploymentMatrix) }}'
        foreach ($job in @($runtime, $alternate)) {
            $job.name | Should -BeExactly "Run `${{ matrix.testCase.IsRequired && 'Required' || 'Optional' }} E2E test: `${{ matrix.testCase.Name }}"
            $job.with.testCase | Should -BeExactly '${{ toJSON(matrix.testCase) }}'
        }
        $deployment.jobs.deploy.name | Should -BeExactly "E2E test (`${{ fromJSON(inputs.testCase).IsRequired && 'required' || 'optional' }}): `${{ fromJSON(inputs.testCase).Name }} - `${{ fromJSON(inputs.testCase).SubscriptionName }}"
    }

    It 'uses configured required scenarios for <ModulePath> in <Workflow>' -ForEach @(
        @{ Workflow = 'bicep-module-runtime'; Job = 'discover-examples'; ModulePath = 'avm/res/example/widget'; Expected = @($true, $true, $true, $false, $false, $false, $false) }
        @{ Workflow = 'bicep-module-runtime-e2e'; Job = 'select-deployments'; ModulePath = 'avm/res/example/widget'; Expected = @($true, $true, $true, $false, $false, $false, $false) }
        @{ Workflow = 'bicep-module-runtime'; Job = 'discover-examples'; ModulePath = 'avm/utl/example/widget'; Expected = @($true, $true, $false, $false, $false, $false, $false) }
        @{ Workflow = 'bicep-module-runtime-e2e'; Job = 'select-deployments'; ModulePath = 'avm/utl/example/widget'; Expected = @($true, $true, $false, $false, $false, $false, $false) }
        @{ Workflow = 'bicep-module-runtime'; Job = 'discover-examples'; ModulePath = 'avm/ptn/example/widget'; Expected = @($true, $true, $false, $false, $false, $false, $false) }
        @{ Workflow = 'bicep-module-runtime-e2e'; Job = 'select-deployments'; ModulePath = 'avm/ptn/example/widget'; Expected = @($true, $true, $false, $false, $false, $false, $false) }
    ) {
        $step = $script:workflows[$Workflow].jobs[$Job].steps | Where-Object { $_['id'] -ceq 'select' }
        $tokens = $null
        $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseInput($step.run, [ref]$tokens, [ref]$errors)
        $errors | Should -BeNullOrEmpty
        $loops = @($ast.FindAll({
                    param($node)
                    $node -is [Management.Automation.Language.ForEachStatementAst] -and
                    $node.Extent.Text.StartsWith('foreach ($testCase in $matrix)')
                }, $true))
        $loops | Should -HaveCount 1
        $step.run | Should -Match 'Get-AvmE2eScenarioSelection'
        $matrix = @('default', 'defaults', 'waf-aligned', 'max', 'child-defaults', 'Defaults', 'WAF-aligned' | ForEach-Object {
                [pscustomobject]@{ Name = $_; SubscriptionName = 'Configured subscription 1'; E2eIgnore = $false; ConcurrencyGroup = 'fixture-lock' }
            })
        $savedModulePath = $env:MODULE_PATH
        try {
            $env:MODULE_PATH = $ModulePath
            $moduleType = [regex]::Match($ModulePath, '^avm/(?<type>res|ptn|utl)/').Groups['type'].Value
            $scenarioSelection = Get-AvmE2eScenarioSelection -ModuleType $moduleType `
                -Names @($matrix.Name) -SkipModuleVersionCheck
            & ([scriptblock]::Create($loops[0].Extent.Text))
        }
        finally {
            $env:MODULE_PATH = $savedModulePath
        }
        $decoded = @(ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $matrix -Depth 20 -Compress))
        $decoded.IsRequired | Should -Be $Expected
        @($decoded | Where-Object { $_.IsRequired -isnot [bool] }) | Should -BeNullOrEmpty
        @($decoded | Where-Object { $_.SubscriptionName -cne 'Configured subscription 1' -or
                $_.ConcurrencyGroup -cne 'fixture-lock' -or $_.E2eIgnore }) | Should -BeNullOrEmpty
    }

    It 'makes each prepared runtime package discoverable by its exact module name without a fallback' {
        $runtime = $script:workflows['bicep-module-runtime']
        $selectors = @(
            $runtime.jobs.'pr-check'.steps,
            $runtime.jobs.'unit-test'.steps,
            $runtime.jobs.'discover-examples'.steps,
            $script:workflows['bicep-module-runtime-deployment'].jobs.deploy.steps,
            $script:workflows['bicep-module-runtime-e2e'].jobs.'select-deployments'.steps,
            $script:workflows['bicep-module-runtime-release'].jobs.release.steps
        ) | ForEach-Object {
            @($_ | Where-Object name -In @('Select prepared authoring runtime', 'Verify downloaded AVM tools'))
        }

        $selectors | Should -HaveCount 6
        foreach ($selector in $selectors) {
            $selector.run | Should -Match 'avm-authoring-discovery'
            $selector.run | Should -Match 'PSModulePath'
            $selector.run | Should -Match 'Import-Module -Name Avm\.Authoring -Global -PassThru -ErrorAction Stop'
            $selector.run | Should -Match 'only discoverable Avm\.Authoring module'
            $selector.run | Should -Match 'Prepared Avm\.Authoring discovery package does not match'
            $selector.run | Should -Not -Match 'Install-Module|Install-PSResource'
        }
        @($runtime.jobs.'unit-test'.steps | Where-Object name -EQ 'Unit tests')[0].run |
            Should -Match 'Authored unit setup did not retain the exact admitted Avm\.Authoring package'
    }

    It 'acquires each runtime case lock only in the executable lifecycle job, never its waiting caller' {
        $caller = $script:workflows['bicep-module-runtime-e2e'].jobs.deploy
        $caller.Contains('concurrency') | Should -BeFalse
        $caller.uses | Should -BeExactly './.github/workflows/bicep-module-runtime-deployment.yml'
        $caller.with.testCase | Should -BeExactly '${{ toJSON(matrix.testCase) }}'
        $leaf = $script:workflows['bicep-module-runtime-deployment'].jobs.deploy
        $leaf.Contains('uses') | Should -BeFalse
        $leaf.concurrency.group | Should -BeExactly '${{ fromJSON(inputs.testCase).EnvironmentConcurrencyGroup || fromJSON(inputs.testCase).ConcurrencyGroup }}'
        $leaf.concurrency.queue | Should -BeExactly 'max'
        $leaf.environment | Should -BeExactly 'avm-validation'
        foreach ($phase in @('Validate (What-If) and deploy test to Azure', 'Run post-deployment tests, then clean up if enabled', 'Retry deleting leftover test resources (only if an earlier step failed)')) {
            @($leaf.steps | Where-Object { $_['name'] -ceq $phase }).Count | Should -Be 1
        }
    }

    It 'keeps nested reusable calls relative and forwards the immutable tools contract' {
        foreach ($name in @('bicep-module', 'bicep-module-preview')) {
            $job = $script:workflows[$name].jobs.job_module_deploy_validation
            $job.uses | Should -BeExactly './.github/workflows/bicep-module-deployment.yml'
            $job.with.'tools-ref' | Should -BeExactly '${{ inputs.tools-ref }}'
            $job.with.Contains('avm-authoring-version') | Should -BeFalse
            @($job.secrets.Keys) | Should -Be @('AVM_SECRETS_CONTEXT')
            $job.secrets.AVM_SECRETS_CONTEXT | Should -BeExactly '${{ toJSON(secrets) }}'
        }
    }

    It 'runs packaged deployment phases through the CLI with renewable completion and recovery guards' {
        $steps = $script:workflows['bicep-module-runtime-deployment'].jobs.deploy.steps
        $deploy = $steps | Where-Object { $_['id'] -eq 'deploy' }
        $renew = $steps | Where-Object { $_['id'] -eq 'renew_oidc' }
        $complete = $steps | Where-Object { $_['name'] -eq 'Run post-deployment tests, then clean up if enabled' }
        $recover = $steps | Where-Object { $_['name'] -eq 'Retry deleting leftover test resources (only if an earlier step failed)' }

        $renew | Should -Not -BeNullOrEmpty
        $deploy.env.METADATA_LOCATION | Should -BeExactly 'WestEurope'
        $deploy.env.RESOURCE_GROUP_PREFIX | Should -BeExactly 'avm'
        $deploy.env.AVM_TEST_MODULE_PATH | Should -BeExactly '${{ steps.context.outputs.ModulePath }}'
        $deploy.env.RESOURCE_LOCATION | Should -BeExactly '${{ fromJSON(inputs.workflowInput).customLocation }}'
        $deploy.env.NAME_PREFIX | Should -BeExactly '${{ steps.context.outputs.NamePrefix }}'
        $deploy.run | Should -Match '\[string\]::IsNullOrWhiteSpace\(\$env:NAME_PREFIX\)'
        $deploy.run | Should -Match '\$env:localToken_namePrefix = \$env:NAME_PREFIX'
        $deploy.run | Should -Match "'test', 'e2e'"
        $deploy.run | Should -Match ([regex]::Escape("'--location', `$env:METADATA_LOCATION"))
        $deploy.run | Should -Match ([regex]::Escape("'--resource-group-prefix', `$env:RESOURCE_GROUP_PREFIX"))
        $deploy.run | Should -Match ([regex]::Escape("'--resource-location', `$env:RESOURCE_LOCATION"))
        $deploy.run | Should -Not -Match 'Invoke-AvmTestE2e'
        $complete.run | Should -Match 'avm -SkipModuleVersionCheck test e2e'
        $complete.run | Should -Not -Match 'Invoke-AvmTestE2e'
        $recover.run | Should -Match 'avm -SkipModuleVersionCheck test cleanup'
        $recover.run | Should -Not -Match 'Invoke-AvmTestCleanup'
        $complete.if | Should -Match 'steps\.renew_oidc\.outcome == ''success'''
        $recover.if | Should -Match 'steps\.renew_oidc\.outcome == ''success'''
        $recover.if | Should -Match "removeDeployment == 'true'"
        foreach ($step in @($deploy, $complete)) {
            $step.env.REMOVE_DEPLOYMENT | Should -BeExactly '${{ fromJSON(inputs.workflowInput).removeDeployment }}'
            $step.run | Should -Match '--keep-resources='
        }
        $upload = $steps | Where-Object { $_['name'] -eq 'Upload clean-up state for later recovery' }
        $upload.if | Should -BeExactly "always() && steps.context.outcome == 'success'"
        $upload.with.path | Should -Match 'avm-bicep-state/\*\.json'
        $renew.if | Should -Match 'always\(\)'
        $recover.if | Should -Match 'cancelled\(\)'
        $recover.'timeout-minutes' | Should -Be 20
    }

    It 'keeps generic validation and nested deployment on the same explicit target commit' {
        foreach ($name in @('bicep-module-preview')) {
            foreach ($job in $script:workflows[$name].jobs.Values) {
                if (-not $job.Contains('steps')) { continue }
                foreach ($step in $job.steps | Where-Object { $_['name'] -eq 'Check out caller' }) {
                    $step.with.ref | Should -BeExactly '${{ inputs.targetCommit }}'
                    $step.with.'persist-credentials' | Should -BeFalse
                }
            }
        }
        foreach ($name in @('bicep-module-preview')) {
            $script:workflows[$name].jobs.job_module_deploy_validation.with.targetCommit | Should -BeExactly '${{ inputs.targetCommit }}'
        }
        $inner = $script:workflows['bicep-module-deployment']
        $inner.on.workflow_call.inputs.targetCommit.required | Should -BeFalse
        ($inner.jobs.job_module_deploy_validation.steps | Where-Object { $_['name'] -eq 'Check out module repository' }).with.ref |
            Should -BeExactly '${{ inputs.targetCommit || github.sha }}'
    }

    It 'routes Azure Local consumers through the shared runtime without another workflow' {
        $runtime = $script:workflows['bicep-module-runtime']
        $alternate = $script:workflows['bicep-module-runtime-e2e']
        $deployment = $script:workflows['bicep-module-runtime-deployment']

        $runtime.jobs.'discover-examples'.if | Should -Match "e2eRoute == 'azure-local'"
        $runtime.jobs.'e2e-test'.with.e2eRoute | Should -BeExactly '${{ inputs.e2eRoute }}'
        $alternate.on.workflow_call.inputs.e2eRoute.default | Should -BeExactly 'native'
        $alternate.jobs.deploy.with.e2eRoute | Should -BeExactly '${{ inputs.e2eRoute }}'
        $deployment.on.workflow_call.inputs.e2eRoute.default | Should -BeExactly 'native'
        foreach ($workflow in @($runtime, $alternate)) {
            $selection = @($workflow.jobs.Values | ForEach-Object {
                    if ($_.Contains('steps')) {
                        @($_.steps | Where-Object { $_['id'] -ceq 'select' })
                    }
                } | Where-Object { $null -ne $_ })[0]
            $selection.env.E2E_ROUTE | Should -BeExactly '${{ inputs.e2eRoute }}'
            $selection.run | Should -Match 'ExpectedSubscriptionTag'
            $selection.run | Should -Match 'Get-AvmBicepE2eDeploymentMatrix @selectionParameters'
            $selection.run | Should -Not -Match 'Get-AvmBicepE2eDeploymentMatrix[^\r\n]*-ExpectedSubscriptionTag'
        }

        $steps = $deployment.jobs.deploy.steps
        $names = @($steps | ForEach-Object name)
        foreach ($name in @(
                'Prepare Azure Local consumer lock',
                'Preflight Azure Local fixture',
                'Inspect Azure Local environment lock',
                'Acquire Azure Local environment lock',
                'Initialize Azure Local consumer',
                'Complete Azure Local consumer',
                'Release Azure Local environment lock'
            )) {
            $names | Should -Contain $name
        }
        $checkout = $steps | Where-Object name -EQ 'Check out workflow support'
        $checkout.with.'sparse-checkout' | Should -Match '\.github/actions/azure-local-environment-lease'
        $leaseSteps = @($steps | Where-Object { $_['uses'] -ceq './.avm-tools/.github/actions/azure-local-environment-lease' })
        @($leaseSteps.with.operation) | Should -Be @('status', 'acquire', 'release')
        $preflight = $steps | Where-Object name -EQ 'Preflight Azure Local fixture'
        $preflight.run | Should -Match '(?s)Initialize-HciTestConsumer.*-PreflightOnly'
        $preflight.if | Should -Match "e2eRoute == 'azure-local'"
        $context = $steps | Where-Object name -EQ 'Check selected test and install Azure tools'
        $context.run | Should -Match 'Get-AvmBicepE2eTestContext @contextParameters'
        $context.run | Should -Not -Match 'Get-AvmBicepE2eTestContext[^\r\n]*-ExpectedSubscriptionTag'
        $initialize = $steps | Where-Object name -EQ 'Initialize Azure Local consumer'
        $initialize.run | Should -Match 'Initialize-HciTestConsumer'
        $initialize.if | Should -Match "hci-lease-acquire\.outputs\.acquired == 'true'"
        $deployStep = $steps | Where-Object name -EQ 'Validate (What-If) and deploy test to Azure'
        $deployStep.run | Should -Match 'avm-hci-deployment-parameters\.json'
        $deployStep.run | Should -Match ([regex]::Escape("'--parameter-file', `$parameterFile"))
        $deployStep.run | Should -Match ([regex]::Escape("'--protected-resource-ids', `$protectedResourceIds"))
        $complete = $steps | Where-Object name -EQ 'Run post-deployment tests, then clean up if enabled'
        $complete.run | Should -Match 'CleanupDeferred'
        $release = $steps | Where-Object name -EQ 'Release Azure Local environment lock'
        $release.if | Should -Match 'hci-consumer-complete\.outcome == ''success'''
        $release.if | Should -Match 'hci-initializer-lease\.outputs\.release == ''true'''
        @((Get-ChildItem -LiteralPath (Join-Path $script:root '.github' 'workflows') -Filter '*azure-local*.yml')) |
            Should -BeNullOrEmpty
    }

    It 'resolves initializer implementations from the remote action checkout rather than the caller' {
        foreach ($name in @('bicep-workflow-input', 'bicep-module-test-files', 'bicep-workflow-matrix')) {
            $action = $script:actions[$name]
            foreach ($step in $action.runs.steps) {
                $step.env.AVM_ACTION_PATH | Should -BeExactly '${{ github.action_path }}'
                $step.run | Should -Match "Join-Path .env:AVM_ACTION_PATH '\.\.' '\.\.' '\.\.'"
                $step.run | Should -Match "Join-Path .root 'scripts' 'bicep-workflows'"
                $step.run | Should -Not -Match "Join-Path .env:GITHUB_WORKSPACE 'scripts'"
            }
        }
        @($script:actions['bicep-workflow-matrix'].outputs.Keys | Sort-Object) |
            Should -Be @('baseCommit', 'hasModules', 'includeAllVersionedModules', 'moduleMatrix', 'targetCommit', 'workflowInput')
    }

    It 'exposes a self-contained composite initializer for thin caller-owned module groups' {
        $initializer = $script:actions['bicep-pr-check-initializer']
        @($initializer.inputs.Keys | Sort-Object) |
            Should -Be @('authoringRef', 'authoringSource', 'deploymentValidation', 'keepResources', 'modulePaths')
        $initializer.inputs.deploymentValidation.default | Should -BeExactly 'true'
        $initializer.inputs.keepResources.default | Should -BeExactly 'false'
        ($initializer.runs.steps | Where-Object { $_['id'] -eq 'gate' }).env.KEEP_RESOURCES |
            Should -BeExactly '${{ inputs.keepResources }}'
        @($initializer.outputs.Keys | Sort-Object) |
            Should -Be @('admitted', 'authoringArtifact', 'baseCommit', 'hasModules', 'hasOptionalModules', 'hasRequiredModules', 'moduleMatrix', 'optionalRequested', 'requiredErrors', 'requiredRequested', 'targetCommit', 'workflowInput')
        $initialize = $initializer.runs.steps | Where-Object { $_['id'] -eq 'initialize' }
        $initialize.env.REQUIRED | Should -BeExactly '${{ steps.gate.outputs.required }}'
        $initialize.env.OPTIONAL | Should -BeExactly '${{ steps.gate.outputs.optional }}'
        $initialize.env.KEEP_RESOURCES | Should -BeExactly '${{ inputs.keepResources }}'
        $text = Get-Content -LiteralPath (Join-Path $script:root '.github' 'actions' 'bicep-pr-check-initializer' 'action.yml') -Raw
        $text | Should -Match 'Initialize-AvmBicepWorkflowMatrix'
        $text | Should -Match 'BicepWorkflowOrchestration'
        $text | Should -Match 'git -C \$env:GITHUB_WORKSPACE diff'
        $text | Should -Not -Match 'Invoke-AvmBicepWorkflowGit'
        $text | Should -Match 'actions/upload-artifact@[0-9a-f]{40}'
        $text | Should -Match 'deploymentValidation must be exactly true or false'
        $text | Should -Match '\$required = if \(\$manual\)'
        $text | Should -Match '\$optional = if \(\$manual\)'
        $text | Should -Match '\$env:DEPLOYMENT_VALIDATION -ceq ''true'''
        $text | Should -Match "labels -ccontains 'PR: Run Required E2E Tests'"
        $text | Should -Not -Match 'utilities[/\\]|Get-TestSubscriptionTag|avm\.template\.module\.preview'
        foreach ($step in $initializer.runs.steps | Where-Object { $_['uses'] }) {
            $step.uses | Should -Match '@[0-9a-f]{40}$'
        }
    }

    It 'forwards the event pull request head as data without deriving a branch tip or mutable base' {
        $action = $script:actions['bicep-workflow-matrix']
        $action.inputs.pullRequestHeadCommit.required | Should -BeFalse
        $action.inputs.pullRequestHeadCommit.Contains('default') | Should -BeFalse
        $step = $action.runs.steps[0]
        $step.env.PULL_REQUEST_HEAD_COMMIT | Should -BeExactly '${{ inputs.pullRequestHeadCommit }}'
        $step.run | Should -Match 'PullRequestHeadCommit = \$env:PULL_REQUEST_HEAD_COMMIT'
        $step.run.IndexOf('Initialize-AvmWorkflowMatrix @parameters') |
            Should -BeLessThan $step.run.IndexOf('Write-AvmWorkflowOutput')
    }

    It 'prepares managed policy tools with the same validated caller path as native analysis' {
        $steps = $script:actions['bicep-validation'].runs.steps
        $setup = $steps | Where-Object { $_['id'] -eq 'setup' }
        $setup.env.MODULE_PATH | Should -BeExactly '${{ inputs.modulePath }}'
        $setup.run | Should -Match 'Resolve-AvmWorkflowPath -Root \$env:GITHUB_WORKSPACE -RelativePath \$env:MODULE_PATH'
        $setup.run | Should -Match 'Initialize-AvmWorkflow .* -Path \$modulePath '
        $validation = $steps | Where-Object { $_['name'] -eq 'Run package validation' }
        $validation.env.MODULE_PATH | Should -BeExactly '${{ inputs.modulePath }}'
        $validation.run | Should -Match 'ModulePath = \$env:MODULE_PATH'
        $validation.Contains('if') | Should -BeFalse
        $setup.Contains('continue-on-error') | Should -BeFalse
    }

    It 'exposes the shared mapped-identity resolver without package setup or Azure access' {
        $action = $script:actions['bicep-module-identity']
        @($action.inputs.Keys | Sort-Object) | Should -Be @('moduleClientIds', 'modulePath', 'tenantId')
        foreach ($inputName in $action.inputs.Keys) {
            $action.inputs[$inputName].required | Should -BeTrue
            $action.inputs[$inputName].Contains('default') | Should -BeFalse
        }
        @($action.outputs.Keys | Sort-Object) | Should -Be @('clientId', 'identityKey', 'moduleRoot', 'tenantId')
        $action.runs.steps.Count | Should -Be 1
        $step = $action.runs.steps[0]
        $step.env.AVM_ACTION_PATH | Should -BeExactly '${{ github.action_path }}'
        $step.env.MODULE_PATH | Should -BeExactly '${{ inputs.modulePath }}'
        $step.env.VALIDATE_MODULE_CLIENT_IDS | Should -BeExactly '${{ inputs.moduleClientIds }}'
        $step.env.VALIDATE_TENANT_ID | Should -BeExactly '${{ inputs.tenantId }}'
        $step.run | Should -Match 'Get-AvmWorkflowModuleIdentity -Root \$env:GITHUB_WORKSPACE'
        $step.run | Should -Match "Join-Path .root 'scripts' 'bicep-workflows' 'Deployment.ps1'"
        $step.run.IndexOf('Get-AvmWorkflowModuleIdentity') | Should -BeLessThan $step.run.IndexOf('Write-AvmWorkflowOutput')
        ($action | ConvertTo-Json -Depth 20) |
            Should -Not -Match 'VALIDATE_CLIENT_ID|AZURE_CREDENTIALS|azure/login|Initialize-AvmWorkflow|Import-AvmWorkflowPackage|ConvertFrom-Json'
    }

    It 'parses every embedded PowerShell script without interpolated workflow expressions' {
        $steps = @(
            foreach ($workflow in (@($script:workflows.Values) + $script:entrypoints)) {
                foreach ($job in $workflow.jobs.Values) {
                    if ($job.Contains('uses') -and -not $job.uses.StartsWith('./')) {
                        $job.uses | Should -Match '@[0-9a-f]{40}$'
                    }
                    if ($job.Contains('steps')) { $job.steps }
                }
            }
            foreach ($action in $script:actions.Values) { $action.runs.steps }
        )
        foreach ($step in $steps) {
            if ($step.Contains('run')) {
                $step.shell | Should -Be 'pwsh'
                $step.run | Should -Not -Match '\$\{\{'
                $tokens = $null
                $parseErrors = $null
                $null = [Management.Automation.Language.Parser]::ParseInput($step.run, [ref]$tokens, [ref]$parseErrors)
                @($parseErrors).Count | Should -Be 0 -Because $step.name
            }
            if ($step['uses'] -and -not $step.uses.StartsWith('./')) {
                $step.uses | Should -Match '@[0-9a-f]{40}$'
            }
        }
    }

    It 'never resolves shared implementations through registry utilities or caller-local templates' {
        $files = @(Get-ChildItem -LiteralPath (Join-Path $script:root 'scripts' 'bicep-workflows') -File)
        $files += @(Get-ChildItem -LiteralPath (Join-Path $script:root '.github' 'workflows') -Filter 'bicep-module*.yml')
        $files += @(Get-ChildItem -Path (Join-Path $script:root '.github' 'actions' 'bicep-*' 'action.yml') -File)
        foreach ($file in $files) {
            $text = Get-Content -LiteralPath $file.FullName -Raw
            $text | Should -Not -Match 'utilities[/\\]|\.github/actions/templates|bicep publish|avm publish|az deployment|Add-MpPreference'
        }
    }
}

Describe 'Bicep required checks and deployment guards' {
    It 'selects only the appropriate deployment steps when ignored is <Ignored>' -ForEach @(
        @{ Ignored = $true }
        @{ Ignored = $false }
    ) {
        $steps = $script:workflows['bicep-module-deployment'].jobs.job_module_deploy_validation.steps
        $selected = @(foreach ($step in $steps) {
                if ($step.name -eq 'Skip test (not selected to run)') {
                    $step.if | Should -BeExactly 'fromJSON(inputs.testCase).e2eIgnore'
                    if ($Ignored) { $step }
                }
                else {
                    $step.if | Should -BeExactly '${{ !fromJSON(inputs.testCase).e2eIgnore }}'
                    if (-not $Ignored) { $step }
                }
            })
        if ($Ignored) {
            $selected.Count | Should -Be 1
            $selected[0].name | Should -BeExactly 'Skip test (not selected to run)'
            $selected[0].run | Should -Match 'Deployment skipped'
            $selected[0].Contains('uses') | Should -BeFalse
            $selected[0].run | Should -Not -Match 'GITHUB_WORKSPACE|Initialize-AvmWorkflow|Import-Module'
        }
        else {
            $selected.Count | Should -Be 4
            $selected[-1].uses | Should -BeExactly './.avm-tools/.github/actions/bicep-deployment'
        }
    }

    It 'preserves stable jobs, required/advisory matrices, and skip/failure dependencies' {
        foreach ($name in @('bicep-module', 'bicep-module-preview')) {
            $jobs = $script:workflows[$name].jobs
            $jobs.job_module_static_validation.name | Should -BeExactly 'Static validation'
            $jobs.job_psrule_must.strategy.matrix.baseline.baselineName |
                Should -Be @('Azure.Pillar.Reliability', 'CB.AVM.WAF.Security')
            $jobs.job_psrule_opt.strategy.matrix.baseline.baselineName |
                Should -Be @('Azure.Default', 'Azure.Pillar.Security')
            foreach ($key in @('job_psrule_must', 'job_psrule_opt')) {
                $jobs[$key].strategy.'fail-fast' | Should -BeFalse
                $jobs[$key].if | Should -Match "!= '\[\]'"
                $jobs[$key].if | Should -Match "!= ''"
                $jobs[$key].Contains('continue-on-error') | Should -BeFalse
            }
            $jobs.job_module_deploy_validation.if | Should -Match '!cancelled\(\)'
            $jobs.job_module_deploy_validation.if | Should -Match "job_psrule_must.result != 'failure'"
            $jobs.job_module_deploy_validation.needs | Should -Not -Contain 'job_psrule_opt'
            $jobs.job_module_deploy_validation.if | Should -Match "moduleTestFilePaths != '\[\]'"
        }
    }

    It 'preserves environment-bound identity and one whole-lifecycle lock' {
        foreach ($name in @('bicep-module', 'bicep-module-preview')) {
            $jobs = $script:workflows[$name].jobs
            $jobs.job_initialize_subscription_selection.environment | Should -BeExactly 'avm-validation'
            $jobs.job_initialize_subscription_selection.permissions.Contains('id-token') | Should -BeFalse
        }
        $job = $script:workflows['bicep-module-deployment'].jobs.job_module_deploy_validation
        $job.environment | Should -BeExactly 'avm-validation'
        $job.permissions.'id-token' | Should -Be 'write'
        $job.concurrency.group | Should -BeExactly '${{ fromJSON(inputs.testCase).concurrencyGroup }}'
        foreach ($step in $job.steps | Where-Object name -NE 'Skip test (not selected to run)') {
            $step.if | Should -Match '!fromJSON\(inputs.testCase\).e2eIgnore'
        }
    }

    It 'keeps fork static validation free of secrets, environments, login and publication' {
        $workflow = $script:workflows['bicep-module-runtime-static']
        @($workflow.jobs.Keys) | Should -Be @('static')
        $text = Get-Content -LiteralPath (Join-Path $script:root '.github' 'workflows' 'bicep-module-runtime-static.yml') -Raw
        $text | Should -Not -Match '\bsecrets\b|id-token|azure/login|environment:|bicep-release-tags'
        $workflow.jobs.static.env.AVM_CI_VARIABLES | Should -BeExactly '{}'
        $workflow.jobs.static.env.AVM_CI_SECRETS | Should -BeExactly '{}'
        $workflow.jobs.static.steps[-1].run | Should -Match 'Invoke-AvmTestUnit'
    }

    It 'selects only the published module client mapping while preserving tenant and subscription precedence' {
        $pool = '${{ vars.VALIDATE_SUBSCRIPTION_IDS || vars.TEST_SUBSCRIPTION_IDS || secrets.VALIDATE_SUBSCRIPTION_IDS || secrets.TEST_SUBSCRIPTION_IDS }}'
        $managementGroup = '${{ vars.VALIDATE_MANAGEMENT_GROUP_ID || vars.ARM_MGMTGROUP_ID || secrets.VALIDATE_MANAGEMENT_GROUP_ID || secrets.ARM_MGMTGROUP_ID }}'
        foreach ($name in @('bicep-module', 'bicep-module-preview')) {
            $jobs = $script:workflows[$name].jobs
            $jobs.job_initialize_subscription_selection.steps[-1].env.TEST_SUBSCRIPTION_IDS | Should -BeExactly $pool
            $jobs.job_initialize_subscription_selection.steps[-1].env.VALIDATE_MODULE_CLIENT_IDS |
                Should -BeExactly '${{ vars.VALIDATE_MODULE_CLIENT_IDS }}'
            $jobs.job_initialize_subscription_selection.steps[-1].env.VALIDATE_TENANT_ID |
                Should -BeExactly '${{ vars.VALIDATE_TENANT_ID || secrets.VALIDATE_TENANT_ID }}'
            foreach ($jobName in @('job_psrule_must', 'job_psrule_opt')) {
                $jobs[$jobName].steps[-1].env.TEST_SUBSCRIPTION_IDS | Should -BeExactly $pool
                $jobs[$jobName].steps[-1].env.ARM_MGMTGROUP_ID | Should -BeExactly $managementGroup
                $jobs[$jobName].steps[-1].env.Contains('AZURE_CREDENTIALS') | Should -BeFalse
            }
        }
        $deployment = $script:workflows['bicep-module-deployment'].jobs.job_module_deploy_validation.steps[-1].with
        $deployment.subscriptionPool | Should -BeExactly $pool
        $deployment.managementGroupId | Should -BeExactly $managementGroup
        $deployment.fallbackSubscriptionId | Should -BeExactly '${{ vars.VALIDATE_SUBSCRIPTION_ID || secrets.VALIDATE_SUBSCRIPTION_ID }}'
        $deployment.moduleClientIds | Should -BeExactly '${{ vars.VALIDATE_MODULE_CLIENT_IDS }}'
        $deployment.tenantId | Should -BeExactly '${{ vars.VALIDATE_TENANT_ID || secrets.VALIDATE_TENANT_ID }}'
        $deployment.Contains('clientId') | Should -BeFalse
        $deployment.Contains('azureCredentials') | Should -BeFalse
        $selection = $script:actions['bicep-subscription-selection'].runs.steps[-1].run
        $selection | Should -Match 'ModuleClientIds = \$validation\.moduleClientIds'
        $selection | Should -Match 'PoolJson = \$validation\.poolJson'
        foreach ($name in @('bicep-module-preview')) {
            $jobs = $script:workflows[$name].jobs
            $jobs.job_module_deploy_validation.with.tokenNamePrefix | Should -BeExactly 'gci'
            $jobs.job_psrule_must.steps[-1].env.TOKEN_NAMEPREFIX | Should -BeExactly 'gci'
            $jobs.job_psrule_opt.steps[-1].env.TOKEN_NAMEPREFIX | Should -BeExactly 'gci'
        }
    }

    It 'admits ARM overrides only for fork-owned manual runs and preserves secret precedence' {
        $allow = '${{ github.event_name == ''workflow_dispatch'' && github.event.repository.fork }}'
        $overrides = [ordered]@{
            armClientIdOverride = '${{ secrets.ARM_CLIENT_ID_OVERRIDE || vars.ARM_CLIENT_ID_OVERRIDE }}'
            armTenantIdOverride = '${{ secrets.ARM_TENANT_ID_OVERRIDE || vars.ARM_TENANT_ID_OVERRIDE }}'
            armSubscriptionIdOverride = '${{ secrets.ARM_SUBSCRIPTION_ID_OVERRIDE || vars.ARM_SUBSCRIPTION_ID_OVERRIDE }}'
        }
        foreach ($name in @('bicep-module', 'bicep-module-preview')) {
            $selection = $script:workflows[$name].jobs.job_initialize_subscription_selection.steps[-1].with
            $selection.allowOverrides | Should -BeExactly $allow
            foreach ($entry in $overrides.GetEnumerator()) {
                $selection[$entry.Key] | Should -BeExactly $entry.Value
            }
        }
        $deployment = $script:workflows['bicep-module-deployment'].jobs.job_module_deploy_validation.steps[-1].with
        $deployment.allowOverrides | Should -BeExactly $allow
        foreach ($entry in $overrides.GetEnumerator()) {
            $deployment[$entry.Key] | Should -BeExactly $entry.Value
        }

        $runtimeSelections = @(
            $script:workflows['bicep-module-runtime'].jobs.'discover-examples'.steps[-1]
            $script:workflows['bicep-module-runtime-e2e'].jobs.'select-deployments'.steps[-1]
        )
        $runtimeDeployment = $script:workflows['bicep-module-runtime-deployment'].jobs.deploy.steps |
            Where-Object { $_['id'] -ceq 'context' }
        foreach ($step in $runtimeSelections) {
            $step.env.ALLOW_VALIDATION_OVERRIDES | Should -BeExactly $allow
            $step.env.ARM_CLIENT_ID_OVERRIDE | Should -BeExactly $overrides.armClientIdOverride
            $step.env.ARM_TENANT_ID_OVERRIDE | Should -BeExactly $overrides.armTenantIdOverride
            $step.env.ARM_SUBSCRIPTION_ID_OVERRIDE | Should -BeExactly $overrides.armSubscriptionIdOverride
            $step.run | Should -Match 'Resolve-AvmWorkflowValidationConfiguration'
            $step.run | Should -Match 'ModuleClientIds (?:= )?\$validation\.moduleClientIds'
            $step.run | Should -Match 'TenantId (?:= )?\$validation\.tenantId'
            $step.run | Should -Not -Match 'VALIDATE_(CLIENT_ID|TENANT_ID|SUBSCRIPTION_ID)_OVERRIDE'
        }
        $runtimeDeployment.env.ALLOW_VALIDATION_OVERRIDES | Should -BeExactly $allow
        $runtimeDeployment.env.ARM_CLIENT_ID_OVERRIDE | Should -BeExactly $overrides.armClientIdOverride
        $runtimeDeployment.env.ARM_TENANT_ID_OVERRIDE | Should -BeExactly $overrides.armTenantIdOverride
        $runtimeDeployment.env.ARM_SUBSCRIPTION_ID_OVERRIDE | Should -BeExactly $overrides.armSubscriptionIdOverride
        $runtimeDeployment.env.AVM_SECRETS_CONTEXT | Should -BeExactly '${{ secrets.AVM_SECRETS_CONTEXT }}'
        $runtimeDeployment.run | Should -Match 'Resolve-AvmWorkflowValidationConfiguration'
        $runtimeDeployment.run | Should -Match 'SecretContextJson \$env:AVM_SECRETS_CONTEXT'
    }

    It 'pins shared runtime override support to the caller-supplied reusable workflow commit' {
        $toolsSha = 'a' * 40
        $callerSha = 'b' * 40
        foreach ($name in @('bicep-module-runtime', 'bicep-module-runtime-e2e', 'bicep-module-runtime-deployment')) {
            $workflow = $script:workflows[$name]
            $workflow.on.workflow_call.inputs['tools-ref'].required | Should -BeTrue
            $workflow.on.workflow_call.inputs['tools-ref'].Contains('default') | Should -BeFalse
        }
        foreach ($entry in @(
                @{ Workflow = 'bicep-module-runtime'; Job = 'discover-examples' }
                @{ Workflow = 'bicep-module-runtime-e2e'; Job = 'select-deployments' }
                @{ Workflow = 'bicep-module-runtime-deployment'; Job = 'deploy' }
            )) {
            $step = $script:workflows[$entry.Workflow].jobs[$entry.Job].steps |
                Where-Object name -EQ 'Check out workflow support'
            $step.uses | Should -Match 'actions/checkout@[0-9a-f]{40}$'
            $step.with.repository | Should -BeExactly 'Azure/azure-verified-modules-tools'
            $step.with.ref | Should -BeExactly '${{ inputs.tools-ref }}'
            $resolvedRef = $step.with.ref.Replace('${{ inputs.tools-ref }}', $toolsSha)
            $resolvedRef | Should -BeExactly $toolsSha
            $resolvedRef | Should -Not -BeExactly $callerSha
            $step.with.'sparse-checkout' | Should -Match 'scripts/bicep-workflows'
            $step.with.'sparse-checkout' | Should -Match 'repository-management/shared'
            $validator = $script:workflows[$entry.Workflow].jobs[$entry.Job].steps |
                Where-Object name -EQ 'Validate tools revision'
            $validator.env.TOOLS_REF | Should -BeExactly '${{ inputs.tools-ref }}'
            $validator.run | Should -Match '\[0-9a-f\]\{40\}'
        }
        $prCheck = $script:entrypoints | Where-Object name -EQ 'Reusable: Bicep PR check'
        $prValidator = $prCheck.jobs.initialize.steps | Where-Object name -EQ 'Validate tools revision'
        $prValidator.env.TOOLS_REF | Should -BeExactly '${{ inputs.tools-ref }}'
        $prCheck.jobs.check.with['tools-ref'] | Should -BeExactly '${{ inputs.tools-ref }}'
    }

    It 'confines CI contexts to input validation and deployment and preserves cleanup order' {
        $steps = $script:actions['bicep-deployment'].runs.steps
        $ids = @($steps | Where-Object { $_['id'] } | ForEach-Object id)
        $ids | Should -Be @('auth', 'setup', 'login_oidc', 'context', 'deploy', 'renew_oidc', 'complete')
        foreach ($step in $steps) {
            if ($step.Contains('env') -and ($step.env['AVM_CI_SECRETS'] -or $step.env['AVM_CI_VARIABLES'])) {
                $step.id | Should -BeIn @('auth', 'deploy', 'hci-preflight', 'hci-consumer')
            }
            if ($step['id'] -in @('renew_oidc', 'complete') -or $step.name -eq 'Retry deleting leftover test resources (only if an earlier step failed)') {
                if ($step['id'] -ceq 'complete') { $step.if | Should -Match '!cancelled\(\)' }
                else { $step.if | Should -Match 'always\(\)' }
            }
        }
        $steps[-1].if | Should -Match 'always\(\)'
        $steps[-1].with.path | Should -Match 'avm-bicep-state'
        foreach ($phase in @('deploy', 'complete')) {
            $step = $steps | Where-Object { $_['id'] -eq $phase }
            $step.env.WORKFLOW_INPUT | Should -BeExactly '${{ inputs.workflowInput }}'
            $step.run | Should -Match 'RemoveDeployment = ConvertTo-AvmWorkflowBoolean \$workflowInput.removeDeployment'
        }
        ($steps | Where-Object { $_['id'] -eq 'login_oidc' }).with.'subscription-id' |
            Should -BeExactly ($steps | Where-Object { $_['id'] -eq 'renew_oidc' }).with.'subscription-id'
        ($steps | Where-Object name -EQ 'Retry deleting leftover test resources (only if an earlier step failed)').if | Should -Match "removeDeployment == 'true'"
    }

    It 'pins both login clients and every native phase to the same checked module identity' {
        $action = $script:actions['bicep-deployment']
        $action.inputs.moduleClientIds.required | Should -BeTrue
        $action.inputs.Contains('clientId') | Should -BeFalse
        $action.inputs.Contains('azureCredentials') | Should -BeFalse
        $action.inputs.Contains('avm-authoring-version') | Should -BeFalse
        $auth = $action.runs.steps | Where-Object { $_['id'] -eq 'auth' }
        $auth.env.Contains('AVM_AUTHORING_VERSION') | Should -BeFalse
        $auth.env.VALIDATE_MODULE_CLIENT_IDS | Should -BeExactly '${{ inputs.moduleClientIds }}'
        $auth.run | Should -Match 'ModuleClientIds = \$validation\.moduleClientIds'
        $auth.run | Should -Match 'Initialize-AvmWorkflow -Profile Matrix '
        $auth.run.IndexOf('Initialize-AvmWorkflow') | Should -BeLessThan $auth.run.IndexOf('Get-AvmWorkflowAuthentication')
        $logins = @($action.runs.steps | Where-Object { $_['uses'] -like 'azure/login@*' })
        $logins.Count | Should -Be 2
        foreach ($login in $logins) {
            $login.with.'client-id' | Should -BeExactly '${{ steps.auth.outputs.clientId }}'
            $login.with.'tenant-id' | Should -BeExactly '${{ steps.auth.outputs.tenantId }}'
            $login.with.'subscription-id' | Should -BeExactly '${{ steps.auth.outputs.subscriptionId }}'
            $login.with.'enable-AzPSSession' | Should -BeTrue
            $login.with.Contains('creds') | Should -BeFalse
        }

        foreach ($step in $action.runs.steps | Where-Object {
                $_['id'] -in @('deploy', 'complete') -or $_.name -eq 'Retry deleting leftover test resources (only if an earlier step failed)'
            }) {
            $step.env.ARM_CLIENT_ID | Should -BeExactly '${{ steps.auth.outputs.clientId }}'
            $step.env.ARM_TENANT_ID | Should -BeExactly '${{ steps.context.outputs.tenantId }}'
            $step.env.ARM_SUBSCRIPTION_ID | Should -BeExactly '${{ steps.auth.outputs.subscriptionId }}'
            $step.run | Should -Match 'ClientId[ =]+\$env:ARM_CLIENT_ID'
        }
        foreach ($path in @(
                '.github/actions/bicep-deployment/action.yml',
                '.github/workflows/bicep-module-deployment.yml',
                'scripts/bicep-workflows/Deployment.ps1'
            )) {
            (Get-Content -LiteralPath (Join-Path $script:root $path) -Raw) |
                Should -Not -Match 'VALIDATE_CLIENT_ID|AZURE_CREDENTIALS|oidc-exceptions|useSecret'
        }
    }

    It 'keeps prerequisite discovery native and package qualification ahead of Azure login' {
        $action = $script:actions['bicep-deployment']
        $steps = @($action.runs.steps)
        $setup = $steps | Where-Object { $_['id'] -eq 'setup' }
        $login = $steps | Where-Object { $_['id'] -eq 'login_oidc' }
        [array]::IndexOf($steps, $setup) | Should -BeLessThan ([array]::IndexOf($steps, $login))
        $setup.run | Should -Match 'Initialize-AvmWorkflow.*-Profile Deployment'
        $setup.env.MODULE_PATH | Should -BeExactly '${{ steps.auth.outputs.modulePath }}'
        $setup.run | Should -Match 'Initialize-AvmWorkflow .* -Path \$modulePath '
        $setup.Contains('continue-on-error') | Should -BeFalse
        $login.Contains('if') | Should -BeFalse
        $action.inputs.modulePath.description | Should -Match '\.required-features\.json'
        $action.inputs.modulePath.description | Should -Match '\.required-resource-providers\.json'
        $action.inputs.modulePath.description | Should -Match 'exact.*path'
        ($steps | ConvertTo-Json -Depth 20) | Should -Not -Match 'Register-.*(Feature|Provider)|required-resource-providers'
    }

    It 'uses the authenticated owning module for exact native prerequisites and completion' {
        $steps = $script:actions['bicep-deployment'].runs.steps
        foreach ($step in $steps | Where-Object { $_['id'] -in @('deploy', 'complete') }) {
            $step.env.MODULE_PATH | Should -BeExactly '${{ steps.auth.outputs.modulePath }}'
            $step.run | Should -Match 'ModulePath = \$env:MODULE_PATH'
        }
        $deploy = $steps | Where-Object { $_['id'] -eq 'deploy' }
        $deploy.env.SELECTED_EXAMPLE | Should -BeExactly '${{ steps.auth.outputs.example }}'
        $deploy.env.Contains('TEST_CASE') | Should -BeFalse
        $deploy.run | Should -Match 'Example = \$env:SELECTED_EXAMPLE'
        $deploy.run | Should -Not -Match 'Example = \$case.path'
        ($steps | Where-Object { $_['id'] -eq 'auth' }).env.MODULE_PATH | Should -BeExactly '${{ inputs.modulePath }}'
    }

    It 'selects completion for deploy <Deploy>, renewal <Renew> and cancellation <Cancelled>' -ForEach @(
        @{ Deploy = 'success'; Renew = 'success'; Cancelled = $false; Expected = $true }
        @{ Deploy = 'failure'; Renew = 'success'; Cancelled = $false; Expected = $true }
        @{ Deploy = 'skipped'; Renew = 'success'; Cancelled = $false; Expected = $false }
        @{ Deploy = 'cancelled'; Renew = 'success'; Cancelled = $false; Expected = $false }
        @{ Deploy = 'success'; Renew = 'failure'; Cancelled = $false; Expected = $false }
        @{ Deploy = 'failure'; Renew = 'failure'; Cancelled = $false; Expected = $false }
        @{ Deploy = 'failure'; Renew = 'skipped'; Cancelled = $false; Expected = $false }
        @{ Deploy = 'failure'; Renew = 'cancelled'; Cancelled = $false; Expected = $false }
        @{ Deploy = 'success'; Renew = 'success'; Cancelled = $true; Expected = $false }
        @{ Deploy = 'failure'; Renew = 'success'; Cancelled = $true; Expected = $false }
    ) {
        $steps = $script:actions['bicep-deployment'].runs.steps
        $complete = $steps | Where-Object { $_['id'] -eq 'complete' }
        $condition = $complete.if.Replace('${{', '').Replace('}}', '').
            Replace('cancelled()', '$Cancelled').Replace('success()', '$Succeeded').Replace('failure()', '$Failed').
            Replace('steps.deploy.outcome', '$Deploy').Replace('steps.renew_oidc.outcome', '$Renew').
            Replace('&&', '-and').Replace('||', '-or').Replace('==', '-eq').Replace('!', '-not ')
        $Succeeded = $Deploy -eq 'success' -and $Renew -eq 'success'
        $Failed = -not $Succeeded
        & ([scriptblock]::Create($condition)) | Should -Be $Expected
        ($steps | Where-Object { $_['id'] -eq 'deploy' }).Contains('continue-on-error') | Should -BeFalse
        $complete.Contains('continue-on-error') | Should -BeFalse
    }

    It 'executes renewal and recovery guards for <Scenario>' -ForEach @(
        @{ Scenario = 'success'; Deploy = 'success'; Renew = 'success'; Complete = 'success'; Remove = 'true'; Cancelled = $false; Expected = @($true, $true, $false) }
        @{ Scenario = 'successful retained deployment'; Deploy = 'success'; Renew = 'success'; Complete = 'success'; Remove = 'false'; Cancelled = $false; Expected = @($true, $true, $false) }
        @{ Scenario = 'failed deployment'; Deploy = 'failure'; Renew = 'success'; Complete = 'failure'; Remove = 'true'; Cancelled = $false; Expected = @($true, $true, $true) }
        @{ Scenario = 'failed retained deployment'; Deploy = 'failure'; Renew = 'success'; Complete = 'failure'; Remove = 'false'; Cancelled = $false; Expected = @($true, $true, $false) }
        @{ Scenario = 'skipped deployment'; Deploy = 'skipped'; Renew = 'skipped'; Complete = 'skipped'; Remove = 'true'; Cancelled = $false; Expected = @($false, $false, $false) }
        @{ Scenario = 'failed renewal'; Deploy = 'failure'; Renew = 'failure'; Complete = 'skipped'; Remove = 'true'; Cancelled = $false; Expected = @($true, $false, $false) }
        @{ Scenario = 'failed completion'; Deploy = 'success'; Renew = 'success'; Complete = 'failure'; Remove = 'true'; Cancelled = $false; Expected = @($true, $true, $true) }
        @{ Scenario = 'failed retained completion'; Deploy = 'success'; Renew = 'success'; Complete = 'failure'; Remove = 'false'; Cancelled = $false; Expected = @($true, $true, $false) }
        @{ Scenario = 'cancelled deployment'; Deploy = 'cancelled'; Renew = 'success'; Complete = 'skipped'; Remove = 'true'; Cancelled = $true; Expected = @($true, $false, $true) }
        @{ Scenario = 'cancellation after deployment'; Deploy = 'success'; Renew = 'success'; Complete = 'skipped'; Remove = 'true'; Cancelled = $true; Expected = @($true, $false, $true) }
    ) {
        foreach ($steps in $script:actions['bicep-deployment'].runs.steps, $script:workflows['bicep-module-runtime-deployment'].jobs.deploy.steps) {
            $selected = @(
                $steps | Where-Object { $_['id'] -eq 'renew_oidc' }
                $steps | Where-Object { $_['id'] -eq 'complete' -or $_['name'] -eq 'Run post-deployment tests, then clean up if enabled' }
                $steps | Where-Object name -EQ 'Retry deleting leftover test resources (only if an earlier step failed)'
            )
            $priorOutcomes = [Collections.Generic.List[string]]::new()
            $priorOutcomes.Add($Deploy)
            for ($index = 0; $index -lt $selected.Count; $index++) {
                $Succeeded = -not $Cancelled -and -not $priorOutcomes.Contains('failure')
                $Failed = -not $Cancelled -and $priorOutcomes.Contains('failure')
                $condition = $selected[$index].if.Replace('${{', '').Replace('}}', '').
                    Replace('always()', '$true').
                    Replace('cancelled()', '$Cancelled').Replace('success()', '$Succeeded').Replace('failure()', '$Failed').
                    Replace('steps.deploy.outcome', '$Deploy').Replace('steps.renew_oidc.outcome', '$Renew').
                    Replace('fromJSON(inputs.workflowInput).removeDeployment', '$Remove').
                    Replace('!=', '-ne').Replace('&&', '-and').Replace('||', '-or').Replace('==', '-eq').Replace('!', '-not ')
                & ([scriptblock]::Create($condition)) | Should -Be $Expected[$index]
                $selected[$index].Contains('continue-on-error') | Should -BeFalse
                if ($index -eq 0) { $priorOutcomes.Add($Renew) }
                if ($index -eq 1) { $priorOutcomes.Add($Complete) }
            }
        }
    }

    It 'requires mapping selection only for requested Azure tests, never static, preview or tag-only work' {
        foreach ($name in @('bicep-module', 'bicep-module-preview')) {
            $jobs = $script:workflows[$name].jobs
            $jobs.job_initialize_subscription_selection.if |
                Should -Match "deploymentValidation == 'true'"
            $jobs.job_module_deploy_validation.if |
                Should -Match "deploymentValidation == 'true'"
            $jobs.job_module_deploy_validation.if |
                Should -Match "inputs.moduleTestFilePaths != '\[\]'"
            foreach ($jobName in @('job_module_static_validation', 'job_psrule_must', 'job_psrule_opt', 'job_preview_module', 'job_publish_module')) {
                if (-not $jobs.Contains($jobName)) { continue }
                $job = $jobs[$jobName] | ConvertTo-Json -Depth 30
                $job | Should -Not -Match 'VALIDATE_MODULE_CLIENT_IDS|moduleClientIds|azure/login@|id-token'
            }
        }
        foreach ($name in @('bicep-module-static')) {
            $script:workflows.ContainsKey($name) | Should -BeTrue
            ($script:workflows[$name] | ConvertTo-Json -Depth 30) |
                Should -Not -Match 'VALIDATE_MODULE_CLIENT_IDS|moduleClientIds|azure/login@|id-token'
        }
    }

    It 'skips protected generic selection for <Scenario>' -ForEach @(
        @{ Scenario = 'empty tests'; Files = '[]'; Enabled = 'true'; Expected = $false }
        @{ Scenario = 'missing tests'; Files = ''; Enabled = 'true'; Expected = $false }
        @{ Scenario = 'disabled deployment'; Files = '[{"path":"tests/e2e/defaults/main.test.bicep","e2eIgnore":false}]'; Enabled = 'false'; Expected = $false }
        @{ Scenario = 'active tests'; Files = '[{"path":"tests/e2e/defaults/main.test.bicep","e2eIgnore":false}]'; Enabled = 'true'; Expected = $true }
        @{ Scenario = 'ignored test records'; Files = '[{"path":"tests/e2e/defaults/main.test.bicep","e2eIgnore":true}]'; Enabled = 'true'; Expected = $true }
    ) {
        foreach ($name in @('bicep-module-preview')) {
            $expression = $script:workflows[$name].jobs.job_initialize_subscription_selection.if.
                Replace('fromJSON(inputs.workflowInput).deploymentValidation', '$Enabled').
                Replace('inputs.moduleTestFilePaths', '$Files').
                Replace('!=', '-cne').Replace('==', '-ceq').Replace('&&', '-and')
            & ([scriptblock]::Create($expression)) | Should -Be $Expected
        }
    }

    It 'preserves deployment defaults when a custom location is supplied: <Provided>' -ForEach @(
        @{ Provided = $false }
        @{ Provided = $true }
    ) {
        $deploy = $script:actions['bicep-deployment'].runs.steps | Where-Object { $_['id'] -eq 'deploy' }
        $tokens = $null
        $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseInput($deploy.run, [ref]$tokens, [ref]$errors)
        $assignment = @($ast.EndBlock.Statements | Where-Object {
                $_ -is [Management.Automation.Language.AssignmentStatementAst] -and
                $_.Left -is [Management.Automation.Language.VariableExpressionAst] -and
                $_.Left.VariablePath.UserPath -eq 'parameters'
            })
        $assignment.Count | Should -Be 1
        $workflowInput = @{ removeDeployment = 'true' }
        if ($Provided) { $workflowInput.customLocation = 'northeurope' }
        $savedTemp = [Environment]::GetEnvironmentVariable('RUNNER_TEMP')
        $savedExample = [Environment]::GetEnvironmentVariable('SELECTED_EXAMPLE')
        try {
            $env:RUNNER_TEMP = $TestDrive
            $env:SELECTED_EXAMPLE = 'tests/e2e/defaults/main.test.bicep'
            $parameters = & ([scriptblock]::Create($assignment[0].Extent.Text + "`n" + '$parameters'))
            $parameters.RemoveDeployment | Should -BeTrue
            $parameters.Example | Should -BeExactly $env:SELECTED_EXAMPLE
            if ($Provided) { $parameters.CustomLocation | Should -BeExactly 'northeurope' }
            else { $parameters.CustomLocation | Should -BeNullOrEmpty }
        }
        finally {
            [Environment]::SetEnvironmentVariable('RUNNER_TEMP', $(if ($null -eq $savedTemp) { [NullString]::Value } else { $savedTemp }))
            [Environment]::SetEnvironmentVariable('SELECTED_EXAMPLE', $(if ($null -eq $savedExample) { [NullString]::Value } else { $savedExample }))
        }
    }
}

Describe 'Bicep release-tag safety contracts' {
    It 'serializes every release variant and limits writes to actual publishing jobs' {
        foreach ($name in @('bicep-module', 'bicep-module-preview')) {
            $jobName = if ($name -eq 'bicep-module-preview') { 'job_preview_module' } else { 'job_publish_module' }
            $job = $script:workflows[$name].jobs[$jobName]
            $job.concurrency.group | Should -BeExactly 'avm-publish-${{ inputs.modulePath }}'
            $job.concurrency.queue | Should -Be 'max'
            $job.if | Should -Match "github.repository == 'Azure/bicep-registry-modules'"
            $job.if | Should -Match "github.ref == 'refs/heads/main'"
            $job.permissions.Contains('id-token') | Should -BeFalse
            $job.permissions.contents | Should -Be $(if ($name -eq 'bicep-module-preview') { 'read' } else { 'write' })
        }
    }

    It 'passes pending-release semantics through the tag-only publication path' {
        $release = $script:entrypoints | Where-Object name -EQ 'Reusable: Bicep release'
        $release.jobs.release.permissions.contents | Should -BeExactly 'write'
        $release.jobs.release.with.pendingRelease | Should -BeTrue
        $release.jobs.release.with.requireChangelog | Should -BeTrue
        $release.jobs.release.with.baseCommit | Should -BeExactly '${{ needs.initialize.outputs.baseCommit }}'
        $runtime = $script:workflows['bicep-module-runtime-release']
        $runtime.on.workflow_call.inputs.pendingRelease.default | Should -BeFalse
        $runtime.on.workflow_call.inputs.requireChangelog.default | Should -BeFalse
        $tagging = $runtime.jobs.release.steps | Where-Object { $_.name -eq 'Create module release tags' }
        $tagging.env.PENDING_RELEASE | Should -BeExactly '${{ inputs.pendingRelease }}'
        $tagging.env.REQUIRE_CHANGELOG | Should -BeExactly '${{ inputs.requireChangelog }}'
        $tagging.env.BASE_COMMIT | Should -BeExactly '${{ inputs.baseCommit }}'
        $tagging.run | Should -Match 'Set-AvmBicepReleaseTags'
    }

    It 'groups tag creation under each module with planned tags and no approval job' {
        $release = $script:entrypoints | Where-Object name -EQ 'Reusable: Bicep release'
        $rootJob = $release.jobs.release
        $runtime = $script:workflows['bicep-module-runtime-release']

        $release.on.workflow_call.inputs.initializeOnly.default | Should -BeFalse
        @($release.on.workflow_call.outputs.Keys | Sort-Object) |
            Should -Be @('authoringArtifact', 'baseCommit', 'hasModules', 'moduleMatrix', 'targetCommit')
        $release.on.workflow_call.outputs.moduleMatrix.value | Should -BeExactly '${{ jobs.initialize.outputs.moduleMatrix }}'
        $release.on.workflow_call.outputs.authoringArtifact.value | Should -BeExactly '${{ jobs.bootstrap.outputs.artifact }}'
        $rootJob.name | Should -BeExactly '${{ matrix.modulePath }}'
        $rootJob.strategy.matrix | Should -BeExactly '${{ fromJSON(needs.initialize.outputs.moduleMatrix) }}'
        $rootJob.uses | Should -BeExactly './.github/workflows/bicep-module-runtime-release.yml'
        $rootJob.if | Should -Match '!inputs.initializeOnly'
        $rootJob.with.modulePath | Should -BeExactly '${{ matrix.modulePath }}'
        $rootJob.with.plannedTags | Should -BeExactly '${{ matrix.plannedTags }}'
        $rootJob.with.releaseTagLabel | Should -BeExactly '${{ matrix.releaseTagLabel }}'
        $rootJob.with.Contains('requirePublishApproval') | Should -BeFalse

        $selector = $release.jobs.initialize.steps | Where-Object { $_.name -eq 'Initialize release' }
        $selector.run | Should -Match 'Set-AvmBicepReleaseTags'
        $selector.run | Should -Match '\-WhatIf'
        $selector.run | Should -Match 'GITHUB_STEP_SUMMARY'

        @($runtime.jobs.Keys | Sort-Object) | Should -Be @('release')
        $runtime.jobs.release.name | Should -BeExactly 'Create ${{ inputs.modulePath }}: ${{ inputs.releaseTagLabel }}'
        $runtime.jobs.release.environment | Should -BeExactly 'publish-approval'
        $runtime.jobs.release.Contains('needs') | Should -BeFalse
        $runtime.jobs.release.Contains('strategy') | Should -BeFalse
        $tagging = $runtime.jobs.release.steps | Where-Object { $_.name -eq 'Create module release tags' }
        $tagging.env.EXPECTED_RELEASE_TAGS | Should -BeExactly '${{ inputs.plannedTags }}'
        $tagging.run | Should -Match 'planned release tags changed after selection'
        $tagging.run.IndexOf('Set-AvmBicepReleaseTags @parameters -WhatIf') |
            Should -BeLessThan $tagging.run.IndexOf('$tags = @(Set-AvmBicepReleaseTags')

        $module = 'avm/res/mock/widget'
        $tags = "$module/child/1.2.5, $module/1.2.3"
        $releaseName = $runtime.jobs.release.name.Replace('${{ inputs.modulePath }}', $module).
            Replace('${{ inputs.releaseTagLabel }}', $tags)
        $releaseName | Should -BeExactly "Create ${module}: $tags"
    }

    It 'runs the backlog audit on its own read-only daily schedule' {
        $audit = ConvertFrom-Yaml (Get-Content -LiteralPath (Join-Path $script:root '.github' 'workflows' 'bicep-release-audit.yml') -Raw)
        $audit.on.schedule[0].cron | Should -BeExactly '47 5 * * *'
        $audit.permissions.contents | Should -BeExactly 'read'
        $audit.permissions.Count | Should -Be 1
        $text = $audit | ConvertTo-Json -Depth 30
        $text | Should -Not -Match 'id-token|contents.*write|GITHUB_TOKEN|Set-AvmBicepReleaseTags'
        $audit.jobs.audit.steps[-1].run | Should -Match 'Invoke-AvmBicepReleaseAudit'
    }

    It 'preserves preview-only push behavior' {
        $preview = $script:workflows['bicep-module-preview'].jobs.job_preview_module
        $preview.if | Should -Match "github.event_name == 'push'"
        $preview.if | Should -Match 'includeAllVersionedModules'
        $preview.steps[-1].with.preview | Should -Be 'true'
    }
}
