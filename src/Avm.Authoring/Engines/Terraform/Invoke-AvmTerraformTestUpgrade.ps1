function Invoke-AvmTerraformTestUpgrade {
    <#
    .SYNOPSIS
        Run the Terraform upgrade test tier: deploy the latest release's
        examples, upgrade them to the working tree and report what changed.

    .DESCRIPTION
        Engine implementation behind Invoke-AvmTestUpgrade.

        1. Resolves the baseline release tag and exports that release.
        2. Chooses the release examples that together exercise every
           interface, child collection and submodule the examples use, unless
           the module configuration or -Example names them.
        3. For each example, in a workspace holding a copy of the release:
           injects a lock and role assignments the release supports, applies
           the test environment's MaPoTF overrides, runs the release's
           pre.ps1, deploys with the e2e retry policy, records the noise floor
           and reads every Azure resource twice.
        4. Replaces the module code with the working tree, keeping the example
           and its state, reports provider versions that init -upgrade moves,
           then applies only the call-site changes the new module requires and
           any MaPoTF overrides under tests/upgrade/<example>.
        5. Plans, applies, plans again and, when the module has a migration
           flag, plans once more without it. Reads Azure again and compares.
        6. Makes a day-2 change in one apply: adds a tag and assigns a role
           to an identity created in the same apply, plus any changes under
           tests/upgrade/<example>/day2, and reports any part it skipped.
           Then applies any forced replacement under
           tests/upgrade/<example>/replace. Each must apply and leave the
           next plan clean.
        7. Destroys through the new module, deleting the run's resource groups
           if that fails, then runs post.ps1 and writes the reports.

        When an automatically chosen example's baseline cannot be deployed,
        the release example sharing most of its features runs in its place.
        Each case records its progress in case-state.json so -Cleanup can
        destroy what an interrupted run left behind.

        Hard rules fail the test: destroying, replacing or newly creating an
        Azure resource, a failed upgrade plan or apply, changes in the second
        plan, a deleted Azure resource, a failed day-2 change and a failed
        destroy. Azure property changes are reported for review unless the
        module requires them to be unchanged. A release that cannot be
        deployed makes the result inconclusive.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject], [string])]
    param(
        [Parameter(Mandatory)]
        $Context,

        [switch] $AllowPathFallback,

        [AllowEmptyCollection()]
        [string[]] $Example = @(),

        [switch] $List,

        [string] $Baseline,

        [string] $WorkspacePath,

        [string] $EnvironmentPath,

        [switch] $KeepResources,

        [switch] $Cleanup,

        [ValidateRange(0, 10)]
        [int] $MaxRetry = 2
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    if ($Context.Ecosystem -ne 'terraform') {
        throw [System.ArgumentException]::new(
            "Invoke-AvmTerraformTestUpgrade requires a terraform context (got Ecosystem='$($Context.Ecosystem)').")
    }

    $runStart = [datetime]::UtcNow
    $policy = Get-AvmTerraformUpgradePolicy
    $workspace = if ($WorkspacePath) {
        [System.IO.Path]::TrimEndingDirectorySeparator($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($WorkspacePath))
    }
    else {
        Join-Path (Get-AvmFolder -Kind Temp) ('avm-upgrade-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    }
    if ($Cleanup) {
        if (-not $WorkspacePath) {
            throw [AvmConfigurationException]::new('Cleanup needs the workspace of the interrupted run: pass -WorkspacePath.')
        }
        if (-not $PSCmdlet.ShouldProcess($workspace, 'Destroy resources left by an interrupted upgrade test')) { return }
        $cleanupTool = Resolve-AvmTool -Name 'terraform' -ModuleRoot $Context.Root -AllowPathFallback:$AllowPathFallback
        return Invoke-AvmTerraformUpgradeCleanup -Workspace $workspace -TerraformPath $cleanupTool.Path `
            -Cli (Resolve-AvmAzureCli) -Policy $policy -ModulePath $Context.Root -StartTime $runStart
    }
    $configuration = Get-AvmUpgradeTestConfiguration -Root $Context.Root
    $skipped = {
        param([string] $Reason)
        Write-AvmLog $Reason -Level Warning
        $now = [datetime]::UtcNow
        [pscustomobject][ordered]@{
            Engine         = 'terraform'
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
        return & $skipped ('Upgrade tests are skipped by {0}: {1}' -f $policy['moduleConfigurationPath'], $configuration.Skip)
    }

    $git = Get-Command -Name git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $git) {
        throw [AvmToolException]::new('git is required to export the baseline release. Install git and retry.')
    }
    $mapotf = Resolve-AvmTool -Name 'mapotf' -ModuleRoot $Context.Root -AllowPathFallback:$AllowPathFallback
    $requested = if ($Baseline) { $Baseline } else { $configuration.Baseline }
    $tagPrefix = if ($Context.Kind -ceq 'terraform-monorepo-module') { (Get-AvmTerraformMonorepoModule -Path $Context.Root).ModulePath + '/' } else { '' }
    $tag = Resolve-AvmTerraformUpgradeBaseline -Root $Context.Root -GitPath $git.Source -Requested $requested -TagPrefix $tagPrefix
    if (-not $tag) {
        if ($List) { return '[]' }
        return & $skipped 'The module has no release to upgrade from.'
    }

    if (-not $List -and $WorkspacePath) {
        $leftover = [string[]]@(
            foreach ($statePath in @(Get-ChildItem -LiteralPath $workspace -Directory -ErrorAction SilentlyContinue | ForEach-Object { Join-Path $_.FullName 'case-state.json' })) {
                if (-not (Test-Path -LiteralPath $statePath -PathType Leaf)) { continue }
                $state = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($statePath)) -AsHashtable
                if (-not $state['Destroyed']) { 'examples/{0}' -f $state['Example'] }
            }
        )
        if ($leftover.Count -gt 0) {
            throw [AvmConfigurationException]::new(("The workspace '{0}' holds state for {1}, which an earlier run did not destroy. Run 'avm test upgrade --cleanup --workspace-path {0}' first, or use another workspace." -f $workspace, ($leftover -join ', ')))
        }
    }
    $releaseRoot = Join-Path $workspace 'release'
    if (Test-Path -LiteralPath $releaseRoot) { Remove-Item -LiteralPath $releaseRoot -Recurse -Force -ProgressAction SilentlyContinue }
    Export-AvmTerraformUpgradeTree -Root $Context.Root -GitPath $git.Source -Revision $tag -Destination $releaseRoot
    $selection = Get-AvmTerraformUpgradeSelection -ReleaseRoot $releaseRoot -MapotfPath $mapotf.Path -Policy $policy -Configuration $configuration
    $names = [string[]]@(
        if ($Example.Count -gt 0) {
            Select-AvmTerraformE2eExample -Example @(Get-AvmTerraformE2eExample -Root $releaseRoot) -Selector $Example | ForEach-Object Name
        }
        else {
            $selection.Selected
        }
    )

    if ($List) {
        if (-not $WorkspacePath) { Remove-Item -LiteralPath $workspace -Recurse -Force -ErrorAction SilentlyContinue -ProgressAction SilentlyContinue }
        return ('[{0}]' -f (($names | ForEach-Object { ConvertTo-Json -InputObject $_ -Compress }) -join ','))
    }
    if ($names.Count -eq 0) {
        return & $skipped ("Release $tag has no runnable examples.")
    }
    $environment = Get-AvmTerraformUpgradeEnvironment -Path $EnvironmentPath -Policy $policy

    Write-AvmLog ('upgrade: baseline {0}; examples {1} ({2} selection); workspace {3}' -f $tag, ($names -join ', '), $selection.Mode, $workspace) -Level Info
    foreach ($candidate in $selection.Examples) {
        Write-AvmLog ('upgrade: release example {0} exercises: {1}' -f $candidate.Name, $(if ($candidate.Keys.Count) { $candidate.Keys -join ', ' } else { '(no interfaces, child collections or submodules)' })) -Level Verbose
    }

    $terraform = Resolve-AvmTool -Name 'terraform' -ModuleRoot $Context.Root -AllowPathFallback:$AllowPathFallback
    if (-not $PSCmdlet.ShouldProcess($Context.Root, "Deploy release $tag examples ($($names -join ', ')) to Azure and upgrade them")) {
        return
    }
    $cli = Resolve-AvmAzureCli
    $principalId = Get-AvmAzurePrincipalObjectId -Cli $cli -Policy $policy
    $candidateLabel = Get-AvmTerraformUpgradeCandidateLabel -Root $Context.Root -GitPath $git.Source -Workspace $workspace

    $fallbackAllowed = $Example.Count -eq 0 -and $configuration.Examples.Count -eq 0
    $queue = [System.Collections.Generic.Queue[object]]::new()
    foreach ($name in $names) { $queue.Enqueue([pscustomobject]@{ Name = $name; Depth = 0; Note = $null }) }
    $tried = [System.Collections.Generic.List[string]]::new()
    $cases = [System.Collections.Generic.List[object]]::new()
    $index = 0
    while ($queue.Count -gt 0) {
        $item = $queue.Dequeue()
        $tried.Add($item.Name)
        $index++
        $exampleInfo = $selection.Examples | Where-Object { $_.Name -ceq $item.Name } | Select-Object -First 1
        $case = Invoke-AvmTerraformUpgradeCase -Context $Context -Example $exampleInfo -Index $index -Selection $selection -Tag $tag `
            -Candidate $candidateLabel -Workspace $workspace -ReleaseRoot $releaseRoot -TerraformPath $terraform.Path `
            -MapotfPath $mapotf.Path -Cli $cli -PrincipalId $principalId -Policy $policy -Environment $environment `
            -Configuration $configuration -Note $item.Note -KeepResources:$KeepResources -MaxRetry $MaxRetry
        $cases.Add($case)
        $blocking = @($case.Findings | Where-Object { $_.Severity -ceq 'inconclusive' -and $policy['selectionFallback']['rules'] -ccontains $_.Rule })
        if (-not $fallbackAllowed -or $case.Status -cne 'inconclusive' -or $blocking.Count -eq 0 -or
            $item.Depth -ge $policy['selectionFallback']['attempts']) {
            continue
        }
        $pending = @($queue.ToArray() | ForEach-Object Name)
        $alternate = Select-AvmTerraformUpgradeAlternate -Candidate $selection.Examples -Failed $exampleInfo `
            -Exclude (@($tried) + $pending + $configuration.ExcludeExamples)
        if ($null -eq $alternate) { continue }
        $case.Superseded = $true
        $case.ReplacedBy = $alternate.Name
        $null = Export-AvmUpgradeReport -Case $case -Directory $case.Workspace -Redaction $policy['reportRedactions']
        $reason = '{0} ({1})' -f $blocking[0].Rule, $blocking[0].Message
        if ($reason.Length -gt 400) { $reason = $reason.Substring(0, 400) + '...' }
        $lost = [string[]]@($exampleInfo.Keys | Where-Object { $alternate.Keys -cnotcontains $_ })
        $note = 'Runs instead of {0}, whose baseline was inconclusive: {1}' -f $item.Name, $reason
        if ($lost.Count) { $note += (' This example does not exercise: {0}.' -f ($lost -join ', ')) }
        Write-AvmLog ('upgrade: {0} was inconclusive; trying {1} instead' -f $item.Name, $alternate.Name) -Level Warning
        $queue.Enqueue([pscustomobject]@{ Name = $alternate.Name; Depth = $item.Depth + 1; Note = $note })
    }
    $cases = $cases.ToArray()
    $counted = @($cases | Where-Object { -not $_.Superseded })

    $issues = foreach ($case in $cases) {
        if ($case.Superseded) {
            New-AvmE2eIssue -File ('examples/{0}' -f $case.Example) -Severity 'warning' -Message ('Inconclusive; examples/{0} ran in its place.' -f $case.ReplacedBy)
        }
        foreach ($finding in $case.Findings) {
            if ($finding.Severity -ceq 'info') { continue }
            $location = if ($finding.Address) { $finding.Address + ': ' } elseif ($finding.ResourceId) { $finding.ResourceId + ': ' } else { '' }
            $severity = if ($finding.Severity -ceq 'fail' -and -not $case.Superseded) { 'error' } else { 'warning' }
            New-AvmE2eIssue -File ('examples/{0}' -f $case.Example) -Severity $severity -Message ('[{0}] {1}{2}' -f $finding.Rule, $location, $finding.Message)
        }
        $statePath = Join-Path $case.Workspace 'case-state.json'
        if (-not $KeepResources -and (Test-Path -LiteralPath $statePath -PathType Leaf) -and
            -not (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($statePath)) -AsHashtable)['Destroyed']) {
            New-AvmE2eIssue -File ('examples/{0}' -f $case.Example) -Severity 'warning' `
                -Message ("Resources may remain in Azure. Run 'avm test upgrade --cleanup --workspace-path {0}'." -f $workspace)
        }
    }
    $allFindings = @($counted | ForEach-Object { $_.Findings })
    $runEnd = [datetime]::UtcNow
    return [pscustomobject][ordered]@{
        Engine         = 'terraform'
        Tool           = ('{0}/{1}' -f $terraform.Name, $terraform.Version)
        ToolPath       = $terraform.Path
        ToolSource     = $terraform.Source
        Status         = Get-AvmUpgradeStatus -Finding $allFindings
        FilesProcessed = $counted.Count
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

function Invoke-AvmTerraformUpgradeCase {
    <#
    .SYNOPSIS
        Run one example through baseline, upgrade, comparison and cleanup.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] [pscustomobject] $Example,
        [Parameter(Mandatory)] [int] $Index,
        [Parameter(Mandatory)] [pscustomobject] $Selection,
        [Parameter(Mandatory)] [string] $Tag,
        [Parameter(Mandatory)] [string] $Candidate,
        [Parameter(Mandatory)] [string] $Workspace,
        [Parameter(Mandatory)] [string] $ReleaseRoot,
        [Parameter(Mandatory)] [string] $TerraformPath,
        [Parameter(Mandatory)] [string] $MapotfPath,
        [Parameter(Mandatory)] [object] $Cli,
        [Parameter(Mandatory)] [string] $PrincipalId,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Policy,
        [Parameter(Mandatory)] [pscustomobject] $Configuration,
        [AllowNull()] [object] $Environment,
        [string] $Note,
        [switch] $KeepResources,
        [int] $MaxRetry = 2
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $caseStart = [datetime]::UtcNow
    $steps = [System.Collections.Generic.List[object]]::new()
    $findings = [System.Collections.Generic.List[object]]::new()
    $step = { param([string] $Name, [string] $Result) $steps.Add([pscustomobject][ordered]@{ Step = $Name; Result = $Result }) }
    $finding = {
        param([string] $Rule, [string] $Severity, [string] $Message, [string] $Address, [string] $ResourceId)
        $findings.Add((New-AvmUpgradeFinding -Rule $Rule -Severity $Severity -Message $Message -Address $Address -ResourceId $ResourceId))
    }

    $rel = 'examples/{0}' -f $Example.Name
    $caseRoot = Join-Path $Workspace $Example.Name
    $moduleDir = Join-Path $Workspace ('t{0}' -f $Index)
    foreach ($path in @($caseRoot, $moduleDir)) {
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force -ProgressAction SilentlyContinue }
    }
    $null = New-Item -ItemType Directory -Path $caseRoot -Force
    Copy-AvmTerraformUpgradeTree -Source $ReleaseRoot -Destination $moduleDir
    $exampleDir = Join-Path -Path $moduleDir -ChildPath 'examples' -AdditionalChildPath $Example.Name
    $overrideDir = Join-Path -Path $Context.Root -ChildPath $Policy['moduleOverrideDirectory'] -AdditionalChildPath $Example.Name
    $inputs = $Policy['inputs']
    $rootCalls = @($Example.Calls | Where-Object { $_.Kind -ceq 'root' })
    $candidateVariables = Get-AvmTerraformUpgradeInspection -MapotfPath $MapotfPath -Directory $Context.Root -Expression 'data.variable.all.result'
    $pwshPath = [Environment]::ProcessPath
    $exampleStatus = 'pass'
    $setup = [System.Collections.Generic.List[string]]::new()
    if ($Note) { $setup.Add($Note) }
    $updates = @()
    $moves = @()
    $imports = @()
    $forgotten = @()
    $creates = @()
    $initialized = $false
    $swapped = $false
    $swappedInitialized = $false
    $upgradeApplied = $false
    $perpetual = @()
    $baselineResources = @()
    $envVars = @{}
    $tfVars = [ordered]@{}
    $statePath = Join-Path $caseRoot 'case-state.json'
    $saveState = {
        param([string] $Phase, [bool] $Destroyed = $false)
        Write-AvmTerraformUpgradeCaseState -Path $statePath -State ([pscustomobject][ordered]@{
                Example          = $Example.Name
                ExampleDirectory = $exampleDir
                Phase            = $Phase
                Destroyed        = $Destroyed
                TfVars           = $tfVars
                ResourceGroups   = [string[]]@($baselineResources | Where-Object { $_.Id -and $_.Id -match '^/subscriptions/[^/]+/resourceGroups/[^/]+$' } | ForEach-Object Id | Sort-Object -Unique)
            })
    }

    Write-AvmLog ('upgrade {0}: baseline {1} -> {2}' -f $rel, $Tag, $Candidate) -Level Info
    try {
        do {
            $preHook = Invoke-AvmE2eHook -PwshPath $pwshPath -HookPath (Join-Path $exampleDir 'pre.ps1') -WorkingDirectory $exampleDir -Label ('{0}: pre.ps1' -f $rel) -StreamOutput
            if ($null -ne $preHook -and $preHook.ExitCode -ne 0) {
                & $finding 'baseline-hook-failed' 'inconclusive' ('The release pre.ps1 failed (exit {0}).' -f $preHook.ExitCode)
                break
            }
            try {
                $envVars = Get-AvmTerraformAuthenticationEnvironment -Environment (ConvertFrom-AvmDotEnv -Path (Join-Path $exampleDir '.env'))
            }
            catch [AvmConfigurationException] {
                & $finding 'baseline-authentication' 'inconclusive' $_.Exception.Message
                break
            }
            $envVars['TF_IN_AUTOMATION'] = '1'
            $telemetryVariable = 'TF_VAR_' + $inputs['telemetry']
            if (-not $Policy['telemetryEnabled'] -and -not $envVars.ContainsKey($telemetryVariable) -and
                [string]::IsNullOrEmpty([Environment]::GetEnvironmentVariable($telemetryVariable))) {
                $envVars[$telemetryVariable] = 'false'
                $tfVars[$telemetryVariable] = 'false'
            }
            if (-not $envVars.ContainsKey('TF_PLUGIN_CACHE_DIR')) {
                $envVars['TF_PLUGIN_CACHE_DIR'] = Get-AvmTerraformPluginCachePath
            }

            $injection = Get-AvmTerraformUpgradeInjection -RootCall $rootCalls -ReleaseVariable $Selection.Variables `
                -CandidateVariable $candidateVariables -Configuration $Configuration -Policy $Policy -Environment $envVars
            if ($injection.Content) {
                if ($injection.PrincipalVariable) {
                    [System.IO.File]::WriteAllText((Join-Path $exampleDir 'avm_upgrade_test.tf'),
                        ("variable `"{0}`" {{`n  type        = string`n  description = `"Object ID of the principal running the AVM upgrade test.`"`n}}`n" -f $injection.PrincipalVariable),
                        [System.Text.UTF8Encoding]::new($false))
                    $envVars['TF_VAR_' + $injection.PrincipalVariable] = $PrincipalId
                    $tfVars['TF_VAR_' + $injection.PrincipalVariable] = $PrincipalId
                }
                Invoke-AvmTerraformUpgradeTransform -MapotfPath $MapotfPath -Directory $exampleDir -Content $injection.Content -Confirm:$false
            }
            foreach ($note in $injection.Notes) { $setup.Add($note) }
            if ($null -ne $Environment) {
                $environmentVariables = Get-AvmTerraformUpgradeEnvironmentVariable -Environment $Environment -RootCall $rootCalls `
                    -ReleaseVariable $Selection.Variables -CandidateVariable $candidateVariables
                Invoke-AvmTerraformUpgradeTransform -MapotfPath $MapotfPath -Directory $exampleDir -ConfigFile $Environment.FullNames `
                    -Variable $environmentVariables -Confirm:$false
                $setup.Add(('Applied environment overrides: {0}.' -f ($Environment.Files -join ', ')))
            }

            $init = Invoke-AvmTerraformUpgradeInit -TerraformPath $TerraformPath -Directory $exampleDir -EnvVars $envVars -Label "${rel}: terraform init (release)"
            if ($init.ExitCode -ne 0) {
                & $finding 'baseline-init-failed' 'inconclusive' ('terraform init failed on the release: {0}' -f (Get-AvmTerraformErrorExcerpt -Text ($init.StdOut + "`n" + $init.StdErr)))
                break
            }
            $initialized = $true
            & $saveState 'initialized'

            $apply = Invoke-AvmTerraformUpgradeBaselineApply -TerraformPath $TerraformPath -Directory $exampleDir -EnvVars $envVars -MaxRetry $MaxRetry -Label $rel
            foreach ($message in $apply.Retries) { & $finding 'baseline-apply-retried' 'info' $message }
            if (-not $apply.Ok) {
                & $finding 'baseline-apply-failed' 'inconclusive' ('The release example could not be deployed: {0}' -f (Get-AvmTerraformErrorExcerpt -Text ($apply.Result.StdOut + "`n" + $apply.Result.StdErr)))
                & $step ('Baseline (`{0}`)' -f $Tag) 'failed'
                break
            }
            & $step ('Baseline (`{0}`)' -f $Tag) (Get-AvmTerraformApplySummary -Text $apply.Result.StdOut)

            $noise = Invoke-AvmTerraformUpgradePlan -TerraformPath $TerraformPath -Directory $exampleDir -EnvVars $envVars `
                -PlanPath (Join-Path $caseRoot 'noise.tfplan') -Policy $Policy -Label "${rel}: terraform plan (noise floor)"
            if ($noise.ExitCode -eq 1) {
                & $finding 'noise-plan-failed' 'inconclusive' ('The release example does not plan after deploying: {0}' -f $noise.Error)
                break
            }
            $noiseChanges = @($noise.Summary.Changes | Where-Object { -not $_.Telemetry -and $_.Kind -cne 'no-op' })
            & $step 'Noise floor' $(if ($noiseChanges.Count -eq 0) { 'No changes' } else { '{0} change(s) before upgrading: {1}' -f $noiseChanges.Count, (($noiseChanges | ForEach-Object { '{0} {1}' -f $_.Kind, $_.Address }) -join ', ') })

            $baselineResources = @(Get-AvmTerraformUpgradeState -TerraformPath $TerraformPath -Directory $exampleDir -EnvVars $envVars -Label $rel)
            & $saveState 'deployed'
            $armIds = [string[]]@($baselineResources | Where-Object { $_.Id -and $_.Id -match $Policy['arm']['idPattern'] } | ForEach-Object Id | Sort-Object -Unique)
            $apiVersions = @{}
            $before = Get-AvmArmSnapshot -Id $armIds -Cli $Cli -ApiVersionCache $apiVersions -Policy $Policy
            $repeat = Get-AvmArmSnapshot -Id $armIds -Cli $Cli -ApiVersionCache $apiVersions -Policy $Policy
            foreach ($entry in @($before.Values | Where-Object { $_.Status -cne 'ok' })) {
                & $finding 'azure-baseline-unreadable' 'review' ('Could not read the resource before upgrading: {0}' -f $(if ($entry.Error) { $entry.Error } else { $entry.Status })) -ResourceId $entry.Id
            }
            & $step 'Azure baseline' ('{0} resources read' -f @($before.Values | Where-Object { $_.Status -ceq 'ok' }).Count)

            $preUpgrade = Invoke-AvmE2eHook -PwshPath $pwshPath -HookPath (Join-Path $overrideDir 'pre-upgrade.ps1') -WorkingDirectory $exampleDir -Label ('{0}: pre-upgrade.ps1' -f $rel) -StreamOutput
            if ($null -ne $preUpgrade) {
                if ($preUpgrade.ExitCode -ne 0) {
                    & $finding 'pre-upgrade-hook-failed' 'inconclusive' ('tests/upgrade/{0}/pre-upgrade.ps1 failed (exit {1}).' -f $Example.Name, $preUpgrade.ExitCode)
                    break
                }
                $setup.Add('Ran tests/upgrade/{0}/pre-upgrade.ps1.' -f $Example.Name)
            }

            $callSite = Get-AvmTerraformUpgradeCallSite -RootCall $rootCalls -CandidateVariable $candidateVariables -Policy $Policy
            foreach ($message in $callSite.Unsupported) {
                & $finding 'callsite-rewrite-unsupported' 'inconclusive' ('{0} Add a MaPoTF override under {1}/{2}.' -f $message, $Policy['moduleOverrideDirectory'], $Example.Name)
            }
            if ($callSite.Unsupported.Count -gt 0) { break }

            foreach ($item in @(Get-ChildItem -LiteralPath $moduleDir -Force | Where-Object { $_.Name -cne 'examples' })) {
                Remove-Item -LiteralPath $item.FullName -Recurse -Force -ProgressAction SilentlyContinue
            }
            Copy-AvmTerraformUpgradeTree -Source $Context.Root -Destination $moduleDir -ExcludePath @((Join-Path $Context.Root 'examples'), $Workspace)
            $swapped = $true
            & $saveState 'upgraded'
            if ($callSite.Content) {
                Invoke-AvmTerraformUpgradeTransform -MapotfPath $MapotfPath -Directory $exampleDir -Content $callSite.Content -Confirm:$false
            }
            foreach ($note in $callSite.Notes) { $setup.Add($note) }
            $overrideFiles = [string[]]@(Get-ChildItem -LiteralPath $overrideDir -Filter '*.mptf.hcl' -File -ErrorAction SilentlyContinue | ForEach-Object FullName)
            if ($overrideFiles.Count -gt 0) {
                Invoke-AvmTerraformUpgradeTransform -MapotfPath $MapotfPath -Directory $exampleDir -ConfigFile $overrideFiles -Confirm:$false
                $setup.Add(('Applied MaPoTF overrides from {0}/{1}.' -f $Policy['moduleOverrideDirectory'], $Example.Name))
            }

            $upgradeInit = Invoke-AvmTerraformUpgradeInit -TerraformPath $TerraformPath -Directory $exampleDir -EnvVars $envVars -Label "${rel}: terraform init (upgrade)"
            if ($upgradeInit.ExitCode -ne 0) {
                & $finding 'upgrade-init-failed' 'fail' ('terraform init failed after upgrading the module: {0}' -f (Get-AvmTerraformErrorExcerpt -Text ($upgradeInit.StdOut + "`n" + $upgradeInit.StdErr)))
                break
            }
            $swappedInitialized = $true
            & $step 'Upgrade init' $(if ($upgradeInit.ProviderChanges.Count) { 'Providers moved: ' + ($upgradeInit.ProviderChanges -join ', ') } else { 'Providers unchanged' })
            $upgradePlanPath = Join-Path $caseRoot 'upgrade.tfplan'
            $plan = Invoke-AvmTerraformUpgradePlan -TerraformPath $TerraformPath -Directory $exampleDir -EnvVars $envVars `
                -PlanPath $upgradePlanPath -Policy $Policy -Label "${rel}: terraform plan (upgrade)"
            if ($plan.ExitCode -eq 1) {
                & $finding 'upgrade-plan-failed' 'fail' ('The release configuration does not plan against the new module: {0}' -f $plan.Error)
                & $step 'Upgrade plan' 'failed'
                break
            }
            $counts = $plan.Summary.Counts
            & $step 'Upgrade plan' ('{0} to import, {1} to add, {2} to change, {3} to destroy; {4} moved, {5} forgotten' -f $counts.import, $counts.add, $counts.change, $counts.destroy, $counts.move, $counts.forget)
            $preexisting = [string[]]@($noiseChanges | Where-Object { $_.Kind -cin @('replace', 'delete') } | ForEach-Object Address)
            foreach ($item in @(Get-AvmTerraformUpgradePlanFinding -Summary $plan.Summary -Allow $Configuration.Allow -PreexistingAddress $preexisting)) { $findings.Add($item) }
            $moves = @($plan.Summary.Changes | Where-Object { $_.PreviousAddress } | ForEach-Object { [pscustomobject]@{ From = $_.PreviousAddress; To = $_.Address } })
            $imports = [string[]]@($plan.Summary.Changes | Where-Object { $_.Importing } | ForEach-Object Address)
            $forgotten = [string[]]@($plan.Summary.Changes | Where-Object { $_.Kind -ceq 'forget' } | ForEach-Object Address)
            $creates = [string[]]@($plan.Summary.Changes | Where-Object { $_.Kind -ceq 'create' -and -not $_.Telemetry } | ForEach-Object { '{0} ({1})' -f $_.Address, $_.Type })
            $updates = @($plan.Summary.Changes | Where-Object { $_.Kind -ceq 'update' -and -not $_.Telemetry } |
                    ForEach-Object { [pscustomobject]@{ Address = $_.Address; ChangedPaths = $_.ChangedPaths } })

            $upgradeApply = Invoke-AvmProcess -FilePath $TerraformPath -WorkingDirectory $exampleDir -EnvVars $envVars `
                -ArgumentList @('apply', '-input=false', '-no-color', $upgradePlanPath) -Label "${rel}: terraform apply (upgrade)" -StreamOutput -IgnoreExitCode
            if ($upgradeApply.ExitCode -ne 0) {
                & $finding 'upgrade-apply-failed' 'fail' ('The upgrade apply failed: {0}' -f (Get-AvmTerraformErrorExcerpt -Text ($upgradeApply.StdOut + "`n" + $upgradeApply.StdErr)))
                & $step 'Upgrade apply' 'failed'
            }
            else {
                $upgradeApplied = $true
                & $step 'Upgrade apply' (Get-AvmTerraformApplySummary -Text $upgradeApply.StdOut)
                $second = Invoke-AvmTerraformUpgradePlan -TerraformPath $TerraformPath -Directory $exampleDir -EnvVars $envVars `
                    -PlanPath (Join-Path $caseRoot 'second.tfplan') -Policy $Policy -Label "${rel}: terraform plan (second)"
                & $step 'Second plan' (Get-AvmTerraformUpgradeFollowUp -Plan $second -Noise $noiseChanges -Rule 'second-plan-changes' -Findings $findings)
                if ($second.ExitCode -ne 1) {
                    # Day-2 plans see post-move addresses, so carry the noise floor through the upgrade's moves.
                    $moved = @{}
                    foreach ($move in $moves) { $moved[$move.From] = $move.To }
                    $secondChanges = @($second.Summary.Changes | Where-Object { -not $_.Telemetry -and $_.Kind -cne 'no-op' })
                    $perpetual = @(
                        foreach ($change in @($noiseChanges) + $secondChanges) {
                            $change
                            if ($moved.ContainsKey($change.Address)) {
                                [pscustomobject]@{ Address = $moved[$change.Address]; Kind = $change.Kind; ChangedPaths = $change.ChangedPaths }
                            }
                        }
                    )
                }
                if ($callSite.MigrationFlag) {
                    Invoke-AvmTerraformUpgradeTransform -MapotfPath $MapotfPath -Directory $exampleDir -Content $callSite.FlagRemoval -Confirm:$false
                    $flagOff = Invoke-AvmTerraformUpgradePlan -TerraformPath $TerraformPath -Directory $exampleDir -EnvVars $envVars `
                        -PlanPath (Join-Path $caseRoot 'flag-removed.tfplan') -Policy $Policy -Label "${rel}: terraform plan (flag removed)"
                    & $step 'Flag removed' (Get-AvmTerraformUpgradeFollowUp -Plan $flagOff -Noise $noiseChanges -Rule 'flag-removed-plan-changes' -Findings $findings)
                }
            }

            $after = Get-AvmArmSnapshot -Id $armIds -Cli $Cli -ApiVersionCache $apiVersions -Policy $Policy
            $allowedIds = [string[]]@($findings | Where-Object { $_.Severity -ceq 'info' -and $_.Rule -ceq 'upgrade-destroys-resource' -and $_.ResourceId } | ForEach-Object { $_.ResourceId.ToLowerInvariant() })
            $comparison = @(Compare-AvmArmSnapshot -Baseline $before -Repeat $repeat -After $after -VolatileProperty @($Policy['arm']['volatileProperties']) `
                    -Ignore $Configuration.Ignore -Require $Configuration.Require -MaxLength $Policy['reportValueMaxLength'])
            foreach ($result in $comparison) {
                switch -CaseSensitive ($result.Outcome) {
                    'deleted' {
                        $severity = if ($allowedIds -ccontains $result.Id.ToLowerInvariant()) { 'info' } else { 'fail' }
                        & $finding 'azure-resource-deleted' $severity 'The resource no longer exists in Azure after the upgrade.' -ResourceId $result.Id
                    }
                    'unreadable' {
                        & $finding 'azure-resource-unreadable' 'review' ('Could not read the resource after the upgrade: {0}' -f $result.Error) -ResourceId $result.Id
                    }
                    'changed' {
                        foreach ($difference in $result.Differences) {
                            $message = '{0} `{1}`: {2} -> {3}' -f $difference.Kind, $difference.Path, $difference.Before, $difference.After
                            if ($difference.Reason) { $message += (' (required unchanged: {0})' -f $difference.Reason) }
                            & $finding 'azure-property-changed' $difference.Severity $message -ResourceId $result.Id
                        }
                    }
                }
            }
            $changed = @($comparison | Where-Object { $_.Outcome -ceq 'changed' }).Count
            $deleted = @($comparison | Where-Object { $_.Outcome -ceq 'deleted' }).Count
            & $step 'Azure comparison' ('{0} resources compared: {1} unchanged, {2} changed, {3} deleted' -f $comparison.Count,
                @($comparison | Where-Object { $_.Outcome -ceq 'unchanged' }).Count, $changed, $deleted)
            if (-not $upgradeApplied) { break }

            $day2 = Get-AvmTerraformUpgradeDay2 -RootCall $rootCalls -Injection $injection -CandidateVariable $candidateVariables `
                -ExampleDirectory $exampleDir -Configuration $Configuration -Policy $Policy
            $day2Files = [string[]]@(Get-ChildItem -LiteralPath (Join-Path $overrideDir 'day2') -Filter '*.mptf.hcl' -File -ErrorAction SilentlyContinue | ForEach-Object FullName)
            $day2Notes = [System.Collections.Generic.List[string]]::new()
            $day2Skipped = [System.Collections.Generic.List[string]]::new()
            $day2Skipped.AddRange([string[]]$day2.Skipped)
            $day2Result = $null
            $generic = $false
            $beforeDay2 = Read-AvmTerraformUpgradeConfiguration -Directory $exampleDir
            if ($day2.Content -or $day2Files.Count -gt 0) {
                $afterRepeat = Get-AvmArmSnapshot -Id $armIds -Cli $Cli -ApiVersionCache $apiVersions -Policy $Policy
                if ($day2.Content) {
                    try {
                        Invoke-AvmTerraformUpgradeTransform -MapotfPath $MapotfPath -Directory $exampleDir -Content $day2.Content -Confirm:$false
                        foreach ($note in $day2.Notes) { $day2Notes.Add($note) }
                        $generic = $true
                    }
                    catch [AvmConfigurationException] {
                        & $finding 'day2-setup-failed' 'review' ('The generic day-2 change does not fit this example, so it was skipped: {0} Set "day2": false in {1} or describe the change under {2}/{3}/day2.' -f
                            $_.Exception.Message, $Policy['moduleConfigurationPath'], $Policy['moduleOverrideDirectory'], $Example.Name)
                        $day2Skipped.Insert(0, 'The generic change does not fit this example; see the review items.')
                    }
                }
                if ($day2Files.Count -gt 0) {
                    Invoke-AvmTerraformUpgradeTransform -MapotfPath $MapotfPath -Directory $exampleDir -ConfigFile $day2Files -Confirm:$false
                    $day2Notes.Add(('applied {0}/{1}/day2' -f $Policy['moduleOverrideDirectory'], $Example.Name))
                }
            }
            if ($generic -or $day2Files.Count -gt 0) {
                $day2Result = Invoke-AvmTerraformUpgradeChange -Name 'day2' -TerraformPath $TerraformPath -Directory $exampleDir -EnvVars $envVars `
                    -CaseRoot $caseRoot -Configuration $beforeDay2 -Policy $Policy -Label $rel -Findings $findings -Noise $perpetual `
                    -SetupAddress @('azapi_resource.' + $Policy['day2']['identityResourceName']) -AllowCreate `
                    -RetryAddressSuffix ('["{0}"]' -f $Policy['day2']['newPrincipalRoleAssignmentKey']) -RetryError $Policy['day2']['newPrincipalRetryError'] `
                    -Release $noise.Summary.Changes
                $day2After = Get-AvmArmSnapshot -Id $armIds -Cli $Cli -ApiVersionCache $apiVersions -Policy $Policy
                $day2Comparison = @(Compare-AvmArmSnapshot -Baseline $after -Repeat $afterRepeat -After $day2After `
                        -VolatileProperty (@($Policy['arm']['volatileProperties']) + @($Policy['day2']['ignoredProperties'])) `
                        -Ignore $Configuration.Ignore -Require $Configuration.Require -MaxLength $Policy['reportValueMaxLength'])
                foreach ($result in $day2Comparison) {
                    if ($result.Outcome -ceq 'deleted') {
                        & $finding 'day2-azure-resource-deleted' 'fail' 'The resource no longer exists in Azure after the day-2 change.' -ResourceId $result.Id
                    }
                    foreach ($difference in @($result.Differences)) {
                        & $finding 'day2-azure-property-changed' $difference.Severity ('{0} `{1}`: {2} -> {3}' -f $difference.Kind, $difference.Path, $difference.Before, $difference.After) -ResourceId $result.Id
                    }
                }
            }
            & $step 'Day-2 changes' (Get-AvmTerraformUpgradeDay2Summary -Note $day2Notes.ToArray() -Skipped $day2Skipped.ToArray() -Result $day2Result)

            $replaceFiles = [string[]]@(Get-ChildItem -LiteralPath (Join-Path $overrideDir 'replace') -Filter '*.mptf.hcl' -File -ErrorAction SilentlyContinue | ForEach-Object FullName)
            if ($replaceFiles.Count -gt 0) {
                $beforeReplacement = Read-AvmTerraformUpgradeConfiguration -Directory $exampleDir
                Invoke-AvmTerraformUpgradeTransform -MapotfPath $MapotfPath -Directory $exampleDir -ConfigFile $replaceFiles -Confirm:$false
                $replaceResult = Invoke-AvmTerraformUpgradeChange -Name 'replacement' -TerraformPath $TerraformPath -Directory $exampleDir -EnvVars $envVars `
                    -CaseRoot $caseRoot -Configuration $beforeReplacement -Policy $Policy -Label $rel -Findings $findings -Noise $perpetual -AllowCreate -AllowReplace
                & $step 'Forced replacement' ('applied {0}/{1}/replace: {2}' -f $Policy['moduleOverrideDirectory'], $Example.Name, $replaceResult)
            }
        } while ($false)
    }
    catch [System.Management.Automation.PipelineStoppedException] {
        throw
    }
    catch {
        & $finding 'test-error' 'inconclusive' ('The upgrade test stopped with an error: {0}' -f $_.Exception.Message)
    }
    finally {
        if ($initialized -and $KeepResources) {
            & $step 'Destroy' ('Skipped (--keep-resources); state is in {0}' -f $exampleDir)
        }
        elseif ($initialized) {
            if ($swapped -and -not $swappedInitialized) {
                # The run stopped between swapping the module and initializing it; destroy needs its modules installed.
                $null = Invoke-AvmTerraformUpgradeInit -TerraformPath $TerraformPath -Directory $exampleDir -EnvVars $envVars -Label "${rel}: terraform init (destroy)"
            }
            $destroy = Invoke-AvmTerraformUpgradeDestroy -TerraformPath $TerraformPath -Directory $exampleDir -EnvVars $envVars -Label $rel
            if ($destroy.ExitCode -eq 0) {
                & $step 'Destroy' (Get-AvmTerraformApplySummary -Text $destroy.StdOut)
                & $saveState 'destroyed' $true
            }
            else {
                $destroyText = $destroy.StdOut + "`n" + $destroy.StdErr
                $inRelease = $swapped -and (Test-AvmTerraformUpgradeReleaseLockGap -Release $baselineResources -Text $destroyText -BlockedPattern $Policy['arm']['lockedDeletePattern'])
                $cause = if ($inRelease) { ' on a problem the release already has, a lock that is not deleted before what it blocks' } else { '' }
                & $finding 'destroy-failed' $(if ($swapped -and -not $inRelease) { 'fail' } else { 'review' }) ('terraform destroy failed{0}: {1}' -f $cause, (Get-AvmTerraformErrorExcerpt -Text $destroyText))
                if ($baselineResources.Count -eq 0) {
                    # A baseline that failed part-way never recorded its resources; read what state holds now.
                    try { $baselineResources = @(Get-AvmTerraformUpgradeState -TerraformPath $TerraformPath -Directory $exampleDir -EnvVars $envVars -Label $rel) }
                    catch [AvmProcessException] { Write-AvmLog ('{0}: could not read state for cleanup: {1}' -f $rel, $_.Exception.Message) -Level Warning }
                }
                $groups = [string[]]@($baselineResources | Where-Object { $_.Id -and $_.Id -match '^/subscriptions/[^/]+/resourceGroups/[^/]+$' } | ForEach-Object Id | Sort-Object -Unique)
                $removed = @(Remove-AvmUpgradeResourceGroup -ResourceGroupId $groups -Cli $Cli -Policy $Policy -Confirm:$false)
                & $step 'Destroy' ('terraform destroy failed; resource group cleanup: {0}' -f $(if ($removed.Count) { ($removed | ForEach-Object { '{0} {1}' -f $_.Name, $_.Outcome }) -join ', ' } else { 'none recorded in state' }))
                $cleaned = $removed.Count -gt 0 -and @($removed | Where-Object { $_.Outcome -cne 'deleted' }).Count -eq 0
                & $saveState 'destroy-failed' $cleaned
            }
        }
        $postHook = Invoke-AvmE2eHook -PwshPath $pwshPath -HookPath (Join-Path $exampleDir 'post.ps1') -WorkingDirectory $exampleDir -Label ('{0}: post.ps1' -f $rel) -StreamOutput
        if ($null -ne $postHook -and $postHook.ExitCode -ne 0) {
            & $finding 'post-hook-failed' 'review' ('The release post.ps1 failed (exit {0}).' -f $postHook.ExitCode)
        }
    }

    $exampleStatus = Get-AvmUpgradeStatus -Finding $findings.ToArray()
    $case = [pscustomobject][ordered]@{
        Example    = $Example.Name
        Status     = $exampleStatus
        Superseded = $false
        ReplacedBy = $null
        Baseline   = $Tag
        Candidate  = $Candidate
        Setup      = if ($setup.Count) { $setup -join ' ' } else { 'Release configuration unchanged.' }
        Steps      = $steps.ToArray()
        Findings   = $findings.ToArray()
        Updates    = $updates
        Moves      = $moves
        Imports    = $imports
        Forgotten  = $forgotten
        Created    = $creates
        Workspace  = $caseRoot
        ReportPath = $null
        DurationMs = [int]([math]::Round(([datetime]::UtcNow - $caseStart).TotalMilliseconds))
    }
    $case.ReportPath = Export-AvmUpgradeReport -Case $case -Directory $caseRoot -Redaction $Policy['reportRedactions']
    Write-AvmLog ('upgrade {0}: {1} ({2}); report {3}' -f $rel, $exampleStatus, (Format-AvmDuration -Duration ([datetime]::UtcNow - $caseStart)), $case.ReportPath) -Level Info
    return $case
}

function Get-AvmTerraformUpgradeInjection {
    <#
    .SYNOPSIS
        Build the MaPoTF transform that adds a lock and role assignments.

    .DESCRIPTION
        Adds the policy's lock and role assignments to each call of the module
        root that does not already set them, when both the release and the
        new module declare the input and the module configuration allows it.
        The role assignments reference the role by lower-case name, by
        subscription-scoped ID and by tenant-level ID.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $RootCall,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $ReleaseVariable,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $CandidateVariable,
        [Parameter(Mandatory)] [pscustomobject] $Configuration,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Policy,
        [Parameter(Mandatory)] [hashtable] $Environment
    )

    $inputs = $Policy['inputs']
    $injection = $Policy['injection']
    $supportsLock = $Configuration.InjectLock -and $ReleaseVariable.Contains($inputs['lock']) -and $CandidateVariable.Contains($inputs['lock'])
    $supportsRoles = $Configuration.InjectRoleAssignments -and $ReleaseVariable.Contains($inputs['roleAssignments']) -and $CandidateVariable.Contains($inputs['roleAssignments'])
    $transforms = [System.Collections.Generic.List[string]]::new()
    $notes = [System.Collections.Generic.List[string]]::new()
    $roleCalls = [System.Collections.Generic.List[string]]::new()
    $roles = [System.Collections.Generic.List[object]]::new()
    # Only an Azure CLI sign-in puts the subscription in -Environment; other sign-ins leave it in the process.
    $subscriptionId = if ($Environment['ARM_SUBSCRIPTION_ID']) { [string]$Environment['ARM_SUBSCRIPTION_ID'] } else { [string]$env:ARM_SUBSCRIPTION_ID }
    foreach ($assignment in $injection['roleAssignments']) {
        $roles.Add([pscustomobject]@{
                Key  = [string]$assignment['key']
                Role = ([string]$assignment['roleDefinitionIdOrName']).Replace('{subscriptionId}', $subscriptionId)
            })
    }
    foreach ($call in $RootCall) {
        $body = [System.Collections.Generic.List[string]]::new()
        $added = [System.Collections.Generic.List[string]]::new()
        if ($supportsLock -and -not $call.Inputs.Contains($inputs['lock'])) {
            $body.Add(('    {0} = {{' -f $inputs['lock']))
            $body.Add(('      kind = "{0}"' -f $injection['lock']['kind']))
            $body.Add('    }')
            $added.Add(('a {0} lock' -f $injection['lock']['kind']))
        }
        if ($supportsRoles -and -not $call.Inputs.Contains($inputs['roleAssignments'])) {
            $body.Add(('    {0} = {{' -f $inputs['roleAssignments']))
            foreach ($role in $roles) {
                $body.Add(('      {0} = {{' -f $role.Key))
                $body.Add(('        role_definition_id_or_name = "{0}"' -f $role.Role))
                $body.Add(('        principal_id               = var.{0}' -f $injection['principalVariable']))
                $body.Add('      }')
            }
            $body.Add('    }')
            $added.Add(('{0} role assignments (lower-case name, subscription-scoped ID, tenant-level ID)' -f $roles.Count))
            $roleCalls.Add($call.Name)
        }
        if ($body.Count -eq 0) { continue }
        $label = 'avm_upgrade_inject_' + ($call.Name -replace '[^A-Za-z0-9_]', '_')
        $transforms.Add((@(
                    ('transform "update_in_place" "{0}" {{' -f $label),
                    ('  target_block_address = "module.{0}"' -f $call.Name),
                    '  asraw {'
                ) + $body + @('  }', '}') -join "`n"))
        $notes.Add(('Injected {0} into module.{1}.' -f ($added -join ' and '), $call.Name))
    }
    return [pscustomobject][ordered]@{
        Content           = if ($transforms.Count) { ($transforms -join "`n`n") + "`n" } else { $null }
        PrincipalVariable = if ($roleCalls.Count) { [string]$injection['principalVariable'] } else { $null }
        RoleCalls         = $roleCalls.ToArray()
        RoleAssignments   = $roles.ToArray()
        Notes             = $notes.ToArray()
    }
}

function Get-AvmTerraformUpgradeCallSite {
    <#
    .SYNOPSIS
        Build the call-site changes a consumer must make for the new module.

    .DESCRIPTION
        When the new module drops resource_group_name for parent_id, a
        resource_group_name taken from a resource group's name is rewritten
        to that resource group's id. When the new module declares the
        migration flag, it is set for the upgrade and a second transform
        removes it again. Other call shapes are reported as unsupported so
        the module can supply its own override.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $RootCall,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $CandidateVariable,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Policy
    )

    $inputs = $Policy['inputs']
    $flag = $inputs['migrationFlag']
    $migrationFlag = $CandidateVariable.Contains($flag)
    $dropsResourceGroupName = $CandidateVariable.Contains($inputs['parentId']) -and -not $CandidateVariable.Contains($inputs['resourceGroupName'])
    $transforms = [System.Collections.Generic.List[string]]::new()
    $flagRemoval = [System.Collections.Generic.List[string]]::new()
    $notes = [System.Collections.Generic.List[string]]::new()
    $unsupported = [System.Collections.Generic.List[string]]::new()
    foreach ($call in $RootCall) {
        $label = 'avm_upgrade_' + ($call.Name -replace '[^A-Za-z0-9_]', '_')
        $set = [System.Collections.Generic.List[string]]::new()
        $remove = [System.Collections.Generic.List[string]]::new()
        if ($dropsResourceGroupName -and $call.Inputs.Contains($inputs['resourceGroupName']) -and -not $call.Inputs.Contains($inputs['parentId'])) {
            $expression = ([string]$call.Inputs[$inputs['resourceGroupName']]).Trim()
            $match = [regex]::Match($expression, $Policy['parentIdRewritePattern'])
            if ($match.Success) {
                $set.Add(('    {0} = {1}.id' -f $inputs['parentId'], $match.Groups['reference'].Value))
                $remove.Add($inputs['resourceGroupName'])
                $notes.Add(('Rewrote module.{0}: {1} = {2} -> {3} = {4}.id.' -f $call.Name, $inputs['resourceGroupName'], $expression, $inputs['parentId'], $match.Groups['reference'].Value))
            }
            else {
                $unsupported.Add(('module.{0} passes {1} = {2}, which cannot be rewritten to {3} automatically.' -f $call.Name, $inputs['resourceGroupName'], $expression, $inputs['parentId']))
            }
        }
        if ($migrationFlag -and -not $call.Inputs.Contains($flag)) {
            $set.Add(('    {0} = true' -f $flag))
            $notes.Add(('Set {0} = true on module.{1} for the upgrade apply.' -f $flag, $call.Name))
            $flagRemoval.Add((@(
                        ('transform "remove_block_element" "{0}_flag" {{' -f $label),
                        ('  target_block_address = "module.{0}"' -f $call.Name),
                        ('  paths                = ["{0}"]' -f $flag),
                        '}') -join "`n"))
        }
        if ($set.Count -gt 0) {
            $transforms.Add((@(('transform "update_in_place" "{0}" {{' -f $label), ('  target_block_address = "module.{0}"' -f $call.Name), '  asraw {') + $set + @('  }', '}') -join "`n"))
        }
        if ($remove.Count -gt 0) {
            $transforms.Add((@(
                        ('transform "remove_block_element" "{0}_remove" {{' -f $label),
                        ('  target_block_address = "module.{0}"' -f $call.Name),
                        ('  paths                = [{0}]' -f (($remove | ForEach-Object { '"{0}"' -f $_ }) -join ', ')),
                        '}') -join "`n"))
        }
    }
    return [pscustomobject][ordered]@{
        Content       = if ($transforms.Count) { ($transforms -join "`n`n") + "`n" } else { $null }
        FlagRemoval   = if ($flagRemoval.Count) { ($flagRemoval -join "`n`n") + "`n" } else { $null }
        MigrationFlag = $flagRemoval.Count -gt 0
        Notes         = $notes.ToArray()
        Unsupported   = $unsupported.ToArray()
    }
}

function Invoke-AvmTerraformUpgradeTransform {
    <#
    .SYNOPSIS
        Apply MaPoTF transforms to an example directory and drop the backups.

    .DESCRIPTION
        Applies either generated content or the listed .mptf.hcl files. Files
        are copied into a private directory first so only the listed files
        apply, whatever else sits beside them. -Variable values are passed as
        MaPoTF variables.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [string] $MapotfPath,
        [Parameter(Mandatory)] [string] $Directory,
        [string] $Content,
        [string[]] $ConfigFile = @(),
        [System.Collections.IDictionary] $Variable = @{}
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $configDirectory = Join-Path ([System.IO.Path]::GetTempPath()) ('avm-upgrade-mptf-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $configDirectory -Force
    try {
        if ($Content) {
            [System.IO.File]::WriteAllText((Join-Path $configDirectory 'upgrade.mptf.hcl'), $Content, [System.Text.UTF8Encoding]::new($false))
        }
        foreach ($file in $ConfigFile) {
            Copy-Item -LiteralPath $file -Destination (Join-Path $configDirectory (Split-Path -Leaf $file)) -Force
        }
        if (-not $PSCmdlet.ShouldProcess($Directory, 'Apply MaPoTF transforms')) { return }
        $arguments = [System.Collections.Generic.List[string]]::new()
        foreach ($item in @('transform', '--tf-dir', $Directory, '--mptf-dir', $configDirectory)) { $arguments.Add($item) }
        foreach ($name in $Variable.Keys) {
            $arguments.Add('--mptf-var')
            $arguments.Add(('{0}={1}' -f $name, $Variable[$name]))
        }
        $result = Invoke-AvmProcess -FilePath $MapotfPath -WorkingDirectory $Directory -ArgumentList $arguments.ToArray() `
            -Label 'mapotf transform (upgrade test)' -IgnoreExitCode
        if ($result.ExitCode -ne 0) {
            throw [AvmConfigurationException]::new(('mapotf transform failed for {0}: {1}' -f $Directory, ([string]$result.StdErr + [string]$result.StdOut).Trim()))
        }
        $null = Invoke-AvmProcess -FilePath $MapotfPath -WorkingDirectory $Directory -ArgumentList @('clean-backup', '--tf-dir', $Directory) -Label 'mapotf clean-backup'
    }
    finally {
        Remove-Item -LiteralPath $configDirectory -Recurse -Force -ErrorAction SilentlyContinue -ProgressAction SilentlyContinue
    }
}

function Invoke-AvmTerraformUpgradeInit {
    <#
    .SYNOPSIS
        Run terraform init -upgrade and report provider versions that moved.

    .DESCRIPTION
        Every production init uses -upgrade, so providers can resolve to
        newer versions when the new module's constraints change. The versions
        locked before and after are compared so the report shows any provider
        the upgrade moved, including providers of resources the example owns.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $TerraformPath,
        [Parameter(Mandatory)] [string] $Directory,
        [Parameter(Mandatory)] [hashtable] $EnvVars,
        [Parameter(Mandatory)] [string] $Label
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $before = Get-AvmTerraformLockedProvider -Directory $Directory
    $result = Invoke-AvmTerraformInit -TerraformPath $TerraformPath -WorkingDirectory $Directory -EnvVars $EnvVars -Label $Label `
        -NoColor -StreamOutput -IgnoreExitCode
    $after = Get-AvmTerraformLockedProvider -Directory $Directory
    $changes = foreach ($address in @($before.Keys) + @($after.Keys | Where-Object { -not $before.Contains($_) })) {
        $old = if ($before.Contains($address)) { $before[$address] } else { 'none' }
        $new = if ($after.Contains($address)) { $after[$address] } else { 'none' }
        if ($old -ceq $new) { continue }
        '{0} {1} -> {2}' -f ($address -replace '^registry\.terraform\.io/', ''), $old, $new
    }
    $result | Add-Member -NotePropertyName ProviderChanges -NotePropertyValue ([string[]]@($changes)) -Force
    return $result
}

function Get-AvmTerraformLockedProvider {
    <#
    .SYNOPSIS
        Read provider versions from a directory's .terraform.lock.hcl.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)] [string] $Directory
    )

    $providers = [ordered]@{}
    $path = Join-Path $Directory '.terraform.lock.hcl'
    if (Test-Path -LiteralPath $path -PathType Leaf) {
        $pattern = '(?ms)^provider "(?<address>[^"]+)" \{\s*version\s*=\s*"(?<version>[^"]+)"'
        foreach ($match in [regex]::Matches([System.IO.File]::ReadAllText($path), $pattern)) {
            $providers[$match.Groups['address'].Value] = $match.Groups['version'].Value
        }
    }
    return $providers
}

function Invoke-AvmTerraformUpgradeBaselineApply {
    <#
    .SYNOPSIS
        Deploy the release example, retrying transient failures like the e2e tier.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $TerraformPath,
        [Parameter(Mandatory)] [string] $Directory,
        [Parameter(Mandatory)] [hashtable] $EnvVars,
        [Parameter(Mandatory)] [string] $Label,
        [int] $MaxRetry = 2
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $retries = [System.Collections.Generic.List[string]]::new()
    $attempt = 0
    while ($true) {
        $apply = Invoke-AvmProcess -FilePath $TerraformPath -WorkingDirectory $Directory -EnvVars $EnvVars `
            -ArgumentList @('apply', '-auto-approve', '-input=false', '-no-color') -Label "${Label}: terraform apply (release)" -StreamOutput -IgnoreExitCode
        if ($apply.ExitCode -eq 0) { return [pscustomobject]@{ Ok = $true; Result = $apply; Retries = $retries.ToArray() } }
        if ($attempt -ge $MaxRetry) { break }
        $mode = Get-AvmTerraformRetryMode -Output ([string]$apply.StdOut + "`n`n" + [string]$apply.StdErr)
        if (-not $mode) { break }
        $attempt++
        if ($mode -ceq 'Fresh') {
            $destroy = Invoke-AvmProcess -FilePath $TerraformPath -WorkingDirectory $Directory -EnvVars $EnvVars `
                -ArgumentList @('destroy', '-auto-approve', '-input=false', '-no-color') -Label "${Label}: terraform destroy (retry $attempt)" -StreamOutput -IgnoreExitCode
            if ($destroy.ExitCode -ne 0) { break }
            $retries.Add(('The release apply hit a transient capacity error; destroyed and retried ({0} of {1}).' -f $attempt, $MaxRetry))
        }
        else {
            $retries.Add(('The release apply hit a transient error; retried in place ({0} of {1}).' -f $attempt, $MaxRetry))
        }
    }
    return [pscustomobject]@{ Ok = $false; Result = $apply; Retries = $retries.ToArray() }
}

function Invoke-AvmTerraformUpgradePlan {
    <#
    .SYNOPSIS
        Plan to a file and summarize it; exit code 1 carries an error excerpt.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $TerraformPath,
        [Parameter(Mandatory)] [string] $Directory,
        [Parameter(Mandatory)] [hashtable] $EnvVars,
        [Parameter(Mandatory)] [string] $PlanPath,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Policy,
        [Parameter(Mandatory)] [string] $Label
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $plan = Invoke-AvmProcess -FilePath $TerraformPath -WorkingDirectory $Directory -EnvVars $EnvVars `
        -ArgumentList @('plan', '-detailed-exitcode', '-input=false', '-no-color', "-out=$PlanPath") -Label $Label -StreamOutput -IgnoreExitCode -SuccessExitCode @(0, 2) -RetryNetworkFailure
    if ($plan.ExitCode -notin @(0, 2)) {
        $text = [string]$plan.StdOut + "`n" + [string]$plan.StdErr
        return [pscustomobject]@{ ExitCode = 1; Summary = $null; Error = Get-AvmTerraformErrorExcerpt -Text $text; Text = $text }
    }
    $show = Invoke-AvmProcess -FilePath $TerraformPath -WorkingDirectory $Directory -EnvVars $EnvVars `
        -ArgumentList @('show', '-json', $PlanPath) -Label "$Label (show)" -IgnoreExitCode -RetryNetworkFailure
    if ($show.ExitCode -ne 0) {
        return [pscustomobject]@{ ExitCode = 1; Summary = $null; Error = 'terraform show could not read the plan: ' + ([string]$show.StdErr).Trim(); Text = [string]$show.StdErr }
    }
    $document = ConvertFrom-Json -InputObject ([string]$show.StdOut) -AsHashtable -ErrorAction Stop
    return [pscustomobject]@{
        ExitCode = $plan.ExitCode
        Summary  = ConvertTo-AvmTerraformUpgradePlanSummary -Plan $document -Policy $Policy
        Error    = $null
        Text     = $null
    }
}

function Get-AvmTerraformUpgradeFollowUp {
    <#
    .SYNOPSIS
        Record a follow-up plan's unexpected changes and describe the result.
        Changes known from an earlier plan (-Noise) are not unexpected.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [pscustomobject] $Plan,
        [AllowEmptyCollection()] [object[]] $Noise = @(),
        [Parameter(Mandatory)] [string] $Rule,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[object]] $Findings
    )

    if ($Plan.ExitCode -eq 1) {
        $Findings.Add((New-AvmUpgradeFinding -Rule $Rule -Severity 'fail' -Message ('The plan failed: {0}' -f $Plan.Error)))
        return 'failed'
    }
    $changes = @($Plan.Summary.Changes | Where-Object { -not $_.Telemetry -and $_.Kind -cne 'no-op' })
    $pending = @(foreach ($change in $changes) { if (-not (Test-AvmTerraformUpgradeNoise -Change $change -Noise $Noise)) { $change } })
    foreach ($change in $pending) {
        $detail = if ($change.ChangedPaths.Count) { ': ' + ($change.ChangedPaths -join ', ') } else { '' }
        $Findings.Add((New-AvmUpgradeFinding -Rule $Rule -Severity 'fail' -Address $change.Address -Message ('Still plans to {0}{1}.' -f $change.Kind, $detail)))
    }
    if ($changes.Count -eq 0) { return 'No changes' }
    if ($pending.Count -eq 0) { return 'No new changes' }
    return '{0} unexpected change(s)' -f $pending.Count
}

function Test-AvmTerraformUpgradeNoise {
    <#
    .SYNOPSIS
        Test whether an earlier plan already made a change.

    .DESCRIPTION
        True for any change at an address in -Noise, and for an update of
        properties that -Noise already updates on another instance of the same
        resource: a role assignment added later drifts as the others do.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [object] $Change,
        [AllowEmptyCollection()] [object[]] $Noise = @()
    )

    if (@($Noise | Where-Object { $_.Address -ceq $Change.Address }).Count -gt 0) { return $true }
    if ($Change.Kind -cne 'update' -or @($Change.ChangedPaths).Count -eq 0) { return $false }
    $resource = Get-AvmTerraformConfigurationAddress -Address $Change.Address
    $known = @($Noise | Where-Object { $_.Kind -ceq 'update' -and (Get-AvmTerraformConfigurationAddress -Address $_.Address) -ceq $resource } | ForEach-Object ChangedPaths)
    return @($Change.ChangedPaths | Where-Object { $known -cnotcontains $_ }).Count -eq 0
}

function Get-AvmTerraformConfigurationAddress {
    <#
    .SYNOPSIS
        Return a resource address without its count and for_each keys.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [string] $Address)

    return $Address -replace '\[(?:\d+|"(?:[^"\\]|\\.)*")\]', ''
}

function Get-AvmTerraformUpgradeState {
    <#
    .SYNOPSIS
        Read the managed resources of an example's state.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)] [string] $TerraformPath,
        [Parameter(Mandatory)] [string] $Directory,
        [Parameter(Mandatory)] [hashtable] $EnvVars,
        [Parameter(Mandatory)] [string] $Label
    )

    $show = Invoke-AvmProcess -FilePath $TerraformPath -WorkingDirectory $Directory -EnvVars $EnvVars `
        -ArgumentList @('show', '-json') -Label "${Label}: terraform show (state)" -RetryNetworkFailure
    $state = ConvertFrom-Json -InputObject ([string]$show.StdOut) -AsHashtable -ErrorAction Stop
    return @(Get-AvmTerraformStateResource -State $state)
}

function Get-AvmTerraformErrorExcerpt {
    <#
    .SYNOPSIS
        Pull the diagnostic lines out of Terraform output.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowEmptyString()] [string] $Text,
        [int] $Limit = 8
    )

    $selected = [System.Collections.Generic.List[string]]::new()
    foreach ($line in ($Text -split '\r?\n')) {
        $clean = ($line -replace '^[\s\u2502\u2575\u2577|]+', '').Trim()
        if (-not $clean) { continue }
        $status = [regex]::Match($clean, 'unexpected status (?<status>\d{3})[^:]*with error: (?<code>[A-Za-z]+): (?<message>.*)$')
        if ($status.Success) {
            $clean = 'HTTP {0} {1}: {2}' -f $status.Groups['status'].Value, $status.Groups['code'].Value, $status.Groups['message'].Value
        }
        elseif ($clean -notmatch '^(Error: |ERROR CODE|Code: |RESPONSE \d{3}|"code":|"message":|with (module|azapi|azurerm)\.)') {
            continue
        }
        if ($clean.Length -gt 300) { $clean = $clean.Substring(0, 300) + '...' }
        if ($selected -cnotcontains $clean) { $selected.Add($clean) }
        if ($selected.Count -ge $Limit) { break }
    }
    if ($selected.Count -eq 0) { return 'no diagnostic lines were captured; see the log.' }
    return $selected -join ' / '
}

function Get-AvmTerraformApplySummary {
    <#
    .SYNOPSIS
        Return Terraform's 'Apply complete!' or 'Destroy complete!' line.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()] [string] $Text)

    $match = [regex]::Match($Text, '(?m)^(?:Apply|Destroy) complete! Resources: (?<detail>[^\r\n]+?)\.?\s*$')
    if ($match.Success) { return $match.Groups['detail'].Value }
    return 'completed'
}

function Get-AvmTerraformUpgradeCandidateLabel {
    <#
    .SYNOPSIS
        Describe the working tree under test: commit, plus local changes
        outside the test's own workspace.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $GitPath,
        [Parameter(Mandatory)] [string] $Workspace
    )

    $head = Invoke-AvmProcess -FilePath $GitPath -WorkingDirectory $Root -ArgumentList @('rev-parse', '--short', 'HEAD') -Label 'git rev-parse' -IgnoreExitCode
    $paths = [string[]]@('.')
    $relative = [System.IO.Path]::GetRelativePath($Root, $Workspace).Replace('\', '/')
    if (-not [System.IO.Path]::IsPathRooted($relative) -and $relative -notmatch '\A\.\.?(/|\z)') { $paths += ":(exclude,literal)$relative" }
    $status = Invoke-AvmProcess -FilePath $GitPath -WorkingDirectory $Root -ArgumentList (@('status', '--porcelain', '--') + $paths) -Label 'git status' -IgnoreExitCode
    $label = if ($head.ExitCode -eq 0) { ([string]$head.StdOut).Trim() } else { 'working tree' }
    if ($status.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace([string]$status.StdOut)) { $label += ' + local changes' }
    return $label
}

function Get-AvmAzurePrincipalObjectId {
    <#
    .SYNOPSIS
        Return the object ID of the principal the Azure CLI is signed in as.

    .DESCRIPTION
        Reads the oid claim of an ARM access token, which works for users and
        service principals without directory read permissions. The token is
        never logged or returned.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [object] $Cli,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Policy
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $arguments = [string[]]@($Cli.ArgumentPrefix) + @('account', 'get-access-token', '--resource', ($Policy['arm']['endpoint'] + '/'),
        '--query', 'accessToken', '--output', 'tsv', '--only-show-errors')
    $result = Invoke-AvmProcess -FilePath $Cli.Path -ArgumentList $arguments -EnvVars $Cli.EnvVars -Label 'az account get-access-token' -TimeoutSec 60 -IgnoreExitCode
    if ($result.ExitCode -ne 0) {
        throw [AvmConfigurationException]::new("The upgrade test reads Azure through the Azure CLI. Run 'az login' and select the test subscription, then retry.")
    }
    $parts = ([string]$result.StdOut).Trim().Split('.')
    if ($parts.Count -lt 2) {
        throw [AvmConfigurationException]::new('The Azure CLI returned an access token the upgrade test cannot read.')
    }
    $payload = $parts[1].Replace('-', '+').Replace('_', '/')
    $payload = $payload.PadRight($payload.Length + ((4 - $payload.Length % 4) % 4), '=')
    $claims = ConvertFrom-Json -InputObject ([System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload))) -AsHashtable
    $objectId = [guid]::Empty
    if (-not $claims.Contains('oid') -or -not [guid]::TryParse([string]$claims['oid'], [ref]$objectId)) {
        throw [AvmConfigurationException]::new('The Azure CLI access token has no object ID claim.')
    }
    return $objectId.ToString()
}

function Remove-AvmUpgradeLock {
    <#
    .SYNOPSIS
        Remove every management lock in resource groups an upgrade test
        created, and return how many there were.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $ResourceGroupId,
        [Parameter(Mandatory)] [object] $Cli,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Policy
    )

    $endpoint = $Policy['arm']['endpoint']
    $api = $Policy['arm']['lockApiVersion']
    $count = 0
    foreach ($id in $ResourceGroupId) {
        $locks = Invoke-AvmArmRequest -Cli $Cli -Method get -Url "$endpoint$id/providers/Microsoft.Authorization/locks?api-version=$api" -Policy $Policy
        if ($locks.Status -cne 'ok' -or -not $locks.Body.Contains('value')) { continue }
        foreach ($lock in $locks.Body['value']) {
            if (-not $PSCmdlet.ShouldProcess($lock['id'], 'Remove management lock')) { continue }
            $null = Invoke-AvmArmRequest -Cli $Cli -Method delete -Url "$endpoint$($lock['id'])?api-version=$api" -Policy $Policy
            $count++
        }
    }
    return $count
}

function Remove-AvmUpgradeResourceGroup {
    <#
    .SYNOPSIS
        Delete resource groups an upgrade test created, removing their locks first.

    .DESCRIPTION
        Used only when terraform destroy fails. Deletes every management lock in
        each group, waits for Azure to stop enforcing them, then deletes the
        group and waits for completion.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $ResourceGroupId,
        [Parameter(Mandatory)] [object] $Cli,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Policy
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    foreach ($id in $ResourceGroupId) {
        if ($id -notmatch '^/subscriptions/(?<subscription>[^/]+)/resourceGroups/(?<name>[^/]+)$') { continue }
        $name = $Matches['name']
        $subscription = $Matches['subscription']
        if (-not $PSCmdlet.ShouldProcess($id, 'Delete resource group left by a failed upgrade test destroy')) { continue }
        if ((Remove-AvmUpgradeLock -ResourceGroupId $id -Cli $Cli -Policy $Policy -Confirm:$false) -gt 0) { Start-Sleep -Seconds 30 }
        $arguments = [string[]]@($Cli.ArgumentPrefix) + @('group', 'delete', '--name', $name, '--subscription', $subscription, '--yes', '--only-show-errors')
        $delete = Invoke-AvmProcess -FilePath $Cli.Path -ArgumentList $arguments -EnvVars $Cli.EnvVars -Label "az group delete $name" `
            -TimeoutSec $Policy['timeouts']['resourceGroupDeleteSeconds'] -IgnoreExitCode
        [pscustomobject]@{
            Name    = $name
            Outcome = if ($delete.ExitCode -eq 0) { 'deleted' } else { 'delete failed: ' + ([string]$delete.StdErr).Trim() }
        }
    }
}
