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
        Replace("AVM_TEST_MODULE_PATH: '.'", 'AVM_TEST_MODULE_PATH: ${{ inputs.modulePath }}').
        Replace('vars.TEST_SUBSCRIPTION_IDS || secrets.TEST_SUBSCRIPTION_IDS', 'vars.TEST_SUBSCRIPTION_IDS') `
        -creplace '(?m)^        working-directory: \.$', '        working-directory: ${{ inputs.modulePath }}' `
        -creplace '(?m)^    environment: [a-z-]+$', '    environment: ${{ inputs.environmentName }}' `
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

$validate = @'
  validate-inputs:
    name: Validate module context
    runs-on: ubuntu-latest
    permissions:
      contents: read
    outputs:
      clientId: ${{ steps.identity.outputs.clientId }}
      tenantId: ${{ steps.identity.outputs.tenantId }}
    steps:
      - name: Checkout
        uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          ref: ${{ github.sha }}
          persist-credentials: false
      - name: Check out protected Tools configuration
        uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          repository: ${{ job.workflow_repository }}
          ref: ${{ job.workflow_sha }}
          path: .avm-tools
          persist-credentials: false
      - name: Validate trusted module identity
        id: identity
        shell: pwsh
        env:
          MODULE_ID: ${{ inputs.moduleId }}
          MODULE_PATH: ${{ inputs.modulePath }}
          MODULE_TYPE: ${{ inputs.moduleType }}
          APPROVED_MODULE_SHA: ${{ inputs.approvedModuleSha }}
          EVENT_TARGET_SHA: ${{ github.sha }}
          REPOSITORY_ID: ${{ github.repository_id }}
          TOOLS_REF: ${{ inputs.toolsRef }}
          MODULE_CLIENT_IDS: ${{ vars.TEST_CLIENT_IDS }}
          TENANT_ID: ${{ vars.ARM_TENANT_ID }}
          ENVIRONMENT_NAME: ${{ inputs.environmentName }}
          AUTHORING_ARTIFACT: ${{ inputs.authoringArtifact }}
          WORKFLOW_SHA: ${{ job.workflow_sha }}
          EVENT_ALLOWED: ${{ github.event_name == 'workflow_dispatch' || (github.event_name == 'pull_request' && (github.event.pull_request.head.repo.fork == true || github.event.pull_request.head.repo.fork == false)) }}
          CREDENTIALS_ALLOWED: ${{ github.event_name == 'workflow_dispatch' || (github.event_name == 'pull_request' && github.event.pull_request.head.repo.fork == false) }}
        run: |
          $ErrorActionPreference = 'Stop'
          $values = @($env:MODULE_ID, $env:MODULE_PATH, $env:MODULE_TYPE)
          if ($env:GITHUB_REPOSITORY -cne 'Azure/avm' -or $env:EVENT_ALLOWED -cne 'true') {
              throw 'Terraform monorepo checks support only Azure/avm pull requests and workflow dispatch.'
          }
          if ($env:AUTHORING_ARTIFACT -cnotmatch '^avm-authoring-[0-9a-f]{32}$') {
              throw 'Azure/avm checks require the initializer authoring artifact.'
          }
          if (@($values | Where-Object { [string]::IsNullOrWhiteSpace($_) }).Count -ne 0) {
              throw 'Azure/avm calls must provide moduleId, modulePath, and moduleType.'
          }
          if ($env:TOOLS_REF -cne $env:WORKFLOW_SHA -or $env:TOOLS_REF -cnotmatch '^[0-9a-f]{40}$' -or
              (& git -C (Join-Path $env:GITHUB_WORKSPACE '.avm-tools') rev-parse HEAD).Trim() -cne $env:TOOLS_REF) {
              throw 'Azure/avm credentialed checks require the exact protected Tools SHA.'
          }
          if ($env:APPROVED_MODULE_SHA -cnotmatch '^[0-9a-f]{40}$' -or
              $env:APPROVED_MODULE_SHA -cne $env:EVENT_TARGET_SHA -or
              (& git rev-parse HEAD).Trim() -cne $env:APPROVED_MODULE_SHA) {
              throw 'Azure/avm credentialed checks require the exact approved caller merge SHA.'
          }
          if ($env:MODULE_TYPE -cnotin @('res', 'ptn', 'utl') -or
              $env:MODULE_ID -cnotmatch "^avm-$($env:MODULE_TYPE)-[a-z0-9]+(?:-[a-z0-9]+)*$") {
              throw 'The module ID and type do not describe a valid AVM Terraform module.'
          }
          $pathPattern = if ($env:MODULE_TYPE -ceq 'res') {
              '^tf/res/[a-z0-9]+(?:-[a-z0-9]+)*/[a-z0-9]+(?:-[a-z0-9]+)*$'
          } else {
              "^tf/$($env:MODULE_TYPE)/[a-z0-9]+(?:-[a-z0-9]+)*$"
          }
          if ($env:MODULE_PATH -cnotmatch $pathPattern) {
              throw 'The module path does not match the selected AVM Terraform module type.'
          }
          $authoring = Import-Module (Join-Path $env:GITHUB_WORKSPACE '.avm-tools' 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') `
              -Force -ErrorAction Stop -PassThru
          $metadata = & $authoring {
              param($Path)
              Get-AvmTerraformMonorepoModule -Path $Path
          } (Join-Path $env:GITHUB_WORKSPACE $env:MODULE_PATH)
          if ($null -eq $metadata -or $metadata.ModuleId -cne $env:MODULE_ID -or
              $metadata.ModulePath -cne $env:MODULE_PATH -or $metadata.ModuleType -cne $env:MODULE_TYPE) {
              throw 'The workflow module identity does not match the approved module metadata.'
          }
          $protectedConfig = Get-Content -LiteralPath (Join-Path $env:GITHUB_WORKSPACE `
              '.avm-tools' 'repository-management' 'repository-config' 'config.json') -Raw |
              ConvertFrom-Json -AsHashtable
          $monorepo = $protectedConfig.terraformMonorepo
          if ($monorepo.repository -cne $env:GITHUB_REPOSITORY -or
              [string]$monorepo.repositoryId -cne $env:REPOSITORY_ID -or
              $monorepo.requiredCheck -cne 'Report check status') {
              throw 'Protected Tools configuration does not describe this monorepo and aggregate check.'
          }
          if ($env:CREDENTIALS_ALLOWED -cne 'true') { return }
          $identity = & $authoring {
              param($ModuleClientIds, $ModulePath, $TenantId)
              if ([string]::IsNullOrWhiteSpace($ModuleClientIds)) {
                  throw 'TEST_CLIENT_IDS is not published; sync Terraform monorepo identities and rerun.'
              }
              $mapping = Get-AvmWorkflowModuleIdentityMap -ModuleClientIds $ModuleClientIds -Terraform
              if (-not $mapping.Contains($ModulePath)) {
                  throw "TEST_CLIENT_IDS has no entry for '$ModulePath'; sync Terraform monorepo identities and rerun."
              }
              Get-AvmWorkflowModuleIdentityFromMap -Mapping $mapping -ModulePath $ModulePath -TenantId $TenantId
          } $env:MODULE_CLIENT_IDS $metadata.ModulePath $env:TENANT_ID
          if ($env:ENVIRONMENT_NAME -cne 'avm-validation') {
              throw 'Azure/avm credentialed checks require the avm-validation environment.'
          }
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
$discover = $discover.Replace('          IS_FORK: ${{ github.event.pull_request.head.repo.fork == true }}', @'
          IS_FORK: ${{ github.event.pull_request.head.repo.fork == true }}
          MODULE_TYPE: ${{ inputs.moduleType }}
'@)
$discover = $discover.Replace('needs: bootstrap', 'needs: validate-inputs')
$discover = $discover -creplace '(?m)^      runUpgrade: .+\n', '' `
    -creplace '(?ms)^      - name: Check for an upgrade test request\n.*?(?=^      - name: )', ''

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
function Expand-WorkflowAlias([string] $Job) {
    [regex]::Replace($Job, '(?m)^        run: \*([\w-]+)$', {
            param($alias)
            $text = if ($alias.Groups[1].Value -ceq 'select-test-subscription') { "$subscriptions`n" } else { $source }
            (Get-WorkflowSection $text "(?ms)^        run: &$($alias.Groups[1].Value) \|\n(?:^ {10,}[^\n]*\n|^\n)*").
                Replace(" &$($alias.Groups[1].Value)", '')
        })
}
$child = (Expand-WorkflowAlias $child).Replace(' &prepare-e2e-test-environment', '')
$child = Set-MonorepoTestIdentity $child 'steps.identity.outputs'

function ConvertTo-MonorepoUpgradeJob([string] $Id) {
    $job = (ConvertTo-MonorepoJob (Get-WorkflowJob $Id)).
        Replace('needs: [bootstrap, discover-examples]', 'needs: validate-inputs').
        Replace('needs: [bootstrap, subscriptions,', 'needs: [validate-inputs, subscriptions,').
        Replace('github.event.repository.name', 'inputs.moduleId')
    Set-MonorepoTestIdentity (Expand-WorkflowAlias $job) 'needs.validate-inputs.outputs'
}
$discoverUpgrade = (ConvertTo-MonorepoUpgradeJob 'discover-upgrade-tests') -creplace '(?m)^    if: .+\n', ''
$upgrade = ConvertTo-MonorepoUpgradeJob 'upgrade-test'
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
    'terraform-monorepo-upgrade.yml' = New-WorkflowText 'Terraform Monorepo Upgrade' $moduleInputs @(
        $validate, $subscriptions, $discoverUpgrade, $upgrade
    )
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
