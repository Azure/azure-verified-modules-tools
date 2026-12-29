function Invoke-AvmTestUpgrade {
    <#
    .SYNOPSIS
        Deploy a module's latest release, upgrade it to the working tree and
        report anything the upgrade changes unexpectedly.

    .DESCRIPTION
        End-to-end tests create resources from nothing, so they never exercise
        what an upgrade changes. This test deploys the release a consumer
        already has, then deploys the module in the working tree over it.
        Terraform modules and Bicep registry modules are supported.

        For Terraform, the upgrade applies over the same state, so it runs
        the moved, removed and import blocks an upgrade relies on.

        The baseline is the newest semantic-version release that is not the
        checked-out commit, or -Baseline. In the Azure/avm monorepo, a
        module's releases are its '<module path>/<version>' tags. Origin is
        checked for releases the clone does not have. Examples come from the
        release, never from the working tree, because they are the
        configurations consumers already run. By default the fewest release examples that
        together set every interface, child collection and submodule the
        examples use are selected. When the release declares lock and
        role_assignments inputs that an example leaves unset, a CanNotDelete
        lock and three role assignments (by lower-case role name, by
        subscription-scoped ID and by tenant-level ID) are added to it.

        The working tree replaces the module code while the example and its
        state stay; provider versions that terraform init -upgrade moves are
        reported. Only the call-site changes the
        new module requires are made: resource_group_name becomes parent_id
        when the module dropped it, and the migration flag is set for the
        upgrade and removed afterwards. MaPoTF files under
        tests/upgrade/<example> can make further consumer changes, and
        tests/upgrade/<example>/pre-upgrade.ps1 can change Azure before the
        upgrade.

        After the upgrade, a day-2 change runs in one apply: a tag is merged
        into the call's tags and a role is assigned to a user-assigned
        identity created in the same apply. The report says which parts did
        not run and why. MaPoTF files under tests/upgrade/<example>/day2 add
        module-specific changes, and files under
        tests/upgrade/<example>/replace force a replacement afterwards. Each
        must apply and leave the next plan clean.

        When an automatically chosen example's release cannot be deployed,
        the release example that shares most of its features runs instead,
        and the report says what it no longer covers. Test subscriptions
        whose Azure Policy rejects release examples as written can adapt them
        with MaPoTF files in an environment directory, passed with
        -EnvironmentPath or the AVM_UPGRADE_TEST_ENVIRONMENT variable. Those
        files may declare avm_module_variables (inputs both versions accept)
        and avm_root_calls (the example's calls to the module) as variables.

        The test fails when the upgrade destroys, replaces or newly creates
        an Azure resource, when the upgrade plan or apply fails, when the
        next plan still has changes, when a resource is gone from Azure
        afterwards, when the day-2 change fails, or when destroy fails. Azure
        property changes are reported for review. Some problems a release may
        already have do not fail the test: changes its every plan makes are
        listed as the noise floor, and a day-2 failure from a retry its own
        role assignments lack, or a destroy blocked by a lock that it does not
        delete first either, is reported for review. A release that cannot be
        deployed makes the result inconclusive. A module's
        .avm/upgrade-test.json can choose examples or the baseline, turn off
        injection or the day-2 change, allow named exceptions with reasons,
        ignore expected property changes, require properties to stay
        unchanged, or skip the test. Each example writes upgrade-report.md,
        upgrade-report.json and case-state.json into the workspace. If a run
        is interrupted, -Cleanup with the same -WorkspacePath destroys what
        it left in Azure.

        The test creates and deletes real Azure resources. Terraform uses the
        same authentication as the e2e tier; Azure reads use the signed-in
        Azure CLI.

        For Bicep, the baseline is the newest '<module path>/<version>' tag
        that is not the checked-out commit. One release e2e test (max, else
        waf-aligned, else defaults) is deployed with the release, then
        deployed again from a copy where only the module files come from the
        working tree. Both deployments share one run ID, so they use the same
        names, location and newGuid() or utcNow() parameter values. Bicep
        deploys incrementally, so resources the new version no longer deploys
        stay in Azure; they are reported for review, as are property
        changes. The test fails when the upgrade does not compile or deploy,
        deletes a resource or creates one the release did not have, fails
        the release's assertions, or when cleanup fails. Allow rules in
        .avm/upgrade-test.json match resource IDs. bicep-environment.json in
        the environment directory can set resource properties in every
        compiled test template, for example regional isolation on
        user-assigned identities where Azure Policy requires it. Only
        subscription-scoped tests are supported; injection, day-2 changes and
        replacement fallbacks are Terraform only. Deployments use the e2e
        tier's Azure PowerShell and Azure CLI sign-in.

    .PARAMETER Path
        Module root to test. Defaults to the current directory.

    .PARAMETER Ecosystem
        Module ecosystem. 'auto' detects it; Terraform and Bicep are supported.

    .PARAMETER AllowPathFallback
        Use tools found on PATH when a managed tool is unavailable.

    .PARAMETER Example
        Release examples (Terraform) or e2e tests (Bicep) to run instead of
        the automatic selection.

    .PARAMETER List
        Print the selected release examples or tests as a JSON array and stop.

    .PARAMETER Baseline
        Release version to upgrade from instead of the latest release.

    .PARAMETER WorkspacePath
        Directory for the release copy, state, plans and reports. Defaults to
        a new directory under the Avm temporary folder. On Windows keep it
        short: modules that Terraform clones with git fail on long paths.

    .PARAMETER EnvironmentPath
        Directory that adapts release tests to the test subscription before
        they deploy: MaPoTF files for Terraform, bicep-environment.json for
        Bicep. Defaults to the AVM_UPGRADE_TEST_ENVIRONMENT environment
        variable.

    .PARAMETER Location
        Bicep only. Azure region for both deployments. Defaults to a region
        the e2e tier would choose.

    .PARAMETER KeepResources
        Leave the deployed resources and state in place after the test.

    .PARAMETER Cleanup
        Delete what an interrupted run left in Azure instead of testing.
        Needs -WorkspacePath set to that run's workspace.

    .PARAMETER MaxRetry
        Terraform only. Retries for a release deployment that fails with a
        transient error.

    .PARAMETER SkipModuleVersionCheck
        Skip the advisory module-version check.

    .EXAMPLE
        avm test upgrade --list

    .EXAMPLE
        avm test upgrade

    .EXAMPLE
        avm test upgrade --baseline v0.2.0 --example default --workspace-path ./.upgrade

    .EXAMPLE
        avm test upgrade --environment-path ../upgrade-environment

    .EXAMPLE
        avm test upgrade --cleanup --workspace-path ./.upgrade

    .EXAMPLE
        avm test upgrade --example defaults --location westus2

    .EXAMPLE
        Invoke-AvmTestUpgrade -Path . -KeepResources -WhatIf

    .OUTPUTS
        With -List, a JSON array of example or test names. Otherwise an
        engine result with Status ('pass', 'fail', 'inconclusive' or
        'skipped'), Issues, Baseline, Workspace, Reports and per-example
        Cases. With -Cleanup, a result whose Status is 'fail' when resources
        may remain.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject], [string])]
    param(
        [Parameter(Position = 0)]
        [string] $Path = $PWD.Path,

        [ValidateSet('auto', 'bicep', 'terraform')]
        [string] $Ecosystem = 'auto',

        [switch] $AllowPathFallback,

        [AllowEmptyCollection()]
        [string[]] $Example = @(),

        [switch] $List,

        [ValidatePattern('^v?(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$')]
        [string] $Baseline,

        [string] $WorkspacePath,

        [string] $EnvironmentPath,

        [string] $Location,

        [switch] $KeepResources,

        [switch] $Cleanup,

        [ValidateRange(0, 10)]
        [int] $MaxRetry = 2,

        [switch] $SkipModuleVersionCheck
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    if (-not $List) {
        Test-AvmModuleVersion -SkipModuleVersionCheck:$SkipModuleVersionCheck
    }
    $context = Get-AvmModuleContextInternal -Path $Path -Ecosystem $Ecosystem
    if ($context.Ecosystem -cnotin @('terraform', 'bicep')) {
        throw [AvmConfigurationException]::new("Upgrade tests support Terraform and Bicep modules only (got '$($context.Ecosystem)').")
    }
    if ($Cleanup -and ($List -or $KeepResources)) {
        throw [AvmConfigurationException]::new('-Cleanup cannot be combined with -List or -KeepResources.')
    }
    if ($Cleanup -and -not $WorkspacePath) {
        throw [AvmConfigurationException]::new('-Cleanup needs -WorkspacePath set to the interrupted run''s workspace.')
    }
    if ($context.Ecosystem -ceq 'bicep') {
        if ($PSBoundParameters.ContainsKey('MaxRetry')) {
            throw [AvmConfigurationException]::new('-MaxRetry applies to Terraform modules only.')
        }
        if ($List) {
            return Invoke-AvmBicepTestUpgrade -Context $context -Example $Example -List -Baseline $Baseline -WorkspacePath $WorkspacePath
        }
        if ($Cleanup) {
            if (-not $PSCmdlet.ShouldProcess($WorkspacePath, 'Delete resources left by an interrupted upgrade test')) {
                return
            }
            return Invoke-AvmBicepTestUpgrade -Context $context -WorkspacePath $WorkspacePath -Cleanup -Confirm:$false
        }
        if (-not $PSCmdlet.ShouldProcess($context.Root, 'Deploy the latest release to Azure, upgrade it and delete it')) {
            return
        }
        return Invoke-AvmBicepTestUpgrade -Context $context -AllowPathFallback:$AllowPathFallback -Example $Example `
            -Baseline $Baseline -WorkspacePath $WorkspacePath -EnvironmentPath $EnvironmentPath -Location $Location `
            -KeepResources:$KeepResources -Confirm:$false
    }
    if ($Location) {
        throw [AvmConfigurationException]::new('-Location applies to Bicep modules only.')
    }
    if ($List) {
        return Invoke-AvmTerraformTestUpgrade -Context $context -AllowPathFallback:$AllowPathFallback -Example $Example `
            -List -Baseline $Baseline -WorkspacePath $WorkspacePath
    }
    if ($Cleanup) {
        if (-not $PSCmdlet.ShouldProcess($WorkspacePath, 'Destroy resources left by an interrupted upgrade test')) {
            return
        }
        return Invoke-AvmTerraformTestUpgrade -Context $context -AllowPathFallback:$AllowPathFallback -WorkspacePath $WorkspacePath `
            -Cleanup -Confirm:$false
    }
    if (-not $PSCmdlet.ShouldProcess($context.Root, 'Deploy the latest release to Azure, upgrade it and destroy it')) {
        return
    }
    return Invoke-AvmTerraformTestUpgrade -Context $context -AllowPathFallback:$AllowPathFallback -Example $Example `
        -Baseline $Baseline -WorkspacePath $WorkspacePath -EnvironmentPath $EnvironmentPath -KeepResources:$KeepResources `
        -MaxRetry $MaxRetry -Confirm:$false
}
