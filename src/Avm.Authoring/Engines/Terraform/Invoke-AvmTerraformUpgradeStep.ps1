function Get-AvmTerraformUpgradeEnvironment {
    <#
    .SYNOPSIS
        Resolve the test environment's MaPoTF overrides, if any.

    .DESCRIPTION
        Test subscriptions can impose rules that release examples were never
        written for, such as Azure Policy requiring a tag on every public IP.
        An environment directory holds MaPoTF files that adapt release
        examples to those rules before the baseline deploys. The directory
        comes from -Path or the policy's environment variable. Returns $null
        when neither is set.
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

    $resolved = if ($Path) { $Path } else { [Environment]::GetEnvironmentVariable($Policy['environmentVariable']) }
    if ([string]::IsNullOrWhiteSpace($resolved)) { return $null }
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($resolved)
    if (-not (Test-Path -LiteralPath $full -PathType Container)) {
        throw [AvmConfigurationException]::new("Upgrade test environment directory '$full' does not exist.")
    }
    $files = @(Get-ChildItem -LiteralPath $full -Filter '*.mptf.hcl' -File | Sort-Object -Property Name)
    if ($files.Count -eq 0) {
        throw [AvmConfigurationException]::new("Upgrade test environment directory '$full' has no .mptf.hcl files.")
    }
    return [pscustomobject][ordered]@{
        Path      = $full
        Files     = [string[]]@($files | ForEach-Object Name)
        FullNames = [string[]]@($files | ForEach-Object FullName)
        Text      = ($files | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join "`n"
    }
}

function Get-AvmTerraformUpgradeEnvironmentVariable {
    <#
    .SYNOPSIS
        Build the MaPoTF variables an environment's overrides declare.

    .DESCRIPTION
        avm_module_variables lists the inputs both the release and the new
        module declare, so an override only sets inputs that survive the
        upgrade. avm_root_calls lists the example's calls to the module root.
        A variable is passed only when an override file declares it.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)] [pscustomobject] $Environment,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $RootCall,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $ReleaseVariable,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $CandidateVariable
    )

    $variables = [ordered]@{}
    if ($Environment.Text -match 'variable\s+"avm_module_variables"') {
        $shared = [System.Collections.Generic.List[string]]::new()
        foreach ($name in $ReleaseVariable.Keys) {
            if ($CandidateVariable.Contains($name)) { $shared.Add([string]$name) }
        }
        $shared.Sort([System.StringComparer]::Ordinal)
        $variables['avm_module_variables'] = ConvertTo-Json -InputObject $shared.ToArray() -Compress
    }
    if ($Environment.Text -match 'variable\s+"avm_root_calls"') {
        $variables['avm_root_calls'] = ConvertTo-Json -InputObject ([string[]]@($RootCall | ForEach-Object Name)) -Compress
    }
    return $variables
}

function Select-AvmTerraformUpgradeAlternate {
    <#
    .SYNOPSIS
        Pick the release example to try when another example's baseline failed.

    .DESCRIPTION
        Prefers the untried example that exercises the most of the failed
        example's features, then the defaults scenario, then the name in
        ordinal order. When the failed example exercised features, only
        examples sharing at least one of them qualify.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Candidate,
        [Parameter(Mandatory)] [pscustomobject] $Failed,
        [AllowEmptyCollection()] [string[]] $Exclude = @()
    )

    $ranked = foreach ($item in $Candidate) {
        if ($Exclude -ccontains $item.Name -or $item.Name -ceq $Failed.Name) { continue }
        $overlap = @($item.Keys | Where-Object { $Failed.Keys -ccontains $_ }).Count
        if ($Failed.Keys.Count -gt 0 -and $overlap -eq 0) { continue }
        [pscustomobject]@{ Item = $item; Overlap = $overlap; Defaults = [int]($item.Scenario -ceq 'defaults') }
    }
    $best = @($ranked) | Sort-Object -Property @{ Expression = 'Overlap'; Descending = $true }, @{ Expression = 'Defaults'; Descending = $true }, @{ Expression = { $_.Item.Name } } |
        Select-Object -First 1
    if ($null -eq $best) { return $null }
    return $best.Item
}

function ConvertTo-AvmHclValue {
    <#
    .SYNOPSIS
        Render a JSON-shaped value as an HCL literal.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()] [object] $Value,
        [int] $Indent = 0
    )

    $pad = ' ' * $Indent
    if ($null -eq $Value) { return 'null' }
    if ($Value -is [bool]) { return $Value.ToString().ToLowerInvariant() }
    if ($Value -is [string]) { return ConvertTo-Json -InputObject $Value -Compress }
    if ($Value -is [System.Collections.IDictionary]) {
        if ($Value.Count -eq 0) { return '{}' }
        $lines = foreach ($key in $Value.Keys) {
            '{0}  {1} = {2}' -f $pad, $key, (ConvertTo-AvmHclValue -Value $Value[$key] -Indent ($Indent + 2))
        }
        return "{`n" + ($lines -join "`n") + "`n$pad}"
    }
    if ($Value -is [System.Collections.IList]) {
        return '[' + ((@($Value) | ForEach-Object { ConvertTo-AvmHclValue -Value $_ -Indent $Indent }) -join ', ') + ']'
    }
    return [string]$Value
}

function Get-AvmTerraformUpgradeDay2 {
    <#
    .SYNOPSIS
        Build the generic day-2 change made after the upgrade.

    .DESCRIPTION
        Upgrade applies mostly rewrite what Azure already has, so they cannot
        show the races a consumer meets on their next change. One call that
        takes role assignments, injected or written as a literal map, gets an
        extra role assignment for a user-assigned identity created in the same
        apply. AzureRM retried PrincipalNotFound while the new principal
        replicated; a module that does not fails here. The identity goes in
        the resource group of the call's parent when that parent is a
        reference the policy recognises. A tag is added to each call's tags,
        through merge() when the call passes them as an expression, which
        catches PUTs that drop inline children. Existing role assignments are
        left as they are: AzureRM before 5.2.0 replaced an assignment on any
        change, so editing one would flag behaviour the release shares. All
        of it applies in one apply. Skipped lists each part that could not be
        made and why, so the report never hides a missing day-2 change.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $RootCall,
        [Parameter(Mandatory)] [pscustomobject] $Injection,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $CandidateVariable,
        [Parameter(Mandatory)] [string] $ExampleDirectory,
        [Parameter(Mandatory)] [pscustomobject] $Configuration,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Policy
    )

    $result = [pscustomobject][ordered]@{ Content = $null; Notes = [string[]]@(); Skipped = [string[]]@() }
    if (-not $Configuration.Day2) {
        $result.Skipped = [string[]]@(('Turned off by "day2": false in {0}.' -f $Policy['moduleConfigurationPath']))
        return $result
    }
    if ($RootCall.Count -eq 0) {
        $result.Skipped = [string[]]@('The example does not call the module root.')
        return $result
    }

    $day2 = $Policy['day2']
    $inputs = $Policy['inputs']
    $exampleText = (Get-ChildItem -LiteralPath $ExampleDirectory -Filter '*.tf' -File | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join "`n"
    $hasAzapi = $exampleText -match '(?i)source\s*=\s*"(?:registry\.terraform\.io/)?azure/azapi"'
    $hasTerraformBlock = $exampleText -match '(?m)^terraform\s*\{'
    $transforms = [System.Collections.Generic.List[string]]::new()
    $notes = [System.Collections.Generic.List[string]]::new()
    $skipped = [System.Collections.Generic.List[string]]::new()
    $roleSkips = [System.Collections.Generic.List[string]]::new()
    $takesRoles = $CandidateVariable.Contains($inputs['roleAssignments'])
    $takesTags = $CandidateVariable.Contains('tags')
    $identityAdded = $false
    $literalMap = '^\{(?!\s*for\s)'
    foreach ($call in $RootCall) {
        $label = 'avm_upgrade_day2_' + ($call.Name -replace '[^A-Za-z0-9_]', '_')
        if ($takesRoles -and -not $identityAdded) {
            $roles = if ($call.Inputs.Contains($inputs['roleAssignments'])) { ([string]$call.Inputs[$inputs['roleAssignments']]).Trim() } else { $null }
            $parent = $null
            if ($call.Inputs.Contains($inputs['parentId'])) {
                $candidate = ([string]$call.Inputs[$inputs['parentId']]).Trim()
                if ($candidate -match $day2['identityParentPattern']) { $parent = $candidate }
            }
            elseif ($call.Inputs.Contains($inputs['resourceGroupName'])) {
                $match = [regex]::Match(([string]$call.Inputs[$inputs['resourceGroupName']]).Trim(), $Policy['parentIdRewritePattern'])
                if ($match.Success) { $parent = $match.Groups['reference'].Value + '.id' }
            }
            $location = if ($call.Inputs.Contains('location')) { ([string]$call.Inputs['location']).Trim() } else { $null }
            # MaPoTF drops the quotes of a plain string such as "eastus".
            if ($location -match '^[A-Za-z0-9 ]+$') { $location = '"{0}"' -f $location }
            $skip = if ($null -eq $roles -and $Injection.RoleCalls -cnotcontains $call.Name) { 'it sets no role assignments and none were injected' }
            elseif ($null -ne $roles -and $roles -notmatch $literalMap) { 'it passes role assignments as an expression the test does not edit' }
            elseif ($call.PSObject.Properties['Iterated'] -and $call.Iterated) { 'it uses for_each or count' }
            elseif (-not $parent) { "its parent isn't a resource group reference the policy recognises" }
            elseif (-not $location) { 'it sets no location' }
            elseif ("$parent $location" -match '\b(?:each|count)\.') { 'its parent or location depends on each or count' }
            elseif (-not ($hasAzapi -or $hasTerraformBlock)) { 'the example has no terraform block to add the AzAPI provider to' }
            if ($skip) {
                $roleSkips.Add(('No new-principal role assignment on module.{0}: {1}.' -f $call.Name, $skip))
            }
            else {
                $transforms.Add((@(
                            ('transform "update_in_place" "{0}_roles" {{' -f $label),
                            ('  target_block_address    = "module.{0}"' -f $call.Name),
                            '  merge_object_attributes = true',
                            '  asraw {',
                            ('    {0} = {{' -f $inputs['roleAssignments']),
                            ('      {0} = {{' -f $day2['newPrincipalRoleAssignmentKey']),
                            ('        role_definition_id_or_name = "{0}"' -f $day2['newPrincipalRole']),
                            ('        principal_id               = azapi_resource.{0}.output.properties.principalId' -f $day2['identityResourceName']),
                            '      }',
                            '    }',
                            '  }',
                            '}') -join "`n"))
                $suffix = [guid]::NewGuid().ToString('N').Substring(0, 6)
                $transforms.Add((@(
                            ('transform "new_block" "{0}" {{' -f $day2['identityResourceName']),
                            '  new_block_type = "resource"',
                            '  filename       = "avm_upgrade_test.tf"',
                            ('  labels         = ["azapi_resource", "{0}"]' -f $day2['identityResourceName']),
                            '  asraw {',
                            ('    type      = "{0}"' -f $day2['identityType']),
                            ('    name      = "id-avmupg-{0}"' -f $suffix),
                            ('    parent_id = regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+", {0})' -f $parent),
                            ('    location  = {0}' -f $location),
                            ('    body = {{ properties = {0} }}' -f (ConvertTo-AvmHclValue -Value $day2['identityProperties'] -Indent 4)),
                            '    response_export_values    = ["properties.principalId"]',
                            '    schema_validation_enabled = false',
                            '  }',
                            '}') -join "`n"))
                if (-not $hasAzapi) {
                    $transforms.Add((@(
                                'transform "update_in_place" "avm_upgrade_day2_azapi_provider" {',
                                '  target_block_address    = "terraform"',
                                '  merge_object_attributes = true',
                                '  asraw {',
                                '    required_providers {',
                                '      azapi = {',
                                '        source = "Azure/azapi"',
                                '      }',
                                '    }',
                                '  }',
                                '}') -join "`n"))
                }
                $identityAdded = $true
                $notes.Add(('added a role assignment for a user-assigned identity created in the same apply to module.{0}' -f $call.Name))
            }
        }
        if ($takesTags) {
            $tags = if ($call.Inputs.Contains('tags')) { ([string]$call.Inputs['tags']).Trim() } else { $null }
            $tag = '{{ {0} = "{1}" }}' -f $day2['tagKey'], $day2['tagValue']
            $literal = $null -eq $tags -or $tags -match $literalMap
            $lines = @(('transform "update_in_place" "{0}_tags" {{' -f $label), ('  target_block_address    = "module.{0}"' -f $call.Name))
            if ($literal) { $lines += '  merge_object_attributes = true' }
            $value = if ($literal) { $tag } else { 'merge({0}, {1})' -f $tags, $tag }
            $transforms.Add((($lines + @('  asraw {', ('    tags = {0}' -f $value), '  }', '}')) -join "`n"))
            $notes.Add(('set tag {0} on module.{1}' -f $day2['tagKey'], $call.Name))
        }
    }
    if (-not $takesRoles) {
        $skipped.Add('No new-principal role assignment: the module has no role_assignments input.')
    }
    elseif (-not $identityAdded) {
        $skipped.AddRange($roleSkips)
    }
    if (-not $takesTags) {
        $skipped.Add('No tag: the module has no tags input.')
    }
    if ($transforms.Count -gt 0) {
        $result.Content = ($transforms -join "`n`n") + "`n"
    }
    $result.Notes = $notes.ToArray()
    $result.Skipped = $skipped.ToArray()
    return $result
}

function Read-AvmTerraformUpgradeConfiguration {
    <#
    .SYNOPSIS
        Read an example's Terraform files, so a change to them can be undone.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)] [string] $Directory)

    $files = @{}
    foreach ($file in @(Get-ChildItem -LiteralPath $Directory -Filter '*.tf' -File)) {
        $files[$file.FullName] = [System.IO.File]::ReadAllText($file.FullName)
    }
    return $files
}

function Restore-AvmTerraformUpgradeConfiguration {
    <#
    .SYNOPSIS
        Put an example's Terraform files back as they were read.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Directory,
        [Parameter(Mandatory)] [hashtable] $Configuration
    )

    foreach ($file in @(Get-ChildItem -LiteralPath $Directory -Filter '*.tf' -File)) {
        if (-not $Configuration.ContainsKey($file.FullName)) { Remove-Item -LiteralPath $file.FullName -Force }
    }
    foreach ($path in $Configuration.Keys) {
        [System.IO.File]::WriteAllText($path, $Configuration[$path], [System.Text.UTF8Encoding]::new($false))
    }
}
function Get-AvmTerraformUpgradeDay2Summary {
    <#
    .SYNOPSIS
        Describe the day-2 change for the report.

    .DESCRIPTION
        Lists the changes made and their result, then each part that was
        skipped and why. When nothing was changed the summary starts with
        "Not run", so a passing report never hides a day-2 change that did
        not happen.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowEmptyCollection()] [string[]] $Note = @(),
        [AllowEmptyCollection()] [string[]] $Skipped = @(),
        [string] $Result
    )

    $summary = if ($Note.Count -gt 0) { '{0}: {1}.' -f ($Note -join '; '), $Result } else { 'Not run.' }
    return ((@($summary) + $Skipped) -join ' ')
}

function Invoke-AvmTerraformUpgradeChange {
    <#
    .SYNOPSIS
        Plan, check and apply a follow-up change, then plan again.

    .DESCRIPTION
        Used for the day-2 and forced-replacement steps. The plan fails the
        test when it destroys or replaces an Azure resource the step does not
        allow, unless -Noise, the changes earlier plans made, already did so
        at that address, or when it creates one unless -AllowCreate is set.
        The apply must succeed and the next plan must be clean, apart from
        changes in -Noise. When every error comes from resources the
        test itself added (-SetupAddress), the failure says nothing about the
        module and is reported for review. AzAPI resources created at an
        address ending in -RetryAddressSuffix must retry -RetryError: the
        failure it guards against depends on timing, so its absence is
        reported for review on every run. When that failure happens it fails
        the test only if the role assignments of -Release, the resources the
        release deployed, do retry the error. A change that does not plan is
        undone by putting -Configuration back, because it would break
        destroy too.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [ValidateSet('day2', 'replacement')] [string] $Name,
        [Parameter(Mandatory)] [string] $TerraformPath,
        [Parameter(Mandatory)] [string] $Directory,
        [Parameter(Mandatory)] [hashtable] $EnvVars,
        [Parameter(Mandatory)] [string] $CaseRoot,
        [Parameter(Mandatory)] [hashtable] $Configuration,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Policy,
        [Parameter(Mandatory)] [string] $Label,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[object]] $Findings,
        [AllowEmptyCollection()] [object[]] $Noise = @(),
        [AllowEmptyCollection()] [string[]] $SetupAddress = @(),
        [string] $RetryAddressSuffix,
        [string] $RetryError,
        [AllowEmptyCollection()] [object[]] $Release = @(),
        [switch] $AllowCreate,
        [switch] $AllowReplace
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $init = Invoke-AvmTerraformUpgradeInit -TerraformPath $TerraformPath -Directory $Directory -EnvVars $EnvVars -Label "${Label}: terraform init ($Name)"
    if ($init.ExitCode -ne 0) {
        Restore-AvmTerraformUpgradeConfiguration -Directory $Directory -Configuration $Configuration
        $Findings.Add((New-AvmUpgradeFinding -Rule "$Name-init-failed" -Severity 'fail' -Message (Get-AvmTerraformErrorExcerpt -Text ($init.StdOut + "`n" + $init.StdErr))))
        return 'init failed'
    }
    $planPath = Join-Path $CaseRoot "$Name.tfplan"
    $plan = Invoke-AvmTerraformUpgradePlan -TerraformPath $TerraformPath -Directory $Directory -EnvVars $EnvVars -PlanPath $planPath -Policy $Policy -Label "${Label}: terraform plan ($Name)"
    if ($plan.ExitCode -eq 1) {
        Restore-AvmTerraformUpgradeConfiguration -Directory $Directory -Configuration $Configuration
        if (Test-AvmTerraformUpgradeSetupFailure -Text $plan.Text -SetupAddress $SetupAddress) {
            $Findings.Add((New-AvmUpgradeFinding -Rule "$Name-setup-failed" -Severity 'review' -Message ('The resources the test adds for the {0} change do not plan in this example: {1}' -f $Name, $plan.Error)))
            return 'not applied: the test''s own resources do not plan'
        }
        $Findings.Add((New-AvmUpgradeFinding -Rule "$Name-plan-failed" -Severity 'fail' -Message ('The change does not plan: {0}' -f $plan.Error)))
        return 'plan failed'
    }
    $releaseGaps = [System.Collections.Generic.List[string]]::new()
    $knownDestroys = @($Noise | Where-Object { $_.Kind -cin @('delete', 'replace') } | ForEach-Object Address)
    foreach ($change in $plan.Summary.Changes) {
        if ($change.Telemetry -or -not $change.AzureResource) { continue }
        if ($RetryAddressSuffix -and $RetryError -and $change.Kind -ceq 'create' -and
            $change.Address.EndsWith($RetryAddressSuffix, [System.StringComparison]::Ordinal) -and
            -not (Test-AvmTerraformUpgradeRetry -Change $change -RetryError $RetryError)) {
            $message = 'This role assignment does not retry {0}. AzureRM retried it until a principal created in the same apply had replicated; without a retry the apply fails whenever replication is slow. Default retry in the module.' -f $RetryError
            if (Test-AvmTerraformUpgradeReleaseGap -Release $Release -Address $change.Address -RetryError $RetryError) {
                $releaseGaps.Add($change.Address)
                $message += ' The release does not retry it either.'
            }
            $Findings.Add((New-AvmUpgradeFinding -Rule "$Name-no-retry" -Severity 'review' -Address $change.Address -Message $message))
        }
        $destroys = $change.Kind -cin @('delete', 'replace')
        if ($destroys -and $knownDestroys -ccontains $change.Address) { continue }
        if (($destroys -and -not $AllowReplace) -or ($change.Kind -ceq 'create' -and -not $AllowCreate)) {
            $detail = if ($change.ReplacePaths.Count -gt 0) { ' (replace triggered by {0})' -f ($change.ReplacePaths -join ', ') } else { '' }
            $Findings.Add((New-AvmUpgradeFinding -Rule "$Name-$($change.Kind)" -Severity 'fail' -Address $change.Address -ResourceId $change.BeforeId `
                        -Message ('The {0} change plans to {1} this Azure resource{2}.' -f $Name, $change.Kind, $detail)))
        }
    }
    $counts = $plan.Summary.Counts
    $apply = Invoke-AvmProcess -FilePath $TerraformPath -WorkingDirectory $Directory -EnvVars $EnvVars `
        -ArgumentList @('apply', '-input=false', '-no-color', $planPath) -Label "${Label}: terraform apply ($Name)" -StreamOutput -IgnoreExitCode
    if ($apply.ExitCode -ne 0) {
        $applyText = [string]$apply.StdOut + "`n" + [string]$apply.StdErr
        $setup = Test-AvmTerraformUpgradeSetupFailure -Text $applyText -SetupAddress $SetupAddress
        $inRelease = -not $setup -and $releaseGaps.Count -gt 0 -and $applyText.Contains($RetryError) -and
        (Test-AvmTerraformUpgradeSetupFailure -Text $applyText -SetupAddress $releaseGaps.ToArray())
        $cause = if ($setup) { ' in resources the test adds' } elseif ($inRelease) { ' on a problem the release already has' } else { '' }
        $Findings.Add((New-AvmUpgradeFinding -Rule $(if ($setup) { "$Name-setup-failed" } else { "$Name-apply-failed" }) -Severity $(if ($cause) { 'review' } else { 'fail' }) `
                    -Message ('The {0} apply failed{1}: {2}' -f $Name, $cause, (Get-AvmTerraformErrorExcerpt -Text $applyText))))
        return ('planned {0} to add, {1} to change, {2} to destroy; apply failed' -f $counts.add, $counts.change, $counts.destroy)
    }
    $next = Invoke-AvmTerraformUpgradePlan -TerraformPath $TerraformPath -Directory $Directory -EnvVars $EnvVars `
        -PlanPath (Join-Path $CaseRoot "$Name-next.tfplan") -Policy $Policy -Label "${Label}: terraform plan (after $Name)"
    $nextResult = Get-AvmTerraformUpgradeFollowUp -Plan $next -Noise $Noise -Rule "$Name-plan-changes" -Findings $Findings
    return ('{0}; next plan: {1}' -f (Get-AvmTerraformApplySummary -Text $apply.StdOut), $nextResult)
}

function Test-AvmTerraformUpgradeRetry {
    <#
    .SYNOPSIS
        Test whether a role assignment retries an error. AzureRM always does.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [object] $Change,
        [Parameter(Mandatory)] [string] $RetryError
    )

    if ($Change.Type -like 'azurerm_*') { return $true }
    foreach ($pattern in $Change.RetryPatterns) {
        try { if ([regex]::IsMatch($RetryError, $pattern)) { return $true } }
        catch [System.ArgumentException] { Write-AvmLog ('{0}: ignoring invalid retry pattern {1}' -f $Change.Address, $pattern) -Level Verbose }
    }
    return $false
}

function Test-AvmTerraformUpgradeReleaseGap {
    <#
    .SYNOPSIS
        Test whether the release's role assignments lack a retry too.

    .DESCRIPTION
        Looks at the role assignments the release deployed through the module
        call that holds -Address. When it deployed none, the gap counts as new.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowEmptyCollection()] [object[]] $Release = @(),
        [Parameter(Mandatory)] [string] $Address,
        [Parameter(Mandatory)] [string] $RetryError
    )

    $call = [regex]::Match($Address, '\Amodule\.[^.\[]+').Value
    if (-not $call) { return $false }
    $found = $false
    foreach ($resource in $Release) {
        if ($resource.Address -cnotmatch ('\A{0}[.\[]' -f [regex]::Escape($call)) -or -not $resource.BeforeId -or
            (Get-AvmArmResourceType -Id $resource.BeforeId) -ine 'Microsoft.Authorization/roleAssignments') { continue }
        if (Test-AvmTerraformUpgradeRetry -Change $resource -RetryError $RetryError) { return $false }
        $found = $true
    }
    return $found
}

function Test-AvmTerraformUpgradeSetupFailure {
    <#
    .SYNOPSIS
        Tell whether every error in Terraform output names a resource the test added.

    .DESCRIPTION
        Splits the output into its error diagnostics, which Terraform prints
        after all progress lines, so progress on a test resource does not
        count. Matches the address form ('with azapi_resource.x') and the
        configuration form ('in resource "azapi_resource" "x"').
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowEmptyString()] [AllowNull()] [string] $Text,
        [AllowEmptyCollection()] [string[]] $SetupAddress = @()
    )

    if ($SetupAddress.Count -eq 0 -or [string]::IsNullOrEmpty($Text)) { return $false }
    $forms = [System.Collections.Generic.List[string]]::new()
    foreach ($address in $SetupAddress) {
        $forms.Add($address)
        $parts = $address.Split('.', 2)
        if ($parts.Count -eq 2) { $forms.Add(('"{0}" "{1}"' -f $parts[0], $parts[1])) }
    }
    $blocks = @([regex]::Split($Text, '(?m)^[\s\u2502\u2575\u2577|]*Error: ') | Select-Object -Skip 1)
    if ($blocks.Count -eq 0) { return $false }
    foreach ($block in $blocks) {
        $named = $false
        foreach ($form in $forms) { if ($block.Contains($form)) { $named = $true; break } }
        if (-not $named) { return $false }
    }
    return $true
}

function Test-AvmTerraformUpgradeReleaseLockGap {
    <#
    .SYNOPSIS
        Test whether destroying the release could fail on a lock in the same way.

    .DESCRIPTION
        Terraform deletes a lock before a resource only when the lock depends
        on it. True when every error in -Text is a delete that a lock blocked,
        and no lock the release deployed depends on that kind of resource.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowEmptyCollection()] [object[]] $Release = @(),
        [AllowEmptyString()] [string] $Text,
        [Parameter(Mandatory)] [string] $BlockedPattern
    )

    $types = @{}
    $lockDependencies = [System.Collections.Generic.List[string]]::new()
    $locked = $false
    foreach ($resource in $Release) {
        if (-not $resource.Id) { continue }
        $type = [string](Get-AvmArmResourceType -Id $resource.Id)
        if ($type -ieq 'Microsoft.Authorization/locks') {
            $locked = $true
            $lockDependencies.AddRange([string[]]$resource.DependsOn)
        }
        if (-not $types.ContainsKey($type)) { $types[$type] = [System.Collections.Generic.List[string]]::new() }
        $types[$type].Add((Get-AvmTerraformConfigurationAddress -Address $resource.Address))
    }
    $errors = @([regex]::Split($Text, '(?m)^[\s\u2502\u2575\u2577|]*Error: ') | Select-Object -Skip 1)
    if (-not $locked -or $errors.Count -eq 0) { return $false }
    foreach ($message in $errors) {
        $blocked = [regex]::Match($message, $BlockedPattern)
        if (-not $blocked.Success) { return $false }
        $type = [string](Get-AvmArmResourceType -Id $blocked.Groups['id'].Value)
        if (-not $types.ContainsKey($type)) { return $false }
        foreach ($address in $types[$type]) { if ($lockDependencies -ccontains $address) { return $false } }
    }
    return $true
}

function Invoke-AvmTerraformUpgradeDestroy {
    <#
    .SYNOPSIS
        Destroy an example, retrying transient network failures.

    .DESCRIPTION
        A destroy is safe to repeat: a rerun removes whatever the failed run
        left in state.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $TerraformPath,
        [Parameter(Mandatory)] [string] $Directory,
        [Parameter(Mandatory)] [hashtable] $EnvVars,
        [Parameter(Mandatory)] [string] $Label
    )

    return Invoke-AvmProcess -FilePath $TerraformPath -WorkingDirectory $Directory -EnvVars $EnvVars `
        -ArgumentList @('destroy', '-auto-approve', '-input=false', '-no-color') -Label "${Label}: terraform destroy" `
        -StreamOutput -IgnoreExitCode -RetryNetworkFailure
}

function Write-AvmTerraformUpgradeCaseState {
    <#
    .SYNOPSIS
        Record how far an upgrade test case got, for cleanup after interruptions.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [pscustomobject] $State
    )

    [System.IO.File]::WriteAllText($Path, (ConvertTo-Json -InputObject $State -Depth 6) + "`n", [System.Text.UTF8Encoding]::new($false))
}

function Invoke-AvmTerraformUpgradeCleanup {
    <#
    .SYNOPSIS
        Destroy what interrupted upgrade test cases left in Azure.

    .DESCRIPTION
        Reads every case-state.json in the workspace. Each case not yet
        destroyed is destroyed with Terraform using its recorded variables;
        when that fails, its resource groups are deleted. Locks are removed
        and the groups tagged with the run they came from first: a cancelled
        CI job may stop before the destroy finishes, and whatever cleans up
        after it has to find the groups and be able to delete them.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $Workspace,
        [Parameter(Mandatory)] [string] $TerraformPath,
        [Parameter(Mandatory)] [object] $Cli,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Policy,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [datetime] $StartTime
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    if (-not (Test-Path -LiteralPath $Workspace -PathType Container)) {
        throw [AvmConfigurationException]::new("Upgrade test workspace '$Workspace' does not exist.")
    }
    $issues = [System.Collections.Generic.List[object]]::new()
    $processed = 0
    foreach ($statePath in @(Get-ChildItem -LiteralPath $Workspace -Directory | ForEach-Object { Join-Path $_.FullName 'case-state.json' } | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf })) {
        $state = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($statePath)) -AsHashtable
        if ($state['Destroyed']) { continue }
        $processed++
        $label = 'examples/{0}' -f $state['Example']
        $directory = [string]$state['ExampleDirectory']
        $groups = [System.Collections.Generic.List[string]]::new()
        foreach ($group in @($state['ResourceGroups'])) { if ($group) { $groups.Add([string]$group) } }
        $destroyed = $false
        if (Test-Path -LiteralPath $directory -PathType Container) {
            $envVars = Get-AvmTerraformAuthenticationEnvironment -Environment (ConvertFrom-AvmDotEnv -Path (Join-Path $directory '.env'))
            $envVars['TF_IN_AUTOMATION'] = '1'
            if ($state['TfVars'] -is [System.Collections.IDictionary]) {
                foreach ($name in $state['TfVars'].Keys) { $envVars[$name] = [string]$state['TfVars'][$name] }
            }
            # The run may have stopped between swapping the module and init.
            $init = Invoke-AvmTerraformUpgradeInit -TerraformPath $TerraformPath -Directory $directory -EnvVars $envVars -Label "${label}: terraform init (cleanup)"
            if ($init.ExitCode -eq 0) {
                try {
                    foreach ($resource in @(Get-AvmTerraformUpgradeState -TerraformPath $TerraformPath -Directory $directory -EnvVars $envVars -Label $label)) {
                        if ($resource.Id -and $resource.Id -match '^/subscriptions/[^/]+/resourceGroups/[^/]+$' -and -not $groups.Contains($resource.Id)) { $groups.Add($resource.Id) }
                    }
                    $null = Remove-AvmUpgradeLock -ResourceGroupId $groups.ToArray() -Cli $Cli -Policy $Policy -Confirm:$false
                    $cleanup = Invoke-AvmTerraformE2eCleanup -ToolPath $TerraformPath -WorkingDirectory $directory -Environment $envVars -Label $label `
                        -ResourceTags (Get-AvmTestResourceGroupTag -ModulePath $ModulePath -TestName $state['Example'])
                    foreach ($problem in $cleanup.TagErrors) { Write-AvmLog ('cleanup {0}: could not tag {1}' -f $label, $problem) -Level Warning }
                    $destroy = $cleanup.DestroyResult
                    $destroyed = $destroy.ExitCode -eq 0
                    if (-not $destroyed) {
                        $issues.Add((New-AvmE2eIssue -File $label -Severity 'warning' -Message ('terraform destroy failed: {0}' -f (Get-AvmTerraformErrorExcerpt -Text ($destroy.StdOut + "`n" + $destroy.StdErr)))))
                    }
                }
                catch [AvmProcessException] {
                    $issues.Add((New-AvmE2eIssue -File $label -Severity 'warning' -Message ('Terraform state could not be read: {0}' -f $_.Exception.Message)))
                }
            }
            else {
                $issues.Add((New-AvmE2eIssue -File $label -Severity 'warning' -Message ('terraform init failed: {0}' -f (Get-AvmTerraformErrorExcerpt -Text ($init.StdOut + "`n" + $init.StdErr)))))
            }
        }
        if (-not $destroyed) {
            $removed = @(Remove-AvmUpgradeResourceGroup -ResourceGroupId $groups.ToArray() -Cli $Cli -Policy $Policy -Confirm:$false)
            $destroyed = $removed.Count -gt 0 -and @($removed | Where-Object { $_.Outcome -cne 'deleted' }).Count -eq 0
            if (-not $destroyed) {
                $issues.Add((New-AvmE2eIssue -File $label -Severity 'error' -Message ('Resources may remain in: {0}' -f $(if ($groups.Count) { $groups -join ', ' } else { 'resource groups not recorded; check the Azure portal' }))))
            }
        }
        $state['Destroyed'] = $destroyed
        [System.IO.File]::WriteAllText($statePath, (ConvertTo-Json -InputObject $state -Depth 6) + "`n", [System.Text.UTF8Encoding]::new($false))
        Write-AvmLog ('cleanup {0}: {1}' -f $label, $(if ($destroyed) { 'destroyed' } else { 'resources may remain' })) -Level Info
    }
    $end = [datetime]::UtcNow
    return [pscustomobject][ordered]@{
        Engine         = 'terraform'
        Status         = if (@($issues | Where-Object { $_.Severity -ceq 'error' }).Count -gt 0) { 'fail' } else { 'pass' }
        FilesProcessed = $processed
        Issues         = $issues.ToArray()
        Workspace      = $Workspace
        StartTime      = $StartTime
        EndTime        = $end
        DurationMs     = [int]([math]::Round(($end - $StartTime).TotalMilliseconds))
    }
}
