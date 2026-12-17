function Invoke-AvmTestE2e {
    <#
    .SYNOPSIS
        Run Bicep or Terraform deployment tests with ordinary cleanup.

    .DESCRIPTION
        Bicep discovers tests/e2e/**/main.test.bicep and compiles temporary
        ARM templates without editing source. Existing Azure PowerShell and
        Azure CLI sign-ins must identify the same account, tenant, cloud and
        selected subscription. Azure CLI remains required for independent
        identity checks and deployment/resource discovery used by safe cleanup;
        deployments use Az.Resources. Required individual Az modules are
        resolved from verified pins on demand. Existing compatible installed
        modules remain usable, while offline and no-auto-install settings
        prevent implicit downloads. Missing Bicep target IDs use opted-in CI
        values first, then the authenticated Azure PowerShell context when no
        pool selects the subscription.
        Native ARM validation and deployment support resource-group,
        subscription, management-group and tenant scope, including nested
        and cross-scope module deployments. Select authorized test targets:
        resources created or updated by the test can be removed afterwards.

        Bicep registry modules read repository-root .required-features.json and
        .required-resource-providers.json maps using the exact module Path.
        Validate each whole map before dependency preparation or Azure calls.
        After compilation and identity verification, register features and
        propagate their providers, then register required provider namespaces,
        before token replacement, validation or deployment. Missing, empty or
        unrelated maps skip registration. WhatIf validates configuration without
        Azure access. Complete and cleanup never register prerequisites, and
        registrations are never undone. No additional caller input is needed.

        Packaged Resources/bicep/retry-policy.json selects bounded retries
        from complete structured failure evidence. InPlace reuses the exact
        deployment, template and parameters. Fresh generates a new external
        naming context and deployment identity, using another eligible region
        by default. Fixed caller inputs and names authored inside Bicep are
        not rewritten, so Fresh does not guarantee all resource names differ.
        No resources are deleted between attempts. Resource evidence is saved
        before another attempt can overwrite deployment-operation history.
        Status recovery shares one configured four-hour deadline across all
        attempts in a case; it never starts a read or accepts a terminal result
        at or after that deadline.

        Successful deployments run their case-local Pester assertions, then
        post.ps1, then native cleanup adapted from the registry workflow.
        Assertions and hooks run in the same PowerShell process to retain
        process-only sign-ins. Caller or workflow cancellation applies;
        no separate-process timeout or credential transfer is used. A failed
        assertion or hook still runs ordinary cleanup. An authored assertion
        suite must have passing tests and no failed, skipped, filtered,
        inconclusive or setup-failed tests. Absent suites are 'not-present'.

        Cleanup follows recorded Create deployment operations recursively,
        not Read references or a subscription-wide inventory. Resource-group
        cases use unique groups and verified ownership tags. All attempt IDs and
        required post-removal metadata are saved in an atomic local JSON file
        before submission or removal. The state contains no credentials,
        parameters or outputs, and survives temporary-template removal.
        Final cleanup covers every attempt, including failed attempts.
        Incomplete cleanup warns, reports pending IDs and allows later cases to run.
        The reaper is a fallback, not the normal cleanup mechanism.

        All runs the complete lifecycle. Deploy retains all attempts and state
        for a separate Complete call after caller-owned sign-in renewal.
        Complete requires matching direct case/module source, assertion files
        and post hook, plus a matching explicit, CI or context-derived
        subscription/tenant. It rereads outputs by exact deployment ID and
        never submits a deployment. The source check does not fingerprint
        every imported helper or dependency.
        Interrupted completion must use avm test cleanup rather than replaying
        authored scripts. Actions callers may upload state as an artifact;
        recovery requires that the upload finished before runner loss.

        KeepResources runs assertions but deliberately skips post.ps1 and
        cleanup for every attempt. This is an explicit debugging exception.
        The saved file can later be passed to avm test cleanup,
        which does not need the checkout and never runs assertions or hooks.

        Terraform runs init, apply, idempotency plan and destroy for runnable
        examples/. MaxRetry controls Terraform transient apply retries, including
        errors containing both "request" and "quota" in one error block.
        Fresh retries destroy the example first; fixed locations are not changed.
        Configured in-place retries reuse the existing state without a destroy.
        After pre.ps1 and .env loading, the shared Terraform authentication
        preflight checks ARM_* inputs or an enabled Azure CLI subscription.
        It passes CLI subscription/tenant IDs only to child processes and never
        signs in or changes the selected account. An authentication failure
        skips Terraform operations, reports an error and still runs post.ps1.
        Providers still validate credentials and resource permissions.
        No deployment tests belong in avm pr-check or the local build gate.
        Listing does not resolve tools or credentials. An absent tier is
        'skipped', not a pass; .e2eignore excludes a case.

    .PARAMETER Path
        Module directory, or an enclosing context. Defaults to the current location.
        Required provider declarations use only the exact Bicep registry module
        key in the root .required-resource-providers.json, without inheritance.
    .PARAMETER Ecosystem
        Explicit ecosystem, or auto-detection.
    .PARAMETER AllowPathFallback
        Accept a PATH tool only when it reports the lock-pinned version.
    .PARAMETER Example
        Select case names or root-relative Bicep paths. Explicit ignored,
        absent or ambiguous selections are errors.
    .PARAMETER List
        Return a JSON array of runnable example names without cloud access.
    .PARAMETER MaxRetry
        Terraform-only transient apply retry budget, default two retries.
    .PARAMETER Recurse
        Bicep-only: include child-module test cases.
    .PARAMETER SubscriptionId
        Bicep-only: explicit test subscription GUID. When omitted without a
        subscription pool, use the opted-in CI value or active Az context.
    .PARAMETER TenantId
        Bicep-only: explicit tenant GUID. When omitted, use the opted-in CI
        value or active Az context for every deployment scope.
    .PARAMETER ManagementGroupId
        Bicep-only: existing target management-group name for that scope.
        With UseCiInputs, omitting this parameter uses the configured CI target.
        An explicitly supplied value always takes precedence and is validated;
        an invalid or empty explicit value is never replaced by a CI fallback.
    .PARAMETER SubscriptionCleanupManagementGroupId
        Bicep-only: explicit isolated management group for subscription-alias
        cleanup. It is persisted before deployment and cannot be supplied to
        Complete, which uses the recorded target.
    .PARAMETER Location
        Bicep deployment-metadata location, selected from the existing e2e
        region policy when omitted and fixed across regional retries. Also the
        placement fallback for explicitly global resource types.
    .PARAMETER ResourceLocation
        Pin Bicep resource placement. Must agree with parameter/token locations.
    .PARAMETER ResourceGroupPrefix
        Bicep-only: resource-group name prefix, defaulting to avmtest when
        omitted; up to 57 safe name characters.
    .PARAMETER TokenFile
        JSON string-valued tokens, relative to the module root or absolute.
        Mutually exclusive with Tokens. Explicit scope parameters own scope tokens.
    .PARAMETER Tokens
        Bicep token dictionary instead of TokenFile. Generated avmE2eRunId and
        avmE2eSuffix tokens provide a unique default namePrefix per fresh context.
        In-place retries preserve these values; explicit caller values stay fixed.
    .PARAMETER ParameterFile
        ARM JSON parameter file, preserving values and vault references.
        Mutually exclusive with Parameters; source is not changed.
    .PARAMETER Parameters
        Bicep parameter values. SecureString values remain in memory.
        Explicit values or files take precedence over CI inputs.
    .PARAMETER ProtectedResourceIds
        Bicep ARM resource IDs that cleanup must retain. Direct callers may pass
        an array; the CLI accepts one JSON array string.
    .PARAMETER UseCiInputs
        Opt into AVM_CI_VARIABLES and AVM_CI_SECRETS JSON, localToken_*,
        TOKEN_NAMEPREFIX and deprecated CI_KEY_VAULT_NAME inputs. CI secrets
        beat variables; CI_ aliases beat CI__ aliases within a source.
        Missing explicit IDs may use VALIDATE_SUBSCRIPTION_ID and
        VALIDATE_TENANT_ID. Unresolved IDs then use the active Az context.
        Pools resolve VALIDATE_SUBSCRIPTION_IDS then
        TEST_SUBSCRIPTION_IDS from variables, then secrets, then environment.
        When ManagementGroupId is omitted, the same source order resolves
        VALIDATE_MANAGEMENT_GROUP_ID before ARM_MGMTGROUP_ID within each source.
        Management-group cases still require a valid resolved target.
        The shared Azure Local workflow supplies AVM_AZURE_LOCAL_CONSUMER_CONTEXT.
        Reserved execution verifies its live lease, owning run, fixture generation
        and protected resources, and records the context for completion and cleanup.
        Nothing logs in.
    .PARAMETER TestSubscriptionIds
        Optional Bicep JSON array of id/name objects with an optional tag.
        Missing tags mean General. Ordinary cases use General subscriptions in a
        stable seeded ordering, independent of JSON ordering. Registry-layout
        modules require the exact root .reserved-test-subscriptions.json map.
        Azure Local requires the shared workflow's verified consumer context and
        exact tagged subscription. Other reservations fail closed; no registry fallback runs.
    .PARAMETER SubscriptionSelectionSeed
        Shared nonnegative seed for deterministic subscription ordering.
    .PARAMETER SubscriptionJobIndex
        Nonnegative initial case index for round-robin subscription selection.
    .PARAMETER Phase
        Bicep All (default), Deploy, or Complete for caller-owned sign-in renewal.
        Terraform Cleanup destroys initialized example state after workflow cancellation.
    .PARAMETER CleanupStatePath
        Optional new state file for one selected case. Complete requires an
        existing file and the matching resolved subscription and tenant.
    .PARAMETER KeepResources
        Bicep-only: run assertions but retain every attempt, skipping post and cleanup.
    .PARAMETER RequireResourceIsolation
        Bicep-only: require an inspectable, contained storage-resource template
        in a fresh native-owned group, or an empty template at any scope.
        Refuse unproved scope escapes, scripts, hooks and provider-managed
        infrastructure. Recheck group ownership before submission and constrain
        recursive cleanup/recovery to the persisted ownership boundary.
    .PARAMETER DeploymentRetryLimit
        Bicep total submission attempts, one to three, capped by packaged policy.
        Only exact Failed deployments with complete eligible evidence can retry;
        unknown outcomes and preflight rejection alone never authorize resubmission.
    .PARAMETER ValidationRetryLimit
        Bicep regional validation budget, one to three, capped by packaged policy.
        Only wholly regional validation failures move an unpinned, non-global,
        non-resource-group case. Fresh deployment retries share the region budget
        and validate their new context; in-place retries reuse prior validation.
    .PARAMETER SkipModuleVersionCheck
        Skip the advisory module-version check.

    .OUTPUTS
        Engine result with Status, Issues and run counts. Bicep also returns
        Phase, AssertionResults, PostResults, CleanupPending, CleanupDeferred
        and CleanupStatePaths. Cleanup failures are warnings and retain state for
        recovery; later cases continue. Deployment and assertion failures remain
        errors. Outputs and parameters are not returned.

    .EXAMPLE
        avm test e2e --list
    .EXAMPLE
        avm test e2e
    .EXAMPLE
        avm test e2e --subscription-id $testSubscriptionId --tenant-id $testTenantId --location eastus --resource-group-prefix avm-e2e
    .EXAMPLE
        avm test e2e --example defaults --subscription-id $testSubscriptionId --tenant-id $testTenantId --location eastus --phase Deploy --cleanup-state-path cleanup.json
    .EXAMPLE
        avm test e2e --phase Complete --cleanup-state-path cleanup.json --subscription-id $testSubscriptionId --tenant-id $testTenantId
    .EXAMPLE
        avm test e2e --max-retry 0 --ecosystem terraform
    .EXAMPLE
        Invoke-AvmTestE2e -Path . -Ecosystem bicep -RequireResourceIsolation -SubscriptionId $testSubscriptionId -TenantId $testTenantId -Location eastus -ResourceGroupPrefix avm-e2e
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Position = 0)]
        [string] $Path = $PWD.Path,
        [ValidateSet('auto', 'bicep', 'terraform')]
        [string] $Ecosystem = 'auto',
        [switch] $AllowPathFallback,
        [AllowEmptyCollection()]
        [string[]] $Example = @(),
        [switch] $List,
        [ValidateRange(0, 10)]
        [int] $MaxRetry = 2,
        [switch] $Recurse,
        [string] $SubscriptionId,
        [string] $TenantId,
        [string] $ManagementGroupId,
        [string] $SubscriptionCleanupManagementGroupId,
        [string] $Location,
        [string] $ResourceLocation,
        [string] $ResourceGroupPrefix = 'avmtest',
        [string] $TokenFile,
        [Alias('AdditionalTokens')]
        [System.Collections.IDictionary] $Tokens = @{},
        [string] $ParameterFile,
        [System.Collections.IDictionary] $Parameters = @{},
        [AllowEmptyCollection()] [string[]] $ProtectedResourceIds = @(),
        [switch] $UseCiInputs,
        [string] $TestSubscriptionIds,
        [ValidateRange(0, [int]::MaxValue)]
        [int] $SubscriptionSelectionSeed = 0,
        [ValidateRange(0, [int]::MaxValue)]
        [int] $SubscriptionJobIndex = 0,
        [ValidateSet('All', 'Deploy', 'Complete', 'Cleanup')]
        [string] $Phase = 'All',
        [string] $CleanupStatePath,
        [switch] $KeepResources,
        [switch] $RequireResourceIsolation,
        [ValidateRange(1, 3)]
        [int] $DeploymentRetryLimit = 3,
        [ValidateRange(1, 3)]
        [int] $ValidationRetryLimit = 3,
        [switch] $SkipModuleVersionCheck
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    if (-not $List) {
        Test-AvmModuleVersion -SkipModuleVersionCheck:$SkipModuleVersionCheck
    }
    $context = Get-AvmModuleContextInternal -Path $Path -Ecosystem $Ecosystem
    $bicepOptions = @(
        'Recurse', 'SubscriptionId', 'TenantId', 'ManagementGroupId', 'SubscriptionCleanupManagementGroupId', 'Location',
        'ResourceLocation', 'ResourceGroupPrefix', 'TokenFile', 'Tokens', 'ParameterFile', 'Parameters', 'ProtectedResourceIds',
        'UseCiInputs', 'TestSubscriptionIds', 'SubscriptionSelectionSeed', 'SubscriptionJobIndex',
        'Phase', 'CleanupStatePath', 'KeepResources', 'DeploymentRetryLimit', 'ValidationRetryLimit', 'RequireResourceIsolation'
    )
    switch ($context.Ecosystem) {
        'bicep' {
            if ($PSBoundParameters.ContainsKey('MaxRetry')) {
                throw [AvmConfigurationException]::new('-MaxRetry is only supported for Terraform e2e tests.')
            }
            $inputOptions = @{ Context = $context; AllowPathFallback = $AllowPathFallback; Example = $Example; List = $List }
            if ($Phase -ne 'Complete') {
                $inputOptions.ResourceGroupPrefix = $ResourceGroupPrefix
            }
            $protectedResourceIds = ConvertFrom-AvmBicepProtectedResourceId `
                -ProtectedResourceIds $ProtectedResourceIds
            foreach ($name in $bicepOptions) {
                if ($PSBoundParameters.ContainsKey($name)) {
                    $inputOptions[$name] = if ($name -ceq 'ProtectedResourceIds') {
                        $protectedResourceIds
                    }
                    else {
                        $PSBoundParameters[$name]
                    }
                }
            }
            if ($List) {
                Invoke-AvmBicepTestE2e @inputOptions
            }
            elseif ($PSCmdlet.ShouldProcess($context.Root, "Run Bicep e2e phase $Phase in explicit test targets")) {
                Invoke-AvmBicepTestE2e @inputOptions -Confirm:$false -WhatIf:$false
            }
            else {
                Invoke-AvmBicepTestE2e @inputOptions -WhatIf
            }
        }
        'terraform' {
            if ($Phase -notin @('All', 'Cleanup')) {
                throw [AvmConfigurationException]::new(
                    'The selected Phase is not supported for Terraform e2e; use All or Cleanup.')
            }
            $unsupported = @($bicepOptions + @('WhatIf', 'Confirm') | Where-Object { $_ -cne 'Phase' })
            foreach ($name in $unsupported) {
                if ($name -eq 'Recurse' -and -not $Recurse) { continue }
                if ($PSBoundParameters.ContainsKey($name)) {
                    throw [AvmConfigurationException]::new(
                        'Bicep scope, input, phase, cleanup and ShouldProcess options are not supported for Terraform e2e tests.')
                }
            }
            Invoke-AvmTerraformTestE2e -Context $context -AllowPathFallback:$AllowPathFallback `
                -Example $Example -List:$List -MaxRetry $MaxRetry -Phase $Phase
        }
        default {
            throw [AvmContextException]::new("Cannot run e2e tests: unknown ecosystem '$($context.Ecosystem)'.")
        }
    }
}
