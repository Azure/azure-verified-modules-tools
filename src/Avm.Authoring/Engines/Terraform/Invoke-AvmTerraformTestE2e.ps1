function Invoke-AvmTerraformTestE2e {
    <#
    .SYNOPSIS
        Run the terraform end-to-end (e2e) test tier by provisioning, checking
        idempotency, and destroying each example under examples/.

    .DESCRIPTION
        Engine implementation behind Invoke-AvmTestE2e. Unlike the unit and
        integration tiers (which run 'terraform test' against tests/<tier>/),
        the e2e tier exercises the module's *examples* against a real backend:
        it deploys real infrastructure and tears it back down.

        Resolves the 'terraform' binary via Resolve-AvmTool, then:

          1. Enumerates immediate subdirectories of examples/ that contain at
             least one '*.tf' file. Directories carrying a '.e2eignore' marker
             file are skipped. If no runnable example exists, returns a skipped
             envelope with FilesProcessed = 0 without invoking terraform.
          2. Before provisioning, scans every runnable example for a legacy
             shell hook (pre.sh / post.sh). This engine runs PowerShell hooks
             only, so if any '.sh' hook is found it throws an
             AvmConfigurationException naming the offending files and asking
             the author to port them to '.ps1' - fail-fast, before any real
             infrastructure is created.
          3. For each example, in its own working directory:
               a. pre.ps1 hook (if present): run in an isolated 'pwsh -File'
                  subprocess. Isolation means a hook that exports secrets, sets
                  environment variables, or calls 'exit' cannot corrupt the
                  runner or leak into the next example. The hook's convention is
                  to write any secrets terraform needs as KEY=VALUE lines into a
                  '.env' file. A non-zero hook exit is recorded as an Issue and
                  the terraform steps for that example are skipped (its post.ps1
                  still runs).
               b. .env sourcing: after pre.ps1, a '.env' file next to the
                  example (if present) is parsed and its values are passed to
                  every terraform subprocess below via -EnvVars.
               c. terraform init -upgrade -input=false -no-color
                  (a REAL backend init - e2e provisions real resources, so this
                  is NOT the '-backend=false' init the test tiers use). Upgrade
                  mode intentionally allows dependency lock selections to move
                  to newer acceptable versions.
               d. terraform apply -auto-approve -input=false -no-color, with
                  up to -MaxRetry retries on a transient failure. e2e deploys
                  real infrastructure, so an apply fails intermittently on
                  region/SKU capacity rather than on a module defect. When the
                  combined apply output matches a fresh retry rule, the example
                  is destroyed and redeployed. An in-place rule instead retries
                  without destroying the example. Destroying for a fresh retry is
                  required, not cosmetic:
                  example names come from module.naming and do not depend on
                  the region, so re-planning in place would replace the
                  resource group under the same name while name-only dependents
                  (subnets, for example) are planned as unchanged - Azure
                  cascade-deletes those and the apply fails with 'Root object
                  was present, but now absent'. Destroying also drops
                  random_integer.region_index from state, so the next plan
                  re-rolls the region by itself. A retry that fails to destroy
                  aborts rather than deploying over partial state. Each retry
                  records a warning-level Issue, so a recovered example stays
                  green but the flake is still visible.
               e. idempotency: terraform plan -detailed-exitcode -input=false
                  -no-color. Inspect an exit-2 plan as JSON and ignore updates
                  to the generated azapi_resource.telemetry, whose payload
                  intentionally includes plantimestamp(). Other pending
                  resource or output changes are recorded as failures. Never
                  retried: retrying would hide a module that is genuinely not
                  idempotent.
               f. terraform destroy -auto-approve -input=false -no-color. Run
                  whenever init succeeded - including after a failed apply - so
                  a broken run does not leak real Azure resources.
               g. post.ps1 hook (if present): run in an isolated 'pwsh -File'
                  subprocess. Always runs - after a pre-hook failure, an init
                  failure, or a clean pass - so teardown/cleanup happens on
                  every path. A non-zero exit is recorded as an Issue.

        Every terraform or hook failure is captured as an Issue; the aggregate
        Status is 'fail' if any example produced an error-level Issue, otherwise
        'pass'. Warning-level Issues (a recovered transient apply, for example)
        are reported without failing the run. FilesProcessed counts the examples
        that were processed.

        e2e provisions and destroys real cloud resources, so it needs valid
        credentials at runtime (an authenticated 'az' session or ARM_*
        environment variables). The shared Terraform authentication preflight
        checks configuration after pre.ps1 and .env loading, before init.
        Providers still validate credential validity and resource permissions.

    .PARAMETER Context
        Module context produced by Get-AvmModuleContext. Must have
        Ecosystem='terraform'.

    .PARAMETER AllowPathFallback
        Pass through to Resolve-AvmTool.

    .PARAMETER Example
        Restrict the run to the named examples. Accepts either the folder leaf
        ('example-a') or a repo-relative path ('examples/example-a'). Omitted,
        every runnable example is processed sequentially. A name that does not
        exist, or that carries a '.e2eignore' marker, is a hard error.

    .PARAMETER List
        Emit a compact JSON array of runnable example names and return without
        running anything or resolving a terraform binary.

    .PARAMETER MaxRetry
        How many times to retry an example whose 'terraform apply' failed with
        a transient capacity, quota, or region-ineligible error. Defaults to 2
        (up to three attempts in total). 0 disables retries.

    .OUTPUTS
        pscustomobject with Engine, Tool, ToolPath, ToolSource, Status,
        FilesProcessed, Issues.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        $Context,

        [switch] $AllowPathFallback,

        [AllowEmptyCollection()]
        [string[]] $Example = @(),

        [switch] $List,

        [ValidateRange(0, 10)]
        [int] $MaxRetry = 2,

        [ValidateSet('All', 'Cleanup')]
        [string] $Phase = 'All'
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    if ($Context.Ecosystem -ne 'terraform') {
        throw [System.ArgumentException]::new(
            "Invoke-AvmTerraformTestE2e requires a terraform context (got Ecosystem='$($Context.Ecosystem)').")
    }

    $allExamples = @(Get-AvmTerraformE2eExample -Root $Context.Root)

    # F27: discovery must not need a terraform binary, so short-circuit before
    # Resolve-AvmTool and emit nothing but the JSON array.
    if ($List) {
        $names = @($allExamples | Where-Object { -not $_.Ignored } | ForEach-Object { $_.Name })
        return ('[{0}]' -f (($names | ForEach-Object { ConvertTo-Json -InputObject $_ -Compress }) -join ','))
    }

    $selected = @(Select-AvmTerraformE2eExample -Example $allExamples -Selector $Example)

    $tool = Resolve-AvmTool -Name 'terraform' -ModuleRoot $Context.Root -AllowPathFallback:$AllowPathFallback

    $exampleDirs = @($selected)

    if ($exampleDirs.Count -eq 0) {
        $emptyNow = [datetime]::UtcNow
        Write-AvmLog 'no runnable examples found under examples/' -Level Warning
        # See Invoke-AvmTerraformTestSuite: a tier that ran nothing reports
        # 'skipped', so it can never look like a real pass.
        return [pscustomobject][ordered]@{
            Engine         = 'terraform'
            Tool           = ('{0}/{1}' -f $tool.Name, $tool.Version)
            ToolPath       = $tool.Path
            ToolSource     = $tool.Source
            Status         = 'skipped'
            FilesProcessed = 0
            Issues         = @()
            StartTime      = $emptyNow
            EndTime        = $emptyNow
            DurationMs     = 0
        }
    }

    $shHooks = New-Object System.Collections.Generic.List[string]
    foreach ($exampleInfo in $exampleDirs) {
        foreach ($hookName in @('pre', 'post')) {
            $shPath = Join-Path $exampleInfo.Path ('{0}.sh' -f $hookName)
            if (Test-Path -LiteralPath $shPath -PathType Leaf) {
                $shHooks.Add(('examples/{0}/{1}.sh' -f $exampleInfo.Name, $hookName))
            }
        }
    }
    if ($shHooks.Count -gt 0) {
        throw [AvmConfigurationException]::new(
            ("The terraform e2e engine runs PowerShell hooks only. Refactor these shell hooks to '.ps1': {0}" -f ($shHooks -join ', ')))
    }

    $pwshPath = [Environment]::ProcessPath
    if ([string]::IsNullOrWhiteSpace($pwshPath)) {
        $pwshCmd = Get-Command -Name 'pwsh' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        $pwshPath = if ($pwshCmd) { $pwshCmd.Source } else { 'pwsh' }
    }

    $issues = New-Object System.Collections.Generic.List[object]
    $runStart = [datetime]::UtcNow

    $exampleIndex = 0
    foreach ($exampleInfo in $exampleDirs) {
        $exampleDir = $exampleInfo.Path
        $rel = ('examples/{0}' -f $exampleInfo.Name)
        $exampleIndex++
        $exampleStart = [datetime]::UtcNow
        $exampleIssueCount = $issues.Count
        Write-AvmLog ('example {0}/{1}: {2} (started {3})' -f $exampleIndex, $exampleDirs.Count, $rel, (Format-AvmTimestamp -Timestamp $exampleStart)) -Level Info

        $preOk = $true
        $preHook = if ($Phase -eq 'All') {
            Invoke-AvmE2eHook -PwshPath $pwshPath -HookPath (Join-Path $exampleDir 'pre.ps1') -WorkingDirectory $exampleDir -Label ('{0}: pre.ps1' -f $rel) -StreamOutput
        }
        else { $null }
        if ($null -ne $preHook -and $preHook.ExitCode -ne 0) {
            $detail = if ($preHook.StdErr) { $preHook.StdErr.Trim() } elseif ($preHook.StdOut) { $preHook.StdOut.Trim() } else { '' }
            $issues.Add((New-AvmE2eIssue -File ('{0}/pre.ps1' -f $rel) -Message ('pre.ps1 hook failed (exit {0}): {1}' -f $preHook.ExitCode, $detail)))
            $preOk = $false
        }

        if ($preOk) {
            $envVars = ConvertFrom-AvmDotEnv -Path (Join-Path $exampleDir '.env')
            try {
                $envVars = Get-AvmTerraformAuthenticationEnvironment -Environment $envVars
            }
            catch [AvmConfigurationException] {
                $issues.Add((New-AvmE2eIssue -File $rel -Message $_.Exception.Message))
                $preOk = $false
            }
        }

        $originPath = Join-Path $exampleDir '.avm-e2e-origin-tags.json'
        if ($preOk) {
            $modulePath = if ($env:GITHUB_WORKSPACE) {
                [IO.Path]::GetRelativePath($env:GITHUB_WORKSPACE, $Context.Root).Replace('\', '/')
            }
            else { $Context.Root }
            $resourceTags = $null
            if ($Phase -eq 'Cleanup' -and (Test-Path -LiteralPath $originPath -PathType Leaf)) {
                try {
                    $resourceTags = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $originPath -Raw -ErrorAction Stop) `
                        -AsHashtable -ErrorAction Stop
                }
                catch {
                    Write-AvmLog -Level Warning -Message 'Terraform origin tags were unreadable; cleanup will use current run evidence.'
                }
            }
            if ($null -eq $resourceTags) {
                $resourceTags = Get-AvmTestResourceGroupTag -ModulePath $modulePath -TestName $exampleInfo.Name
            }
            if ($Phase -eq 'All') {
                try {
                    [IO.File]::WriteAllText(
                        $originPath,
                        (ConvertTo-Json -InputObject $resourceTags -Depth 3 -Compress),
                        [Text.UTF8Encoding]::new($false)
                    )
                }
                catch {
                    Write-AvmLog -Level Warning -Message 'Terraform origin tags could not be persisted for cancellation recovery.'
                }
            }
            if ($Phase -eq 'Cleanup') {
                try {
                    $cleanup = Invoke-AvmTerraformE2eCleanup -ToolPath $tool.Path `
                        -WorkingDirectory $exampleDir -Environment $envVars -ResourceTags $resourceTags -Label $rel `
                        -SkipWhenStateAbsent
                    if ($cleanup.TagErrors.Count -gt 0) {
                        $message = 'resource-group origin tagging was incomplete: {0}' -f ($cleanup.TagErrors -join '; ')
                        $issues.Add((New-AvmE2eIssue -File $rel -Severity warning -Message $message))
                    }
                    if ($cleanup.DestroyResult -and $cleanup.DestroyResult.ExitCode -ne 0) {
                        $detail = if ($cleanup.DestroyResult.StdErr) { $cleanup.DestroyResult.StdErr.Trim() }
                        else { $cleanup.DestroyResult.StdOut.Trim() }
                        $message = 'terraform cancellation cleanup failed (exit {0}): {1}' -f $cleanup.DestroyResult.ExitCode, $detail
                        $issues.Add((New-AvmE2eIssue -File $rel -Message $message))
                    }
                    elseif (Test-Path -LiteralPath $originPath -PathType Leaf) {
                        Remove-Item -LiteralPath $originPath -Force -ErrorAction Stop
                    }
                }
                catch {
                    $message = 'terraform cancellation cleanup failed: {0}' -f $_.Exception.Message
                    $issues.Add((New-AvmE2eIssue -File $rel -Message $message))
                }
                continue
            }
        }

        if ($preOk) {
            $init = Invoke-AvmProcess `
                -FilePath $tool.Path `
                -ArgumentList @('init', '-upgrade', '-input=false', '-no-color') `
                -Label ('{0}: terraform init' -f $rel) `
                -WorkingDirectory $exampleDir `
                -EnvVars $envVars `
                -StreamOutput `
                -IgnoreExitCode `
                -RetryNetworkFailure

            if ($init.ExitCode -ne 0) {
                $detail = if ($init.StdErr) { $init.StdErr.Trim() } elseif ($init.StdOut) { $init.StdOut.Trim() } else { '' }
                $issues.Add((New-AvmE2eIssue -File $rel -Message ('terraform init failed (exit {0}): {1}' -f $init.ExitCode, $detail)))
            }
            else {
                $applyArgs = @('apply', '-auto-approve', '-input=false', '-no-color')
                $destroyArgs = @('destroy', '-auto-approve', '-input=false', '-no-color')

                $attempt = 0
                $applyOk = $false
                $retryAborted = $false
                $apply = $null

                while ($true) {
                    $apply = Invoke-AvmProcess `
                        -FilePath $tool.Path `
                        -ArgumentList $applyArgs `
                        -Label ('{0}: terraform apply' -f $rel) `
                        -WorkingDirectory $exampleDir `
                        -EnvVars $envVars `
                        -StreamOutput `
                        -IgnoreExitCode

                    if ($apply.ExitCode -eq 0) {
                        $applyOk = $true
                        break
                    }

                    $combined = [string]$apply.StdOut + "`n`n" + [string]$apply.StdErr
                    if ($attempt -ge $MaxRetry) {
                        break
                    }
                    $retryMode = Get-AvmTerraformRetryMode -Output $combined
                    if (-not $retryMode) { break }

                    $attempt++

                    if ($retryMode -eq 'Fresh') {
                        $retryDestroy = Invoke-AvmProcess `
                            -FilePath $tool.Path `
                            -ArgumentList $destroyArgs `
                            -Label ('{0}: terraform destroy (retry {1})' -f $rel, ($attempt)) `
                            -WorkingDirectory $exampleDir `
                            -EnvVars $envVars `
                            -StreamOutput `
                            -IgnoreExitCode

                        if ($retryDestroy.ExitCode -ne 0) {
                            $detail = if ($retryDestroy.StdErr) { $retryDestroy.StdErr.Trim() } elseif ($retryDestroy.StdOut) { $retryDestroy.StdOut.Trim() } else { '' }
                            $message = 'retry {0} aborted: terraform destroy failed (exit {1}), refusing to redeploy over partial state: {2}' -f $attempt, $retryDestroy.ExitCode, $detail
                            $issues.Add((New-AvmE2eIssue -File $rel -Message $message))
                            $retryAborted = $true
                            break
                        }

                        $message = 'terraform apply hit a transient capacity error (exit {0}); destroyed and retrying ({1} of {2}).' -f $apply.ExitCode, $attempt, $MaxRetry
                    }
                    else {
                        $message = 'terraform apply hit a transient error (exit {0}); retrying in place ({1} of {2}).' -f $apply.ExitCode, $attempt, $MaxRetry
                    }
                    $issues.Add((New-AvmE2eIssue -File $rel -Severity 'warning' -Message $message))
                }

                if (-not $applyOk -and -not $retryAborted) {
                    $detail = if ($apply.StdErr) { $apply.StdErr.Trim() } elseif ($apply.StdOut) { $apply.StdOut.Trim() } else { '' }
                    $exhausted = if ($attempt -gt 0) { (' after {0} retries' -f $attempt) } else { '' }
                    $message = 'terraform apply failed (exit {0}){1}: {2}' -f $apply.ExitCode, $exhausted, $detail
                    $issues.Add((New-AvmE2eIssue -File $rel -Message $message))
                }

                if ($applyOk) {
                    $planPath = Join-Path $exampleDir ('.avm-e2e-idempotency-{0}.tfplan' -f [Guid]::NewGuid().ToString('N'))
                    try {
                        $plan = Invoke-AvmProcess `
                            -FilePath $tool.Path `
                            -ArgumentList @('plan', '-detailed-exitcode', '-input=false', '-no-color', "-out=$planPath") `
                            -Label ('{0}: terraform plan (idempotency)' -f $rel) `
                            -WorkingDirectory $exampleDir `
                            -EnvVars $envVars `
                            -StreamOutput `
                            -IgnoreExitCode

                        # -detailed-exitcode: 0 = no changes, 2 = changes, 1 = error.
                        if ($plan.ExitCode -eq 2) {
                            $shownPlan = Invoke-AvmProcess `
                                -FilePath $tool.Path `
                                -ArgumentList @('show', '-json', $planPath) `
                                -Label ('{0}: terraform show (idempotency)' -f $rel) `
                                -WorkingDirectory $exampleDir `
                                -EnvVars $envVars `
                                -IgnoreExitCode

                            $inspectionError = $null
                            $pendingChanges = @()
                            if ($shownPlan.ExitCode -ne 0) {
                                $detail = if ($shownPlan.StdErr) { $shownPlan.StdErr.Trim() } elseif ($shownPlan.StdOut) { $shownPlan.StdOut.Trim() } else { '' }
                                $inspectionError = 'terraform show failed (exit {0}): {1}' -f $shownPlan.ExitCode, $detail
                            }
                            elseif (-not (Test-Json -Json ([string]$shownPlan.StdOut) -ErrorAction SilentlyContinue)) {
                                $inspectionError = 'terraform show returned invalid plan JSON.'
                            }
                            else {
                                $planDocument = ConvertFrom-Json -InputObject ([string]$shownPlan.StdOut) -AsHashtable -ErrorAction Stop
                                if ($planDocument -isnot [System.Collections.IDictionary] -or
                                    $planDocument['resource_changes'] -isnot [System.Collections.IList] -or
                                    $planDocument['output_changes'] -isnot [System.Collections.IDictionary]) {
                                    $inspectionError = 'terraform show returned an incomplete plan document.'
                                }
                                else {
                                    foreach ($change in $planDocument['resource_changes']) {
                                        if ($change -isnot [System.Collections.IDictionary] -or
                                            $change['change'] -isnot [System.Collections.IDictionary] -or
                                            $change['change']['actions'] -isnot [System.Collections.IList]) {
                                            $inspectionError = 'terraform show returned an uninspectable resource change.'
                                            break
                                        }

                                        $address = [string]$change['address']
                                        $actions = @($change['change']['actions'])
                                        if ($address -match '(?:^|\.)azapi_resource\.telemetry(?:\[[^\]]+\])?$' -or
                                            ($actions.Count -eq 1 -and $actions[0] -in @('no-op', 'read'))) {
                                            continue
                                        }
                                        $pendingChanges += $address
                                    }

                                    if (-not $inspectionError) {
                                        foreach ($outputChange in $planDocument['output_changes'].Values) {
                                            if ($outputChange -isnot [System.Collections.IDictionary] -or
                                                $outputChange['actions'] -isnot [System.Collections.IList]) {
                                                $inspectionError = 'terraform show returned an uninspectable output change.'
                                                break
                                            }

                                            $actions = @($outputChange['actions'])
                                            if ($actions.Count -gt 0 -and
                                                -not ($actions.Count -eq 1 -and $actions[0] -eq 'no-op')) {
                                                $pendingChanges += 'output'
                                            }
                                        }
                                    }
                                }
                            }

                            if ($inspectionError) {
                                $issues.Add((New-AvmE2eIssue -File $rel -Message ('idempotency plan inspection failed: {0}' -f $inspectionError)))
                            }
                            elseif ($pendingChanges.Count -gt 0) {
                                $issues.Add((New-AvmE2eIssue -File $rel -Message 'idempotency check failed: a second plan reported pending changes outside generated telemetry (exit 2).'))
                            }
                        }
                        elseif ($plan.ExitCode -ne 0) {
                            $detail = if ($plan.StdErr) { $plan.StdErr.Trim() } elseif ($plan.StdOut) { $plan.StdOut.Trim() } else { '' }
                            $issues.Add((New-AvmE2eIssue -File $rel -Message ('idempotency plan errored (exit {0}): {1}' -f $plan.ExitCode, $detail)))
                        }
                    }
                    finally {
                        if (Test-Path -LiteralPath $planPath -PathType Leaf) {
                            try {
                                Remove-Item -LiteralPath $planPath -Force -ErrorAction Stop
                            }
                            catch {
                                $issues.Add((New-AvmE2eIssue -File $rel -Message ('idempotency plan cleanup failed: {0}' -f $_.Exception.Message)))
                            }
                        }
                    }
                }

                try {
                    $cleanup = Invoke-AvmTerraformE2eCleanup -ToolPath $tool.Path `
                        -WorkingDirectory $exampleDir -Environment $envVars -ResourceTags $resourceTags -Label $rel
                    if ($cleanup.TagErrors.Count -gt 0) {
                        $message = 'resource-group origin tagging was incomplete: {0}' -f ($cleanup.TagErrors -join '; ')
                        $issues.Add((New-AvmE2eIssue -File $rel -Severity warning -Message $message))
                    }
                    if ($cleanup.DestroyResult.ExitCode -ne 0) {
                        $detail = if ($cleanup.DestroyResult.StdErr) { $cleanup.DestroyResult.StdErr.Trim() }
                        elseif ($cleanup.DestroyResult.StdOut) { $cleanup.DestroyResult.StdOut.Trim() }
                        else { '' }
                        $message = 'terraform destroy failed (exit {0}): {1}' -f $cleanup.DestroyResult.ExitCode, $detail
                        $issues.Add((New-AvmE2eIssue -File $rel -Message $message))
                    }
                    elseif (Test-Path -LiteralPath $originPath -PathType Leaf) {
                        Remove-Item -LiteralPath $originPath -Force -ErrorAction Stop
                    }
                }
                catch {
                    $message = 'terraform cleanup preparation failed: {0}' -f $_.Exception.Message
                    $issues.Add((New-AvmE2eIssue -File $rel -Message $message))
                }
            }
        }

        $postHook = if ($Phase -eq 'All') {
            Invoke-AvmE2eHook -PwshPath $pwshPath -HookPath (Join-Path $exampleDir 'post.ps1') -WorkingDirectory $exampleDir -Label ('{0}: post.ps1' -f $rel) -StreamOutput
        }
        else { $null }
        if ($null -ne $postHook -and $postHook.ExitCode -ne 0) {
            $detail = if ($postHook.StdErr) { $postHook.StdErr.Trim() } elseif ($postHook.StdOut) { $postHook.StdOut.Trim() } else { '' }
            $issues.Add((New-AvmE2eIssue -File ('{0}/post.ps1' -f $rel) -Message ('post.ps1 hook failed (exit {0}): {1}' -f $postHook.ExitCode, $detail)))
        }

        $exampleEnd = [datetime]::UtcNow
        $newErrors = @($issues.ToArray() | Select-Object -Skip $exampleIssueCount | Where-Object { $_.Severity -eq 'error' }).Count
        $exampleStatus = if ($newErrors -gt 0) { 'fail' } else { 'pass' }
        Write-AvmLog ('example {0}/{1}: {2} -> {3} ({4})' -f $exampleIndex, $exampleDirs.Count, $rel, $exampleStatus, (Format-AvmDuration -Duration ($exampleEnd - $exampleStart))) -Level Info
    }

    $runEnd = [datetime]::UtcNow
    $status = if ($issues | Where-Object { $_.Severity -eq 'error' }) { 'fail' } else { 'pass' }

    return [pscustomobject][ordered]@{
        Engine         = 'terraform'
        Tool           = ('{0}/{1}' -f $tool.Name, $tool.Version)
        ToolPath       = $tool.Path
        ToolSource     = $tool.Source
        Status         = $status
        FilesProcessed = $exampleDirs.Count
        Issues         = $issues.ToArray()
        StartTime      = $runStart
        EndTime        = $runEnd
        DurationMs     = [int]([math]::Round(($runEnd - $runStart).TotalMilliseconds))
    }
}

function New-AvmE2eIssue {
    <#
    .SYNOPSIS
        Build a shared-shape Issue object for the e2e engine.

    .DESCRIPTION
        Defaults to 'error' severity. Pass -Severity 'warning' for something
        worth reporting that must not fail the run, such as an apply that was
        recovered by a retry.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Factory function; returns a new pscustomobject and mutates no external state.')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [string] $File,

        [Parameter(Mandatory)]
        [string] $Message,

        [ValidateSet('error', 'warning')]
        [string] $Severity = 'error'
    )

    [pscustomobject][ordered]@{
        File     = $File
        Line     = 0
        Column   = 0
        Severity = $Severity
        Code     = ''
        Message  = $Message
    }
}

function Invoke-AvmE2eHook {
    <#
    .SYNOPSIS
        Run an optional per-example PowerShell hook in an isolated subprocess.

    .DESCRIPTION
        Returns $null when the hook file is absent (the common case), otherwise
        the Invoke-AvmProcess result object. The hook runs as
        'pwsh -NoProfile -NonInteractive -File <hook>' with the example as its
        working directory, so its exit code, secrets, and environment changes
        stay contained and cannot corrupt the runner or leak into the next
        example. Hooks deliberately do NOT receive terraform's -EnvVars; a hook
        author communicates with terraform through a '.env' file instead.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [string] $PwshPath,

        [Parameter(Mandatory)]
        [string] $HookPath,

        [Parameter(Mandatory)]
        [string] $WorkingDirectory,

        [string] $Label,

        [switch] $StreamOutput
    )

    if (-not (Test-Path -LiteralPath $HookPath -PathType Leaf)) {
        return $null
    }

    $effectiveLabel = if ([string]::IsNullOrWhiteSpace($Label)) { Split-Path -Path $HookPath -Leaf } else { $Label }

    return Invoke-AvmProcess `
        -FilePath $PwshPath `
        -ArgumentList @('-NoProfile', '-NonInteractive', '-File', $HookPath) `
        -WorkingDirectory $WorkingDirectory `
        -Label $effectiveLabel `
        -StreamOutput:$StreamOutput `
        -IgnoreExitCode
}
