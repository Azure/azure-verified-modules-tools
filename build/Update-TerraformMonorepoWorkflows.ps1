#Requires -Version 7.4

[CmdletBinding(SupportsShouldProcess)]
param([switch] $Check)

$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot '..' '.github' 'workflows'
$source = (Get-Content -LiteralPath (Join-Path $root 'terraform-module.yml') -Raw).Replace("`r`n", "`n")

function Get-WorkflowSection([string] $Text, [string] $Pattern) {
    $result = [regex]::Match($Text, $Pattern)
    if (-not $result.Success) {
        throw [InvalidOperationException]::new("Standalone Terraform workflow is missing the expected section: $Pattern")
    }
    $result.Value.TrimEnd()
}

function Get-WorkflowJob([string] $Id) {
    Get-WorkflowSection $source "(?ms)^  ${Id}:\n.*?(?=^  [\w-]+:\n|\z)"
}

function ConvertTo-MonorepoJob([string] $Text) {
    $Text.Replace('needs.bootstrap.outputs.artifact', 'inputs.authoringArtifact').
        Replace("inputs.modulePath || '.'", 'inputs.modulePath').
        Replace('inputs.approvedModuleSha || github.sha', 'github.sha').
        Replace('vars.TEST_SUBSCRIPTION_IDS || secrets.TEST_SUBSCRIPTION_IDS', 'vars.TEST_SUBSCRIPTION_IDS') `
        -creplace "github\.repository == 'Azure/avm' && inputs\.environmentName \|\| '[a-z-]+'", 'inputs.environmentName' `
        -creplace '(?m)^          FALLBACK_SUBSCRIPTION_ID_(?:SECRET|VAR):[^\n]*\n', ''
}

function Set-WorkflowJobIf([string] $Job, [string] $Condition) {
    [regex]::Replace($Job, '(?m)^    if: [^\n]+\n(?:      [^\n]*\n)*', "    if: $Condition`n")
}

function New-WorkflowText([string] $Name, [string] $Inputs, [string[]] $Jobs) {
    @(
        '# Generated from terraform-module.yml by ./build.ps1 workflow-generate.'
        "name: 'Reusable: $Name'"
        ''
        'on:'
        '  workflow_call:'
        '    inputs:'
        $Inputs
        ''
        (Get-WorkflowSection $source '(?ms)^permissions:\n.*?(?=^jobs:)')
        ''
        'jobs:'
        ($Jobs -join "`n`n")
        ''
    ) -join "`n"
}

function New-WorkflowInput([string] $Name, [string] $Type = 'string') {
    "      ${Name}:`n        required: true`n        type: $Type"
}

$credentialed = Get-WorkflowSection (Get-WorkflowJob 'subscriptions') '(?m)(?<=^    if: ).+$'
$fork = Get-WorkflowSection (Get-WorkflowJob 'pr-check-fork') '(?m)(?<=^    if: ).+$'
$moduleInputs = @(foreach ($name in @('moduleId', 'modulePath', 'moduleType', 'approvedModuleSha', 'toolsRef', 'environmentName', 'authoringArtifact')) {
        New-WorkflowInput $name
    }) -join "`n"

$validate = ConvertTo-MonorepoJob (Get-WorkflowJob 'validate-inputs')
$validate = $validate.Replace("        if: github.repository == 'Azure/avm'`n", '').
    Replace('          ref: ${{ inputs.toolsRef }}', '          ref: ${{ job.workflow_sha }}').
    Replace('          repository: Azure/azure-verified-modules-tools', '          repository: ${{ job.workflow_repository }}').
    Replace('          CREDENTIALS_ALLOWED:', @'
          AUTHORING_ARTIFACT: ${{ inputs.authoringArtifact }}
          WORKFLOW_SHA: ${{ job.workflow_sha }}
          EVENT_ALLOWED: ${{ github.event_name == 'workflow_dispatch' || (github.event_name == 'pull_request' && (github.event.pull_request.head.repo.fork == true || github.event.pull_request.head.repo.fork == false)) }}
          CREDENTIALS_ALLOWED:
'@).
    Replace('$env:TOOLS_REF -cnotmatch', '$env:TOOLS_REF -cne $env:WORKFLOW_SHA -or $env:TOOLS_REF -cnotmatch').
    Replace("'Terraform monorepo PR check'", "'Report check status'")
$standaloneValidation = Get-WorkflowSection $validate '(?m)^          if \(\$env:GITHUB_REPOSITORY -cne .*?\{\n(?:^ {14,}.*\n)*^          \}'
$validate = $validate.Replace($standaloneValidation, @'
          if ($env:GITHUB_REPOSITORY -cne 'Azure/avm' -or $env:EVENT_ALLOWED -cne 'true') {
              throw 'Terraform monorepo checks support only Azure/avm pull requests and workflow dispatch.'
          }
          if ($env:AUTHORING_ARTIFACT -cnotmatch '^avm-authoring-[0-9a-f]{32}$') {
              throw 'Azure/avm checks require the initializer authoring artifact.'
          }
'@)
$validate = $validate.Replace('    steps:', @'
    outputs:
      clientId: ${{ steps.identity.outputs.clientId }}
      tenantId: ${{ steps.identity.outputs.tenantId }}
    steps:
'@).
    Replace('      - name: Validate trusted module identity', @'
      - name: Validate trusted module identity
        id: identity
'@).
    Replace('          ENVIRONMENT_NAME:', @'
          MODULE_CLIENT_IDS: ${{ vars.TEST_CLIENT_IDS }}
          TENANT_ID: ${{ vars.ARM_TENANT_ID }}
          ENVIRONMENT_NAME:
'@.TrimEnd()).
    Replace('"tf-$($metadata.ModuleId)"', "'avm-validation'") + "`n" + @'
          $identity = & $authoring {
              param($ModuleClientIds, $ModulePath, $TenantId)
              $mapping = Get-AvmWorkflowModuleIdentityMap -ModuleClientIds $ModuleClientIds -Terraform
              Get-AvmWorkflowModuleIdentityFromMap -Mapping $mapping -ModulePath $ModulePath -TenantId $TenantId
          } $env:MODULE_CLIENT_IDS $metadata.ModulePath $env:TENANT_ID
          "clientId=$($identity.ClientId)`ntenantId=$($identity.TenantId)" |
              Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8
'@

function Set-MonorepoTestIdentity([string] $Job, [string] $Identity) {
    $Job.Replace('          VARS_CONTEXT: ${{ toJson(vars) }}', @"
          VARS_CONTEXT: `${{ toJson(vars) }}
          MODULE_CLIENT_ID: `${{ $Identity.clientId }}
          MODULE_TENANT_ID: `${{ $Identity.tenantId }}
"@).
        Replace("          `$combined['TEST_SUBSCRIPTION_IDS'] = `$env:SUBSCRIPTION_IDS", @'
          foreach ($name in 'TEST_CLIENT_IDS', 'ARM_CLIENT_ID_OVERRIDE', 'ARM_TENANT_ID_OVERRIDE',
              'TF_VAR_ARM_CLIENT_ID_OVERRIDE', 'TF_VAR_ARM_TENANT_ID_OVERRIDE') {
              $combined.Remove($name)
          }
          $combined['ARM_CLIENT_ID'] = $env:MODULE_CLIENT_ID
          $combined['ARM_TENANT_ID'] = $env:MODULE_TENANT_ID
          $combined['TEST_SUBSCRIPTION_IDS'] = $env:SUBSCRIPTION_IDS
'@)
}

$unit = (ConvertTo-MonorepoJob (Get-WorkflowJob 'unit-test')).Replace('needs: bootstrap', 'needs: validate-inputs')
$staticFork = (ConvertTo-MonorepoJob (Get-WorkflowJob 'pr-check-fork')).Replace('needs: bootstrap', 'needs: validate-inputs') + "`n`n" + @'
      - name: Require trusted branch checks
        shell: pwsh
        run: |
          $message = 'Fork checks cannot run authenticated validation. Move the change to a branch in Azure/avm.'
          $message | Out-File -FilePath $env:GITHUB_STEP_SUMMARY -Append -Encoding utf8
          throw [InvalidOperationException]::new($message)
'@
$static = Set-MonorepoTestIdentity (ConvertTo-MonorepoJob (Get-WorkflowJob 'pr-check')) 'needs.validate-inputs.outputs'
$static = $static.Replace('[bootstrap, subscriptions]', '[validate-inputs, subscriptions]')
$integration = Set-MonorepoTestIdentity (ConvertTo-MonorepoJob (Get-WorkflowJob 'integration-test')) 'needs.validate-inputs.outputs'
$integration = $integration.Replace('[bootstrap, subscriptions]', '[validate-inputs, subscriptions]')
$discover = ConvertTo-MonorepoJob ((Get-WorkflowJob 'discover-examples') -creplace '(?m)^    if: .+\n', '')
$discover = $discover.Replace('needs: bootstrap', 'needs: validate-inputs')

$select = ConvertTo-MonorepoJob (Get-WorkflowJob 'select-e2e-tests')
$select = Set-WorkflowJobIf $select @'
>-
      needs.discover-examples.outputs.requiredExamples != '[]' ||
      needs.discover-examples.outputs.runRequired == 'true' ||
      needs.discover-examples.outputs.runOptional == 'true'
'@
$select = $select.Replace('      - name: Select E2E subscriptions', @'
      - name: Require E2E authorization
        shell: pwsh
        env:
          RUN_REQUIRED: ${{ needs.discover-examples.outputs.runRequired }}
        run: |
          if ($env:RUN_REQUIRED -cne 'true') {
              $message = 'Required E2E examples must run. Add the "PR: Run Required E2E Tests" or "PR: Run All E2E Tests" label and rerun the checks.'
              $message | Out-File -FilePath $env:GITHUB_STEP_SUMMARY -Append -Encoding utf8
              throw [InvalidOperationException]::new($message)
          }

      - name: Select E2E subscriptions
'@)

$e2e = Get-WorkflowJob 'e2e-test'
$strategy = Get-WorkflowSection $e2e '(?ms)^    strategy:\n.*?(?=^    steps:)'
$matrix = @'
  e2e-test:
    name: "Run ${{ matrix.testCase.IsRequired && 'Required' || 'Optional' }} E2E test: ${{ matrix.testCase.Name }}"
    needs: [subscriptions, select-e2e-tests]
    if: >-
      !failure() && !cancelled() &&
      needs.subscriptions.result == 'success' &&
      needs.select-e2e-tests.result == 'success' &&
      needs.select-e2e-tests.outputs.deploymentMatrix != '[]'
    permissions:
      contents: read
      id-token: write
'@ + "`n" + $strategy + "`n" + @'
    uses: ./.github/workflows/terraform-monorepo-e2e.yml
    secrets: inherit
    with:
      moduleId: ${{ inputs.moduleId }}
      modulePath: ${{ inputs.modulePath }}
      moduleType: ${{ inputs.moduleType }}
      toolsRef: ${{ inputs.toolsRef }}
      approvedModuleSha: ${{ inputs.approvedModuleSha }}
      environmentName: ${{ inputs.environmentName }}
      authoringArtifact: ${{ inputs.authoringArtifact }}
      subscriptionOrder: ${{ needs.subscriptions.outputs.subscriptionOrder }}
      subscriptionIndex: ${{ matrix.testCase.SubscriptionIndex }}
      subscriptionName: ${{ matrix.testCase.SubscriptionName }}
      exampleName: ${{ matrix.testCase.Name }}
      requiredExample: ${{ matrix.testCase.IsRequired }}
'@

$child = Set-WorkflowJobIf (ConvertTo-MonorepoJob $e2e) "github.repository == 'Azure/avm' && ($credentialed)"
$child = $child.Replace("    needs: [bootstrap, subscriptions, discover-examples, select-e2e-tests]`n", '').
    Replace("$strategy`n", '').
    Replace('matrix.testCase.IsRequired', 'inputs.requiredExample').
    Replace('matrix.testCase.SubscriptionIndex', 'inputs.subscriptionIndex').
    Replace('matrix.testCase.SubscriptionName', 'inputs.subscriptionName').
    Replace('matrix.testCase.Name', 'inputs.exampleName').
    Replace('needs.subscriptions.outputs.subscriptionOrder', 'inputs.subscriptionOrder').
    Replace('          MATRIX_JOB_INDEX: ${{ strategy.job-index }}', @'
          MATRIX_JOB_INDEX: ${{ inputs.subscriptionIndex }}
          MODULE_PATH: ${{ inputs.modulePath }}
'@).
    Replace('$env:JOB_NAME, $env:MATRIX_JOB_INDEX, $env:E2E_EXAMPLE', '$env:JOB_NAME, $env:MODULE_PATH, $env:MATRIX_JOB_INDEX, $env:E2E_EXAMPLE')
# The child also has a credential identity when called directly.
$checkout = Get-WorkflowSection $child '(?ms)^    steps:\n.*?(?=^      - name: Configure AVM tool cache)'
$validationSteps = Get-WorkflowSection $validate '(?ms)^    steps:\n.*\z'
$child = $child.Replace($checkout, $validationSteps)
$subscriptions = ConvertTo-MonorepoJob (Get-WorkflowJob 'subscriptions')
$optionalFallback = Get-WorkflowSection $subscriptions '(?ms)^          else \{\n              \$fallback = .*?(?=^          \}\n)'
$subscriptions = $subscriptions.Replace($optionalFallback, @'
          else {
              throw 'No test subscriptions configured. Set the TEST_SUBSCRIPTION_IDS repository variable (JSON array of { id, name }).'
'@)
$child = [regex]::Replace($child, '(?m)^        run: \*([\w-]+)$', {
        param($alias)
        $text = if ($alias.Groups[1].Value -ceq 'select-test-subscription') { "$subscriptions`n" } else { $source }
        (Get-WorkflowSection $text "(?ms)^        run: &$($alias.Groups[1].Value) \|\n(?:^ {10,}[^\n]*\n|^\n)*").
            Replace(" &$($alias.Groups[1].Value)", '')
    })
    $child = Set-MonorepoTestIdentity $child 'steps.identity.outputs'
$childInputs = @(
    $moduleInputs
    foreach ($name in @('subscriptionOrder', 'subscriptionName', 'exampleName')) {
        New-WorkflowInput $name
    }
    New-WorkflowInput 'subscriptionIndex' 'number'
    New-WorkflowInput 'requiredExample' 'boolean'
) -join "`n"

$generated = @{
    'terraform-monorepo-module.yml' = New-WorkflowText 'Terraform Monorepo Module' $moduleInputs @(
        $validate, $subscriptions, $unit, $staticFork,
        $static, $integration, $discover, $select, $matrix
    )
    'terraform-monorepo-e2e.yml' = New-WorkflowText 'Terraform Monorepo E2E' $childInputs @($child)
}
foreach ($name in $generated.Keys) {
    $path = Join-Path $root $name
    if ($Check) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or
            (Get-Content -LiteralPath $path -Raw).Replace("`r`n", "`n") -cne $generated[$name]) {
            throw [InvalidOperationException]::new("$name is missing or stale. Run ./build.ps1 workflow-generate.")
        }
    }
    elseif ($PSCmdlet.ShouldProcess($path, 'Generate workflow')) {
        [IO.File]::WriteAllText($path, $generated[$name])
    }
}
