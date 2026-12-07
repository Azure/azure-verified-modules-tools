function Invoke-AvmBicepTestUpgrade {
    <#
    .SYNOPSIS
        Deploy a registry module's latest release, redeploy it with the module
        in the working tree and report what the upgrade changes.

    .DESCRIPTION
        Engine implementation behind Invoke-AvmTestUpgrade for Bicep registry
        modules. A Bicep deployment has no state: an upgrade is the consumer
        deploying the same template again with the new module version, and
        incremental mode leaves alone anything the new version stops
        deploying. This test reproduces that with the e2e tier. One release
        e2e test is deployed with the release's module and tests, then
        deployed again from a copy where only the module files come from the
        working tree. Both deployments share one run ID, so they target the
        same resource group and resource names, the same location and the
        same values for parameters that default to newGuid() or utcNow().

        The test fails when the upgrade does not compile or deploy, deletes a
        resource, creates one the release did not have, or fails the
        release's assertions, or when cleanup fails. Resources the module no
        longer deploys stay in Azure and are reported for review, as are
        property changes. A release that cannot be deployed makes the result
        inconclusive. The module's .avm/upgrade-test.json can choose tests or
        the baseline, allow named changes with reasons (matched against
        resource IDs), ignore expected property changes, require properties to
        stay unchanged, or skip the test. Test subscriptions whose policy
        rejects the tests as written can set resource properties in the
        compiled templates with bicep-environment.json in -EnvironmentPath.

        Only subscription-scoped tests in the registry layout are supported.
        Each test writes upgrade-report.md, upgrade-report.json and
        case-state.json into the workspace; -Cleanup deletes what an
        interrupted run left in Azure.

    .PARAMETER Context
        Bicep module context of the working tree.

    .PARAMETER AllowPathFallback
        Use a Bicep CLI found on PATH when the managed one is unavailable.

    .PARAMETER Example
        Release e2e tests to run instead of the automatic selection.

    .PARAMETER List
        Return the selected release tests as a JSON array and stop.

    .PARAMETER Baseline
        Release version to upgrade from instead of the latest release.

    .PARAMETER WorkspacePath
        Directory for the release and upgrade copies, states and reports.

    .PARAMETER EnvironmentPath
        Directory holding bicep-environment.json. Defaults to the
        AVM_UPGRADE_TEST_ENVIRONMENT environment variable.

    .PARAMETER Location
        Azure region for both deployments.

    .PARAMETER KeepResources
        Leave the deployed resources and states in place after the test.

    .PARAMETER Cleanup
        Delete what an interrupted run in -WorkspacePath left in Azure.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject], [string])]
    param(
        [Parameter(Mandatory)]
        [pscustomobject] $Context,

        [switch] $AllowPathFallback,

        [AllowEmptyCollection()]
        [string[]] $Example = @(),

        [switch] $List,

        [string] $Baseline,

        [string] $WorkspacePath,

        [string] $EnvironmentPath,

        [string] $Location,

        [switch] $KeepResources,

        [switch] $Cleanup
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    if ($Context.Ecosystem -ne 'bicep') {
        throw [System.ArgumentException]::new(
            "Invoke-AvmBicepTestUpgrade requires a bicep context (got Ecosystem='$($Context.Ecosystem)').")
    }
    $runStart = [datetime]::UtcNow
    $policy = Get-AvmBicepUpgradePolicy
    $workspace = if ($WorkspacePath) {
        $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($WorkspacePath)
    }
    else {
        Join-Path (Get-AvmFolder -Kind Temp) ('avm-upgrade-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    }
    if ($Cleanup) {
        if (-not $WorkspacePath) {
            throw [AvmConfigurationException]::new('Cleanup needs the workspace of the interrupted run: pass -WorkspacePath.')
        }
        if (-not $PSCmdlet.ShouldProcess($workspace, 'Delete resources left by an interrupted upgrade test')) { return }
        return Invoke-AvmBicepUpgradeCleanup -Workspace $workspace -StartTime $runStart
    }
    $configuration = Get-AvmUpgradeTestConfiguration -Root $Context.Root
    $skipped = {
        param([string] $Reason)
        Write-AvmLog $Reason -Level Warning
        $now = [datetime]::UtcNow
        [pscustomobject][ordered]@{
            Engine         = 'bicep'
            Status         = 'skipped'
            FilesProcessed = 0
            Issues         = @(New-AvmE2eIssue -File '.' -Severity 'warning' -Message $Reason)
            StartTime      = $runStart
            EndTime        = $now
            DurationMs     = [int]([math]::Round(($now - $runStart).TotalMilliseconds))
        }
    }
    if ($configuration.Skip) {
        if ($List) { return '[]' }
        return & $skipped ('Upgrade tests are skipped by {0}: {1}' -f (Get-AvmTerraformUpgradePolicy)['moduleConfigurationPath'], $configuration.Skip)
    }

    $repositoryRoot = Get-AvmBicepTestRepositoryRoot -Context $Context
    if ($repositoryRoot -ceq $Context.Root) {
        if ($List) { return '[]' }
        return & $skipped 'Bicep upgrade tests support modules in the registry layout only; run them from a module directory.'
    }
    $modulePath = [System.IO.Path]::GetRelativePath($repositoryRoot, $Context.Root).Replace('\', '/')
    $git = Get-Command -Name git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $git) {
        throw [AvmToolException]::new('git is required to export the baseline release. Install git and retry.')
    }
    $requested = if ($Baseline) { $Baseline } else { $configuration.Baseline }
    $tag = Resolve-AvmBicepUpgradeBaseline -RepositoryRoot $repositoryRoot -ModulePath $modulePath -GitPath $git.Source -Requested $requested
    if (-not $tag) {
        if ($List) { return '[]' }
        return & $skipped 'The module has no release to upgrade from.'
    }

    if (-not $List -and $WorkspacePath) {
        $leftover = [string[]]@(
            foreach ($statePath in @(Get-ChildItem -LiteralPath $workspace -Directory -ErrorAction SilentlyContinue | ForEach-Object { Join-Path $_.FullName 'case-state.json' })) {
                if (-not (Test-Path -LiteralPath $statePath -PathType Leaf)) { continue }
                $state = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($statePath)) -AsHashtable
                if (-not $state['Cleaned']) { 'tests/e2e/{0}' -f $state['Case'] }
            }
        )
        if ($leftover.Count -gt 0) {
            throw [AvmConfigurationException]::new(("The workspace '{0}' holds state for {1}, which an earlier run did not clean up. Run 'avm test upgrade --cleanup --workspace-path {0}' first, or use another workspace." -f $workspace, ($leftover -join ', ')))
        }
    }
    $releaseRoot = Join-Path $workspace 'release'
    $candidateRoot = Join-Path $workspace 'upgrade'
    foreach ($path in @($releaseRoot, $candidateRoot)) {
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force -ProgressAction SilentlyContinue }
    }
    Export-AvmBicepUpgradeRelease -RepositoryRoot $repositoryRoot -ModulePath $modulePath -Tag $tag -Destination $releaseRoot `
        -GitPath $git.Source -SharedPath @($policy['workspace']['sharedPaths'])
    $releaseContext = Get-AvmModuleContextInternal -Path (Join-Path $releaseRoot $modulePath) -Ecosystem 'bicep'
    $available = [string[]]@(Get-AvmBicepTestCase -Context $releaseContext | Where-Object { -not $_.Ignored } |
            ForEach-Object { ($_.RelativeDirectory -split '/')[-1] })
    $names = [string[]]@(Select-AvmBicepUpgradeCase -Available $available -Example $Example -Configuration $configuration -Policy $policy -Tag $tag)

    if ($List) {
        if (-not $WorkspacePath) { Remove-Item -LiteralPath $workspace -Recurse -Force -ErrorAction SilentlyContinue -ProgressAction SilentlyContinue }
        return ('[{0}]' -f (($names | ForEach-Object { ConvertTo-Json -InputObject $_ -Compress }) -join ','))
    }
    if ($names.Count -eq 0) {
        return & $skipped ("Release $tag has no runnable e2e tests.")
    }
    $environment = Get-AvmBicepUpgradeEnvironment -Path $EnvironmentPath -Policy $policy
    Copy-AvmBicepUpgradeCandidate -ReleaseRoot $releaseRoot -ModulePath $modulePath -ModuleRoot $Context.Root -Destination $candidateRoot
    $candidateContext = Get-AvmModuleContextInternal -Path (Join-Path $candidateRoot $modulePath) -Ecosystem 'bicep'
    Write-AvmLog ('upgrade: baseline {0}; tests {1}; workspace {2}' -f $tag, ($names -join ', '), $workspace) -Level Info

    if (-not $PSCmdlet.ShouldProcess($Context.Root, "Deploy release $tag tests ($($names -join ', ')) to Azure and upgrade them")) {
        return
    }
    Assert-AvmBicepAzureDependency
    $target = Get-AvmBicepUpgradeAzureTarget
    $subscriptionId = $target.SubscriptionId
    $tenantId = $target.TenantId
    if (-not $Location) { $Location = (Get-AvmBicepResourceLocation).Location }
    $Location = ($Location -replace '\s', '').ToLowerInvariant()
    $cli = Resolve-AvmAzureCli
    $candidateLabel = Get-AvmBicepUpgradeCandidateLabel -RepositoryRoot $repositoryRoot -ModulePath $modulePath -GitPath $git.Source

    $cases = [System.Collections.Generic.List[object]]::new()
    foreach ($name in $names) {
        $cases.Add((Invoke-AvmBicepUpgradeCase -Name $name -ReleaseContext $releaseContext -CandidateContext $candidateContext `
                    -Tag $tag -Candidate $candidateLabel -Workspace $workspace -Location $Location -SubscriptionId $subscriptionId `
                    -TenantId $tenantId -Cli $cli -Policy $policy -Configuration $configuration -Environment $environment `
                    -KeepResources:$KeepResources -AllowPathFallback:$AllowPathFallback))
    }
    $cases = $cases.ToArray()
    $issues = foreach ($case in $cases) {
        foreach ($finding in $case.Findings) {
            if ($finding.Severity -ceq 'info') { continue }
            $location = if ($finding.ResourceId) { $finding.ResourceId + ': ' } else { '' }
            $severity = if ($finding.Severity -ceq 'fail') { 'error' } else { 'warning' }
            New-AvmE2eIssue -File ('tests/e2e/{0}' -f $case.Example) -Severity $severity -Message ('[{0}] {1}{2}' -f $finding.Rule, $location, $finding.Message)
        }
        if (-not $KeepResources -and -not $case.Cleaned) {
            New-AvmE2eIssue -File ('tests/e2e/{0}' -f $case.Example) -Severity 'warning' `
                -Message ("Resources may remain in Azure. Run 'avm test upgrade --cleanup --workspace-path {0}'." -f $workspace)
        }
    }
    $runEnd = [datetime]::UtcNow
    return [pscustomobject][ordered]@{
        Engine         = 'bicep'
        Tool           = 'Az.Resources'
        ToolPath       = $null
        ToolSource     = 'PowerShell module'
        Status         = Get-AvmUpgradeStatus -Finding @($cases | ForEach-Object { $_.Findings })
        FilesProcessed = $cases.Count
        Issues         = @($issues)
        Baseline       = $tag
        Workspace      = $workspace
        Reports        = [string[]]@($cases | ForEach-Object ReportPath)
        Cases          = $cases
        StartTime      = $runStart
        EndTime        = $runEnd
        DurationMs     = [int]([math]::Round(($runEnd - $runStart).TotalMilliseconds))
    }
}

function Invoke-AvmBicepUpgradeCase {
    <#
    .SYNOPSIS
        Deploy one release e2e test, redeploy it with the module under test,
        compare the results and clean up.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [pscustomobject] $ReleaseContext,
        [Parameter(Mandatory)] [pscustomobject] $CandidateContext,
        [Parameter(Mandatory)] [string] $Tag,
        [Parameter(Mandatory)] [string] $Candidate,
        [Parameter(Mandatory)] [string] $Workspace,
        [Parameter(Mandatory)] [string] $Location,
        [Parameter(Mandatory)] [guid] $SubscriptionId,
        [Parameter(Mandatory)] [guid] $TenantId,
        [Parameter(Mandatory)] [object] $Cli,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Policy,
        [Parameter(Mandatory)] [pscustomobject] $Configuration,
        [AllowNull()] [object] $Environment,
        [switch] $KeepResources,
        [switch] $AllowPathFallback
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $caseStart = [datetime]::UtcNow
    $steps = [System.Collections.Generic.List[object]]::new()
    $findings = [System.Collections.Generic.List[object]]::new()
    $step = { param([string] $Step, [string] $Result) $steps.Add([pscustomobject][ordered]@{ Step = $Step; Result = $Result }) }
    $finding = {
        param([string] $Rule, [string] $Severity, [string] $Message, [string] $ResourceId)
        $findings.Add((New-AvmUpgradeFinding -Rule $Rule -Severity $Severity -Message $Message -ResourceId $ResourceId))
    }
    $caseRoot = Join-Path $Workspace $Name
    if (Test-Path -LiteralPath $caseRoot) { Remove-Item -LiteralPath $caseRoot -Recurse -Force -ProgressAction SilentlyContinue }
    $null = New-Item -ItemType Directory -Path $caseRoot -Force
    $releaseStatePath = Join-Path $caseRoot 'release-state.json'
    $candidateStatePath = Join-Path $caseRoot 'upgrade-state.json'
    $caseStatePath = Join-Path $caseRoot 'case-state.json'
    $runId = [guid]::NewGuid().ToString('N')
    $tracked = [System.Collections.Generic.List[string]]::new()
    $saveCaseState = {
        param([bool] $Cleaned)
        $document = [ordered]@{
            Case           = $Name
            RunId          = $runId
            SubscriptionId = $SubscriptionId.ToString('D')
            TenantId       = $TenantId.ToString('D')
            StatePaths     = [string[]]@($tracked)
            Cleaned        = $Cleaned
        }
        [System.IO.File]::WriteAllText($caseStatePath, (ConvertTo-Json -InputObject $document -Depth 4) + "`n", [System.Text.UTF8Encoding]::new($false))
    }
    & $saveCaseState $false

    $inputs = Get-AvmBicepUpgradeCaseInput -Path (Join-Path -Path $ReleaseContext.Root -ChildPath 'tests' -AdditionalChildPath 'e2e', $Name, 'main.test.bicep')
    $setup = [System.Collections.Generic.List[string]]::new()
    $setup.Add(('The release test deploys with the baseline, then again with the module under test, with the same names, inputs and location (`{0}`).' -f $Location))
    if ($inputs.Pinned.Count -gt 0) {
        $setup.Add(('Both deployments received the same {0}.' -f (($inputs.Pinned.Keys | Sort-Object | ForEach-Object { '`{0}`' -f $_ }) -join ', ')))
    }
    if ($inputs.Unpinned.Count -gt 0) {
        $setup.Add(('{0} default to new values on every deployment.' -f (($inputs.Unpinned | ForEach-Object { '`{0}`' -f $_ }) -join ', ')))
    }
    $overrides = [System.Collections.IDictionary[]]@()
    if ($null -ne $Environment) {
        $overrides = $Environment.ResourceOverrides
        $setup.Add(('Environment overrides: {0}.' -f (($overrides | ForEach-Object { '`{0}` ({1})' -f $_['type'], $_['reason'] }) -join '; ')))
    }
    $common = @{
        Example              = @($Name)
        RunId                = $runId
        SubscriptionId       = $SubscriptionId.ToString('D')
        TenantId             = $TenantId.ToString('D')
        Location             = $Location
        ResourceLocation     = $Location
        Parameters           = $inputs.Pinned
        ResourceOverride     = $overrides
        Phase                = 'Deploy'
        DeploymentRetryLimit = 1
        ValidationRetryLimit = 1
        AllowPathFallback    = $AllowPathFallback
        Confirm              = $false
    }
    $cleaned = $false
    $releaseIds = [string[]]@()
    $completion = $null
    try {
        do {
            if ($inputs.Scope -cne 'subscription') {
                & $finding 'unsupported-test-scope' 'inconclusive' ("tests/e2e/$Name deploys at '$($inputs.Scope)' scope; only subscription-scoped tests are supported.")
                & $step 'Deploy release' 'Not run.'
                break
            }

            $bicep = Resolve-AvmTool -Name 'bicep' -ModuleRoot $CandidateContext.Root -AllowPathFallback:$AllowPathFallback
            $build = Invoke-AvmProcess -FilePath $bicep.Path -Label 'bicep build' -IgnoreExitCode `
                -ArgumentList @('build', '--stdout', (Join-Path -Path $CandidateContext.Root -ChildPath 'tests' -AdditionalChildPath 'e2e', $Name, 'main.test.bicep'))
            if ($build.ExitCode -ne 0) {
                $prefix = (Get-AvmBicepTestRepositoryRoot -Context $CandidateContext) + [System.IO.Path]::DirectorySeparatorChar
                $errors = @(([string]$build.StdErr -split "`r?`n") | Where-Object { $_ -match ' : Error ' } |
                        ForEach-Object { $_.Replace($prefix, '').Replace('\', '/').Trim() } | Select-Object -First 5)
                $detail = if ($errors.Count -gt 0) { $errors -join ' ' } else { ([string]$build.StdErr).Trim() }
                & $finding 'upgrade-compile-failed' 'fail' ('The release test does not compile against the module under test: {0}' -f $detail)
                & $step 'Compile upgrade' 'Failed; nothing was deployed.'
                break
            }
            & $step 'Compile upgrade' 'Compiles.'

            $release = $null
            $tracked.Add($releaseStatePath)
            & $saveCaseState $false
            try {
                $release = Invoke-AvmBicepTestE2e -Context $ReleaseContext -CleanupStatePath $releaseStatePath @common
            }
            catch {
                & $finding 'baseline-deploy-failed' 'inconclusive' ('The release could not be deployed: {0}' -f $_.Exception.Message)
            }
            if ($null -ne $release -and $release.Status -cne 'pass') {
                $detail = Get-AvmBicepUpgradeFailure -StatePath $releaseStatePath -Issues @($release.Issues) -Cli $Cli -Policy $Policy
                & $finding 'baseline-deploy-failed' 'inconclusive' ('The release could not be deployed: {0}' -f $detail)
            }
            if ($null -eq $release -or $release.Status -cne 'pass') {
                & $step 'Deploy release' 'Failed.'
                break
            }
            & $step 'Deploy release' 'Deployed.'

            $apiVersions = @{}
            $listing = Get-AvmBicepUpgradeResourceId -StatePath $releaseStatePath -SubscriptionId $SubscriptionId -TenantId $TenantId
            foreach ($issue in $listing.Issues) {
                & $finding 'baseline-resources-incomplete' 'inconclusive' ('Could not list every resource the release deployed: {0}' -f $issue.Message)
            }
            $releaseIds = [string[]]@($listing.ResourceIds)
            $before = Get-AvmArmSnapshot -Id $releaseIds -Cli $Cli -ApiVersionCache $apiVersions -Policy $Policy
            $repeat = Get-AvmArmSnapshot -Id $releaseIds -Cli $Cli -ApiVersionCache $apiVersions -Policy $Policy
            & $step 'Read release resources' ('{0} resources, read twice.' -f $releaseIds.Count)

            $upgrade = $null
            $upgradeError = $null
            try {
                $upgrade = Invoke-AvmBicepTestE2e -Context $CandidateContext -CleanupStatePath $candidateStatePath @common
            }
            catch {
                $upgradeError = $_
            }
            if (Test-Path -LiteralPath $candidateStatePath -PathType Leaf) {
                $tracked.Add($candidateStatePath)
                if ($releaseIds.Count -gt 0) {
                    Add-AvmBicepUpgradeCleanupResource -StatePath $candidateStatePath -ResourceId $releaseIds
                }
                if ($listing.Issues.Count -eq 0) {
                    Remove-Item -LiteralPath $releaseStatePath -Force
                    $null = $tracked.Remove($releaseStatePath)
                }
                & $saveCaseState $false
            }
            if ($null -ne $upgradeError) {
                $message = $upgradeError.Exception.Message
                if ($message.Length -gt 1500) { $message = $message.Substring(0, 1500) + '...' }
                if ($message -match '^Bicep test compilation failed') {
                    & $finding 'upgrade-compile-failed' 'fail' ('The release test does not compile against the module under test: {0}' -f $message)
                    & $step 'Deploy upgrade' 'Compilation failed.'
                }
                else {
                    & $finding 'upgrade-deploy-failed' 'fail' ('The upgrade could not be deployed: {0}' -f $message)
                    & $step 'Deploy upgrade' 'Failed.'
                }
                break
            }
            if ($upgrade.Status -cne 'pass') {
                $detail = Get-AvmBicepUpgradeFailure -StatePath $candidateStatePath -Issues @($upgrade.Issues) -Cli $Cli -Policy $Policy
                & $finding 'upgrade-deploy-failed' 'fail' ('The upgrade deployment failed: {0}' -f $detail)
                & $step 'Deploy upgrade' 'Failed.'
                break
            }
            & $step 'Deploy upgrade' 'Deployed.'

            $candidateListing = Get-AvmBicepUpgradeResourceId -StatePath $candidateStatePath -SubscriptionId $SubscriptionId -TenantId $TenantId
            foreach ($issue in $candidateListing.Issues) {
                & $finding 'upgrade-resources-incomplete' 'inconclusive' ('Could not list every resource the upgrade deployed: {0}' -f $issue.Message)
            }
            $candidateIds = [string[]]@($candidateListing.ResourceIds)
            $after = Get-AvmArmSnapshot -Id $releaseIds -Cli $Cli -ApiVersionCache $apiVersions -Policy $Policy
            $ignore = @(foreach ($rule in @($Policy['ignore'])) {
                    [pscustomobject]@{ Type = [string]$rule['type']; Path = [string]$rule['path']; Reason = [string]$rule['reason'] }
                }) + @($Configuration.Ignore)
            $comparison = @(Compare-AvmArmSnapshot -Baseline $before -Repeat $repeat -After $after -VolatileProperty @($Policy['arm']['volatileProperties']) `
                    -Ignore $ignore -Require $Configuration.Require -MaxLength $Policy['reportValueMaxLength'])
            foreach ($result in $comparison) {
                switch -CaseSensitive ($result.Outcome) {
                    'deleted' {
                        $allowed = Find-AvmUpgradeAllowRule -Address $result.Id -Action 'delete' -Allow $Configuration.Allow
                        if ($allowed) { & $finding 'azure-resource-deleted' 'info' ('Deleted; allowed: {0}' -f $allowed.Reason) $result.Id }
                        else { & $finding 'azure-resource-deleted' 'fail' 'The resource no longer exists in Azure after the upgrade.' $result.Id }
                    }
                    'unreadable' {
                        & $finding 'azure-resource-unreadable' 'review' ('Could not read the resource after the upgrade: {0}' -f $result.Error) $result.Id
                    }
                    'unreadable-baseline' {
                        & $finding 'azure-resource-unreadable' 'review' ('Could not read the resource before the upgrade: {0}' -f $result.Error) $result.Id
                    }
                    'changed' {
                        foreach ($difference in $result.Differences) {
                            $message = '{0} `{1}`: {2} -> {3}' -f $difference.Kind, $difference.Path, $difference.Before, $difference.After
                            if ($difference.Reason) { $message += (' (required unchanged: {0})' -f $difference.Reason) }
                            & $finding 'azure-property-changed' $difference.Severity $message $result.Id
                        }
                    }
                }
            }
            $releaseSet = [System.Collections.Generic.HashSet[string]]::new([string[]]$releaseIds, [System.StringComparer]::OrdinalIgnoreCase)
            $candidateSet = [System.Collections.Generic.HashSet[string]]::new([string[]]$candidateIds, [System.StringComparer]::OrdinalIgnoreCase)
            $created = [string[]]@($candidateIds | Where-Object { -not $releaseSet.Contains($_) } | Sort-Object)
            foreach ($id in $created) {
                $allowed = Find-AvmUpgradeAllowRule -Address $id -Action 'create' -Allow $Configuration.Allow
                if ($allowed) { & $finding 'azure-resource-created' 'info' ('Created; allowed: {0}' -f $allowed.Reason) $id }
                else { & $finding 'azure-resource-created' 'fail' 'The upgrade created a resource the release did not have.' $id }
            }
            $dropped = [string[]]@($releaseIds | Where-Object {
                    -not $candidateSet.Contains($_) -and $after.Contains($_.ToLowerInvariant()) -and $after[$_.ToLowerInvariant()].Status -ceq 'ok'
                } | Sort-Object)
            foreach ($id in $dropped) {
                $allowed = Find-AvmUpgradeAllowRule -Address $id -Action 'delete' -Allow $Configuration.Allow
                if ($allowed) { & $finding 'azure-resource-not-redeployed' 'info' ('No longer deployed; allowed: {0}' -f $allowed.Reason) $id }
                else { & $finding 'azure-resource-not-redeployed' 'review' 'The module under test no longer deploys this resource, so it stays in Azure unmanaged.' $id }
            }
            & $step 'Azure comparison' ('{0} release resources: {1} unchanged, {2} changed, {3} deleted, {4} no longer deployed; {5} created.' -f $comparison.Count,
                @($comparison | Where-Object { $_.Outcome -ceq 'unchanged' }).Count, @($comparison | Where-Object { $_.Outcome -ceq 'changed' }).Count,
                @($comparison | Where-Object { $_.Outcome -ceq 'deleted' }).Count, $dropped.Count, $created.Count)
        } while ($false)
    }
    finally {
        # The upgrade state also records the release's resources, so it completes first; a release state
        # that remains alongside it only needs its own deployments' leftovers deleted.
        $carrier = @(@($tracked | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }) |
                Sort-Object -Property { $_ -cne $candidateStatePath })
        foreach ($statePath in $carrier) {
            $isUpgrade = $statePath -ceq $candidateStatePath
            if (-not $isUpgrade -and $carrier.Count -gt 1) {
                if ($KeepResources) { continue }
                try {
                    $resumed = Invoke-AvmBicepAzureContext -SubscriptionId $SubscriptionId -TenantId $TenantId -ScriptBlock {
                        Invoke-AvmBicepCleanup -StatePath $statePath -SubscriptionId $SubscriptionId -TenantId $TenantId -Confirm:$false
                    } -Confirm:$false
                    foreach ($issue in @(if (-not $resumed.Cleaned) { $resumed.Issues })) {
                        & $finding 'cleanup-failed' 'fail' $issue.Message
                    }
                }
                catch {
                    & $finding 'cleanup-failed' 'fail' ('Release cleanup failed: {0}' -f $_.Exception.Message)
                }
                continue
            }
            $stateContext = if ($isUpgrade) { $CandidateContext } else { $ReleaseContext }
            try {
                $completion = Invoke-AvmBicepTestE2e -Context $stateContext -Phase 'Complete' -CleanupStatePath $statePath `
                    -SubscriptionId $SubscriptionId.ToString('D') -TenantId $TenantId.ToString('D') -Location $Location `
                    -KeepResources:$KeepResources -AllowPathFallback:$AllowPathFallback -Confirm:$false
                foreach ($issue in @($completion.Issues)) {
                    if ($issue.Code -match 'cleanup-failed$') {
                        & $finding 'cleanup-failed' 'fail' $issue.Message
                    }
                    elseif ($isUpgrade -and $issue.Severity -ceq 'error' -and $issue.Code -notmatch 'deployment-failed$') {
                        & $finding 'upgrade-completion-failed' 'fail' ('After the upgrade: {0}' -f $issue.Message)
                    }
                }
                if ($isUpgrade) {
                    $failedAssertions = @($completion.AssertionResults | Where-Object { $_.Status -ceq 'fail' })
                    if ($failedAssertions.Count -gt 0) {
                        & $finding 'upgrade-assertions-failed' 'fail' ('{0} of the release test''s assertion runs failed after the upgrade.' -f $failedAssertions.Count)
                    }
                }
            }
            catch {
                & $finding 'cleanup-failed' 'fail' ('Completion and cleanup failed: {0}' -f $_.Exception.Message)
            }
        }
        if ($KeepResources) {
            & $step 'Cleanup' 'Skipped: -KeepResources.'
        }
        elseif ($carrier.Count -eq 0) {
            $cleaned = $true
            & $step 'Cleanup' 'Nothing was deployed.'
        }
        else {
            $remaining = @($carrier | Where-Object { (Read-AvmBicepCleanupState -Path $_)['status'] -cne 'Complete' })
            $cleaned = $remaining.Count -eq 0 -and @($findings | Where-Object { $_.Rule -ceq 'cleanup-failed' }).Count -eq 0
            & $step 'Cleanup' $(if ($cleaned) { 'Deleted.' } else { 'Resources may remain; see the cleanup findings.' })
        }
        & $saveCaseState $cleaned
    }
    $caseEnd = [datetime]::UtcNow
    $case = [pscustomobject][ordered]@{
        Example    = $Name
        Status     = Get-AvmUpgradeStatus -Finding $findings.ToArray()
        ReplacedBy = $null
        Superseded = $false
        Baseline   = $Tag
        Candidate  = $Candidate
        Setup      = $setup -join ' '
        Steps      = $steps.ToArray()
        Findings   = $findings.ToArray()
        Updates    = @()
        Moves      = @()
        Imports    = @()
        Forgotten  = @()
        Created    = @()
        RunId      = $runId
        Location   = $Location
        Resources  = $releaseIds
        Cleaned    = $cleaned
        Workspace  = $caseRoot
        ReportPath = $null
        StartTime  = $caseStart
        EndTime    = $caseEnd
        DurationMs = [int]([math]::Round(($caseEnd - $caseStart).TotalMilliseconds))
    }
    $case.ReportPath = Export-AvmUpgradeReport -Case $case -Directory $caseRoot -Redaction $Policy['reportRedactions']
    return $case
}

function Get-AvmBicepUpgradePolicy {
    <#
    .SYNOPSIS
        Load the packaged Bicep upgrade test policy.

    .DESCRIPTION
        Reads Resources/bicep/upgrade-policy.json, validates it against its v1
        schema and the regular expressions it carries, and caches the result
        for the session.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param()

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    if (-not (Get-Variable -Name AvmBicepUpgradePolicy -Scope Script -ErrorAction Ignore) -or
        $null -eq $script:AvmBicepUpgradePolicy) {
        $resourceRoot = Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath '..', 'Resources'
        $policyPath = Join-Path -Path $resourceRoot -ChildPath 'bicep' -AdditionalChildPath 'upgrade-policy.json'
        $schemaPath = Join-Path -Path $resourceRoot -ChildPath 'Schemas' -AdditionalChildPath 'v1', 'bicep-upgrade-policy.schema.json'
        $json = [System.IO.File]::ReadAllText($policyPath)
        if (-not (Test-Json -Json $json -SchemaFile $schemaPath -ErrorAction SilentlyContinue)) {
            throw [AvmConfigurationException]::new("The packaged Bicep upgrade test policy is invalid: $policyPath")
        }
        $policy = ConvertFrom-Json -InputObject $json -AsHashtable
        $patterns = @($policy['arm']['notFoundPattern']) + @($policy['reportRedactions'] | ForEach-Object { $_['pattern'] })
        foreach ($pattern in $patterns) {
            try {
                $null = [regex]::new($pattern, [System.Text.RegularExpressions.RegexOptions]::None, [timespan]::FromSeconds(1))
            }
            catch {
                throw [AvmConfigurationException]::new("The packaged Bicep upgrade test policy contains an invalid pattern: $policyPath")
            }
        }
        $script:AvmBicepUpgradePolicy = $policy
    }
    return $script:AvmBicepUpgradePolicy
}

function Get-AvmBicepUpgradeEnvironment {
    <#
    .SYNOPSIS
        Read the resource overrides a test environment applies to Bicep test templates.

    .DESCRIPTION
        Reads the policy's environment file from -Path, or from the directory
        named by the AVM_UPGRADE_TEST_ENVIRONMENT variable, so one environment
        directory serves Terraform and Bicep. Returns $null when there is no
        environment directory or it has no Bicep file.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [string] $Path,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Policy
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $directory = $Path
    if (-not $directory) {
        $directory = [Environment]::GetEnvironmentVariable((Get-AvmTerraformUpgradePolicy)['environmentVariable'])
    }
    if ([string]::IsNullOrWhiteSpace($directory)) { return $null }
    $directory = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($directory)
    if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
        throw [AvmConfigurationException]::new("The upgrade test environment directory does not exist: $directory")
    }
    $file = Join-Path -Path $directory -ChildPath $Policy['environmentFile']
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
        Write-AvmLog ("upgrade: {0} has no {1}; Bicep test templates are deployed as written." -f $directory, $Policy['environmentFile']) -Level Warning
        return $null
    }
    $schemaPath = Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath '..', 'Resources', 'Schemas', 'v1', 'bicep-upgrade-environment.schema.json'
    $json = [System.IO.File]::ReadAllText($file)
    $schemaErrors = $null
    if (-not (Test-Json -Json $json -SchemaFile $schemaPath -ErrorVariable schemaErrors -ErrorAction SilentlyContinue)) {
        $detail = (@($schemaErrors) | Select-Object -First 3 | ForEach-Object { $_.ToString() }) -join ' '
        throw [AvmConfigurationException]::new("Invalid upgrade test environment '$file'. $detail")
    }
    $document = ConvertFrom-Json -InputObject $json -AsHashtable
    return [pscustomobject][ordered]@{
        Path              = $file
        ResourceOverrides = [System.Collections.IDictionary[]]@($document['resourceOverrides'])
    }
}

function Resolve-AvmBicepUpgradeBaseline {
    <#
    .SYNOPSIS
        Choose the release tag of a registry module to upgrade from.

    .DESCRIPTION
        Registry release tags are named '<module path>/<version>'. Returns the
        tag of -Requested, or of the newest release that is not the checked-out
        commit, or $null when the module has no release. When no tag of the
        module is present, as in shallow CI checkouts, they are fetched from
        origin first.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string] $RepositoryRoot,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $GitPath,
        [string] $Requested
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $gitOptions = @{ Root = $RepositoryRoot; GitPath = $GitPath }
    $git = {
        param([string[]] $Argument, [switch] $Network)
        Invoke-AvmTerraformUpgradeGit @gitOptions -Argument $Argument -Network:$Network
    }
    $pattern = '^{0}/(?<major>0|[1-9][0-9]*)\.(?<minor>0|[1-9][0-9]*)\.(?<patch>0|[1-9][0-9]*)$' -f [regex]::Escape($ModulePath)
    $list = {
        $output = & $git @('for-each-ref', '--format=%(refname:strip=2)|%(objectname)|%(*objectname)', "refs/tags/$ModulePath")
        if ($output.ExitCode -ne 0) {
            throw [AvmConfigurationException]::new("Cannot list release tags in '$RepositoryRoot': $(([string]$output.StdErr).Trim())")
        }
        foreach ($line in ([string]$output.StdOut -split "`r?`n")) {
            $parts = $line.Split('|')
            if ($parts.Count -ne 3 -or $parts[0] -cnotmatch $pattern) { continue }
            [pscustomobject]@{
                Name    = $parts[0]
                Version = [version]::new([int]$Matches['major'], [int]$Matches['minor'], [int]$Matches['patch'])
                Commit  = if ($parts[2]) { $parts[2] } else { $parts[1] }
            }
        }
    }
    $fetch = {
        param([string] $RefSpec)
        $arguments = [System.Collections.Generic.List[string]]::new([string[]]@('fetch', '--no-tags'))
        if (([string](& $git @('rev-parse', '--is-shallow-repository')).StdOut).Trim() -ceq 'true') { $arguments.Add('--depth=1') }
        $arguments.AddRange([string[]]@('origin', $RefSpec))
        $null = & $git $arguments.ToArray() -Network
    }
    $tags = @(& $list)
    $name = if ($Requested) { '{0}/{1}' -f $ModulePath, $Requested.TrimStart('v') } else { $null }
    if ($tags.Count -eq 0 -or ($name -and @($tags | Where-Object { $_.Name -ceq $name }).Count -eq 0)) {
        & $fetch $(if ($name) { "+refs/tags/${name}:refs/tags/$name" } else { "+refs/tags/${ModulePath}/*:refs/tags/${ModulePath}/*" })
        $tags = @(& $list)
    }
    if ($name) {
        $match = @($tags | Where-Object { $_.Name -ceq $name })
        if ($match.Count -eq 0) {
            throw [AvmConfigurationException]::new("Baseline release '$name' does not exist locally or on origin.")
        }
        return $match[0].Name
    }
    $head = ([string](& $git @('rev-parse', 'HEAD')).StdOut).Trim()
    $chosen = @($tags | Where-Object { $_.Commit -cne $head } | Sort-Object -Property Version -Descending)
    if ($chosen.Count -gt 0) { return $chosen[0].Name }
}

function Export-AvmBicepUpgradeRelease {
    <#
    .SYNOPSIS
        Write the release copy of a registry module that the upgrade test deploys.

    .DESCRIPTION
        Lays out an empty directory like the repository: the module directory
        and the shared test paths as they were at the release tag, and the
        repository's current root files, which hold bicepconfig.json and the
        test subscription, feature and provider lists that older releases
        may predate.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $RepositoryRoot,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $Tag,
        [Parameter(Mandatory)] [string] $Destination,
        [Parameter(Mandatory)] [string] $GitPath,
        [AllowEmptyCollection()] [string[]] $SharedPath = @()
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $null = New-Item -ItemType Directory -Path $Destination -Force
    foreach ($file in @(Get-ChildItem -LiteralPath $RepositoryRoot -File -Force)) {
        if ($file.Name -ceq '.git' -or ($file.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { continue }
        Copy-Item -LiteralPath $file.FullName -Destination (Join-Path $Destination $file.Name)
    }
    $paths = [System.Collections.Generic.List[string]]::new()
    $paths.Add($ModulePath)
    foreach ($shared in $SharedPath) {
        $probe = Invoke-AvmProcess -FilePath $GitPath -WorkingDirectory $RepositoryRoot `
            -ArgumentList @('ls-tree', '--name-only', $Tag, '--', $shared) -Label 'git ls-tree' -IgnoreExitCode
        if ($probe.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace([string]$probe.StdOut)) { $paths.Add($shared) }
    }
    $archive = Join-Path ([System.IO.Path]::GetTempPath()) ('avm-upgrade-' + [guid]::NewGuid().ToString('N') + '.tar')
    try {
        $null = Invoke-AvmProcess -FilePath $GitPath -WorkingDirectory $RepositoryRoot `
            -ArgumentList (@('archive', '--format=tar', "--output=$archive", $Tag, '--') + $paths.ToArray()) -Label "git archive $Tag"
        [System.Formats.Tar.TarFile]::ExtractToDirectory($archive, $Destination, $true)
    }
    finally {
        Remove-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue
    }
}

function Copy-AvmBicepUpgradeCandidate {
    <#
    .SYNOPSIS
        Copy the release copy and swap in the module under test, keeping the release's tests.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $ReleaseRoot,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $ModuleRoot,
        [Parameter(Mandatory)] [string] $Destination
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    Copy-Item -LiteralPath $ReleaseRoot -Destination $Destination -Recurse
    $target = Join-Path $Destination $ModulePath
    foreach ($item in @(Get-ChildItem -LiteralPath $target -Force)) {
        if ($item.Name -ceq 'tests') { continue }
        Remove-Item -LiteralPath $item.FullName -Recurse -Force -ProgressAction SilentlyContinue
    }
    foreach ($item in @(Get-ChildItem -LiteralPath $ModuleRoot -Force)) {
        if ($item.Name -ceq 'tests' -or $item.Name -ceq '.git') { continue }
        Copy-Item -LiteralPath $item.FullName -Destination $target -Recurse -Force
    }
}

function Select-AvmBicepUpgradeCase {
    <#
    .SYNOPSIS
        Choose the release e2e tests an upgrade test deploys.

    .DESCRIPTION
        Explicit -Example names win, then the module configuration's
        examples. Otherwise the first test in the policy's preference order
        that the release has runs, or the first test by name.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $Available,
        [AllowEmptyCollection()] [string[]] $Example = @(),
        [Parameter(Mandatory)] [pscustomobject] $Configuration,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Policy,
        [Parameter(Mandatory)] [string] $Tag
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $requested = [string[]]@(if ($Example.Count -gt 0) { $Example } else { $Configuration.Examples })
    if ($requested.Count -gt 0) {
        foreach ($name in $requested) {
            if ($Available -cnotcontains $name) {
                throw [AvmConfigurationException]::new("Release $Tag has no e2e test 'tests/e2e/$name'.")
            }
        }
        return [string[]]@($requested | Select-Object -Unique)
    }
    $eligible = [string[]]@($Available | Where-Object { $Configuration.ExcludeExamples -cnotcontains $_ } | Sort-Object)
    foreach ($preferred in $Policy['selection']['casePreference']) {
        if ($eligible -ccontains $preferred) { return [string[]]@($preferred) }
    }
    return [string[]]@($eligible | Select-Object -First 1)
}

function Get-AvmBicepUpgradeCaseInput {
    <#
    .SYNOPSIS
        Read a Bicep e2e test's target scope and pin its non-deterministic defaults.

    .DESCRIPTION
        Bicep evaluates newGuid() and utcNow() parameter defaults again on
        every deployment, so the release and the upgrade would receive
        different values, such as a new administrator password. Parameters
        whose default is exactly one of those calls get one value here for
        both deployments; other parameters whose default calls them are
        returned as Unpinned.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $text = [System.IO.File]::ReadAllText($Path)
    $scope = if ($text -cmatch "(?m)^\s*targetScope\s*=\s*'(?<scope>[A-Za-z]+)'") { $Matches['scope'] } else { 'resourceGroup' }
    $pinned = @{}
    $unpinned = [System.Collections.Generic.List[string]]::new()
    $declarations = [regex]::Matches($text, '(?m)^[ \t]*param[ \t]+(?<name>[A-Za-z_][A-Za-z0-9_]*)[ \t]+string[ \t]*=[ \t]*(?<value>[^\r\n]*?)[ \t]*(?://[^\r\n]*)?\r?$')
    foreach ($declaration in $declarations) {
        $name = $declaration.Groups['name'].Value
        $value = $declaration.Groups['value'].Value
        if ($value -ceq 'newGuid()') {
            $pinned[$name] = [guid]::NewGuid().ToString()
        }
        elseif ($value -cmatch "^utcNow\((?:'(?<format>[^']*)')?\)$") {
            $format = if ($Matches['format']) { $Matches['format'] } else { 'yyyyMMddTHHmmssZ' }
            $pinned[$name] = [datetime]::UtcNow.ToString($format, [cultureinfo]::InvariantCulture)
        }
        elseif ($value -cmatch '\b(?:newGuid|utcNow)\(') {
            $unpinned.Add($name)
        }
    }
    return [pscustomobject][ordered]@{
        Scope    = $scope
        Pinned   = $pinned
        Unpinned = [string[]]$unpinned.ToArray()
    }
}

function Get-AvmBicepUpgradeResourceId {
    <#
    .SYNOPSIS
        List the resources the deployments in a Bicep cleanup state deployed.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $StatePath,
        [Parameter(Mandatory)] [guid] $SubscriptionId,
        [Parameter(Mandatory)] [guid] $TenantId
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $deploymentIds = [string[]]@((Read-AvmBicepCleanupState -Path $StatePath)['deployments'] | ForEach-Object { $_['id'] })
    if ($deploymentIds.Count -eq 0) {
        return [pscustomobject]@{ ResourceIds = [string[]]@(); Issues = @() }
    }
    $target = Invoke-AvmBicepAzureContext -SubscriptionId $SubscriptionId -TenantId $TenantId -ScriptBlock {
        Get-AvmBicepDeploymentCleanupTarget -DeploymentIds $deploymentIds -SearchRetryLimit 3 -SearchRetryInterval 10
    } -Confirm:$false
    return [pscustomobject]@{
        ResourceIds = [string[]]@($target.ResourceIds | Sort-Object -Unique)
        Issues      = @($target.Issues)
    }
}

function Add-AvmBicepUpgradeCleanupResource {
    <#
    .SYNOPSIS
        Record resources in a Bicep cleanup state so its cleanup deletes them too.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [string] $StatePath,
        [Parameter(Mandatory)] [string[]] $ResourceId
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    if (-not $PSCmdlet.ShouldProcess($StatePath, 'Record release resources for cleanup')) { return }
    $state = Read-AvmBicepCleanupState -Path $StatePath
    $state['resources'] = @(Get-AvmBicepCleanupResourceRecord -Existing @($state['resources']) -ResourceIds $ResourceId)
    Save-AvmBicepCleanupState -State $state -Path $StatePath -Confirm:$false
}

function Get-AvmBicepUpgradeFailure {
    <#
    .SYNOPSIS
        Describe why a recorded Bicep test deployment failed.

    .DESCRIPTION
        Reads the last recorded deployment's error and the status messages of
        its failed operations, following failed nested deployments, and
        returns the specific Azure error codes with their messages rather than
        the generic ones that wrap them. Falls back to the e2e issues when the
        deployment was never submitted.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string] $StatePath,
        [AllowEmptyCollection()] [object[]] $Issues = @(),
        [Parameter(Mandatory)] [object] $Cli,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Policy
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $fallback = (@($Issues | ForEach-Object { $_.Message }) -join ' ')
    if (-not (Test-Path -LiteralPath $StatePath -PathType Leaf)) { return $fallback }
    $deployments = @((Read-AvmBicepCleanupState -Path $StatePath)['deployments'])
    if ($deployments.Count -eq 0) { return $fallback }
    $request = @{ Cli = $Cli; Method = 'get'; Policy = $Policy }
    $read = {
        param([string] $Path)
        $response = Invoke-AvmArmRequest @request `
            -Url ('{0}{1}?api-version={2}' -f $Policy['arm']['endpoint'], $Path, $Policy['arm']['deploymentApiVersion'])
        if ($response.Status -ceq 'ok' -and $response.Body -is [System.Collections.IDictionary]) { $response.Body }
    }
    $nodes = [System.Collections.Generic.List[object]]::new()
    $root = & $read $deployments[-1]['id']
    if ($null -ne $root -and $root['properties'] -is [System.Collections.IDictionary]) { $nodes.Add($root['properties']['error']) }
    $pending = [System.Collections.Generic.Queue[string]]::new()
    $pending.Enqueue($deployments[-1]['id'])
    $visited = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    while ($pending.Count -gt 0 -and $visited.Count -lt 20) {
        $current = $pending.Dequeue()
        if (-not $visited.Add($current)) { continue }
        $page = & $read ($current + '/operations')
        foreach ($operation in @(if ($null -ne $page) { $page['value'] })) {
            if ($operation -isnot [System.Collections.IDictionary] -or $operation['properties'] -isnot [System.Collections.IDictionary] -or
                $operation['properties']['provisioningState'] -cne 'Failed') { continue }
            $status = $operation['properties']['statusMessage']
            if ($status -is [string]) {
                try { $status = ConvertFrom-Json -InputObject $status -AsHashtable -ErrorAction Stop } catch { $status = @{ message = $status } }
            }
            if ($null -ne $status) { $nodes.Add($status) }
            $target = $operation['properties']['targetResource']
            if ($target -is [System.Collections.IDictionary] -and $target['id'] -is [string] -and
                $target['resourceType'] -ieq 'Microsoft.Resources/deployments') {
                $pending.Enqueue($target['id'])
            }
        }
    }
    $errors = [System.Collections.Generic.List[object]]::new()
    $collect = {
        param($Node, [int] $Depth)
        if ($Depth -gt 12) { return }
        if ($Node -is [System.Collections.IDictionary]) {
            if ($Node['code'] -is [string]) {
                $errors.Add([pscustomobject]@{ Code = $Node['code']; Message = [string]$Node['message'] })
            }
            $message = $Node['message']
            if ($message -is [string] -and $message.TrimStart().StartsWith('{')) {
                try { & $collect (ConvertFrom-Json -InputObject $message -AsHashtable -ErrorAction Stop) ($Depth + 1) } catch { $null = $_ }
            }
            foreach ($key in @($Node.Keys)) {
                if ($key -cne 'message') { & $collect $Node[$key] ($Depth + 1) }
            }
        }
        elseif ($Node -is [System.Collections.IEnumerable] -and $Node -isnot [string]) {
            foreach ($item in $Node) { & $collect $item ($Depth + 1) }
        }
    }
    foreach ($node in $nodes) { & $collect $node 0 }
    $generic = @($Policy['genericErrorCodes'])
    $specific = @($errors | Where-Object { $generic -cnotcontains $_.Code })
    $chosen = if ($specific.Count -gt 0) { $specific } else { @($errors) }
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $parts = foreach ($entry in $chosen) {
        if (-not $seen.Add($entry.Code)) { continue }
        $text = ($entry.Message -replace '\s+', ' ').Trim()
        if ($text.Length -gt 300) { $text = $text.Substring(0, 300) + '...' }
        if ($text) { '{0}: {1}' -f $entry.Code, $text } else { $entry.Code }
    }
    if (@($parts).Count -eq 0) { return $fallback }
    return (@($parts) -join ' ')
}

function Get-AvmBicepUpgradeAzureTarget {
    <#
    .SYNOPSIS
        Return the subscription and tenant of the active Azure PowerShell context.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $context = Get-AzContext -ErrorAction Stop
    $subscription = [guid]::Empty
    $tenant = [guid]::Empty
    $subscriptionText = [string](Get-AvmPropertyValue -InputObject (Get-AvmPropertyValue -InputObject $context -Name 'Subscription') -Name 'Id')
    $tenantText = [string](Get-AvmPropertyValue -InputObject (Get-AvmPropertyValue -InputObject $context -Name 'Tenant') -Name 'Id')
    if (-not [guid]::TryParse($subscriptionText, [ref]$subscription) -or $subscription -eq [guid]::Empty -or
        -not [guid]::TryParse($tenantText, [ref]$tenant) -or $tenant -eq [guid]::Empty) {
        throw [AvmConfigurationException]::new('Upgrade tests need an authenticated Azure PowerShell context with a selected subscription. Run Connect-AzAccount.')
    }
    return [pscustomobject]@{ SubscriptionId = $subscription; TenantId = $tenant }
}

function Get-AvmBicepUpgradeCandidateLabel {
    <#
    .SYNOPSIS
        Describe the module under test: commit, plus local changes to the module.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string] $RepositoryRoot,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $GitPath
    )

    $head = Invoke-AvmProcess -FilePath $GitPath -WorkingDirectory $RepositoryRoot -ArgumentList @('rev-parse', '--short', 'HEAD') -Label 'git rev-parse' -IgnoreExitCode
    $status = Invoke-AvmProcess -FilePath $GitPath -WorkingDirectory $RepositoryRoot -ArgumentList @('status', '--porcelain', '--', $ModulePath) -Label 'git status' -IgnoreExitCode
    $label = if ($head.ExitCode -eq 0) { ([string]$head.StdOut).Trim() } else { 'working tree' }
    if ($status.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace([string]$status.StdOut)) { $label += ' + local changes' }
    return $label
}

function Invoke-AvmBicepUpgradeCleanup {
    <#
    .SYNOPSIS
        Delete what an interrupted Bicep upgrade test left in Azure.

    .DESCRIPTION
        Resumes cleanup of every e2e state that a test case in the workspace
        still tracks, without running authored test scripts. Status is
        'fail' when resources may remain.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $Workspace,
        [Parameter(Mandatory)] [datetime] $StartTime
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $issues = [System.Collections.Generic.List[object]]::new()
    $caseStates = @(Get-ChildItem -LiteralPath $Workspace -Directory -ErrorAction SilentlyContinue |
            ForEach-Object { Join-Path $_.FullName 'case-state.json' } | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf })
    $processed = 0
    $azPath = $null
    if ($caseStates.Count -gt 0) {
        Assert-AvmBicepAzureDependency
        $azPath = (Get-Command -Name az -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    }
    foreach ($caseStatePath in $caseStates) {
        $caseState = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($caseStatePath)) -AsHashtable
        if ($caseState['Cleaned']) { continue }
        $processed++
        $caseSubscription = [guid]$caseState['SubscriptionId']
        $caseTenant = [guid]$caseState['TenantId']
        $complete = $true
        foreach ($resumePath in @($caseState['StatePaths'])) {
            if (-not (Test-Path -LiteralPath $resumePath -PathType Leaf)) { continue }
            try {
                $result = Invoke-AvmBicepAzureContext -SubscriptionId $caseSubscription -TenantId $caseTenant -ScriptBlock {
                    Assert-AvmBicepAzureIdentity -AzPath $azPath -SubscriptionId $caseSubscription -TenantId $caseTenant
                    Invoke-AvmBicepCleanup -StatePath $resumePath -SubscriptionId $caseSubscription -TenantId $caseTenant -Confirm:$false
                } -Confirm:$false
                if (-not $result.Cleaned) {
                    $complete = $false
                    foreach ($issue in $result.Issues) {
                        $issues.Add((New-AvmE2eIssue -File ('tests/e2e/{0}' -f $caseState['Case']) -Severity 'error' -Message $issue.Message))
                    }
                }
            }
            catch {
                $complete = $false
                $issues.Add((New-AvmE2eIssue -File ('tests/e2e/{0}' -f $caseState['Case']) -Severity 'error' -Message $_.Exception.Message))
            }
        }
        $caseState['Cleaned'] = $complete
        [System.IO.File]::WriteAllText($caseStatePath, (ConvertTo-Json -InputObject $caseState -Depth 4) + "`n", [System.Text.UTF8Encoding]::new($false))
    }
    $end = [datetime]::UtcNow
    return [pscustomobject][ordered]@{
        Engine         = 'bicep'
        Status         = if ($issues.Count -gt 0) { 'fail' } else { 'pass' }
        FilesProcessed = $processed
        Issues         = $issues.ToArray()
        Workspace      = $Workspace
        StartTime      = $StartTime
        EndTime        = $end
        DurationMs     = [int]([math]::Round(($end - $StartTime).TotalMilliseconds))
    }
}
