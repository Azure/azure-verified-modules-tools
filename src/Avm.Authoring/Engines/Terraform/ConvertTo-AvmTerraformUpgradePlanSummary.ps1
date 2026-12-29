function ConvertTo-AvmTerraformUpgradePlanSummary {
    <#
    .SYNOPSIS
        Summarize a Terraform plan for an upgrade test.

    .DESCRIPTION
        Classifies every managed resource change as create, import, update,
        delete, replace, forget or no-op, records moves, and marks telemetry
        and resources that are not Azure resources. Updates list the changed
        attribute paths, never their values. Data source reads are ignored.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Plan,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Policy
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $counts = [ordered]@{ add = 0; change = 0; destroy = 0; import = 0; move = 0; forget = 0 }
    $changes = [System.Collections.Generic.List[object]]::new()
    $resourceChanges = @(if ($Plan.Contains('resource_changes')) { $Plan['resource_changes'] })
    foreach ($resourceChange in $resourceChanges) {
        if ($resourceChange['mode'] -cne 'managed') { continue }
        $change = $resourceChange['change']
        $actions = [string[]]@($change['actions'])
        $address = [string]$resourceChange['address']
        $importing = $change.Contains('importing') -and $null -ne $change['importing']
        $previous = if ($resourceChange.Contains('previous_address')) { [string]$resourceChange['previous_address'] } else { $null }
        $kind = switch -CaseSensitive ($actions -join '+') {
            'no-op' { 'no-op' }
            'forget' { 'forget' }
            'create' { if ($importing) { 'import' } else { 'create' } }
            'update' { 'update' }
            'delete' { 'delete' }
            'delete+create' { 'replace' }
            'create+delete' { 'replace' }
            default { $_ }
        }
        if ($kind -ceq 'no-op' -and $importing) { $kind = 'import' }
        if ($importing) { $counts.import++ }
        if ($previous) { $counts.move++ }
        switch -CaseSensitive ($kind) {
            'create' { $counts.add++ }
            'update' { $counts.change++ }
            'delete' { $counts.destroy++ }
            'replace' { $counts.add++; $counts.destroy++ }
            'forget' { $counts.forget++ }
        }

        $type = [string]$resourceChange['type']
        $before = $change['before']
        $beforeId = if ($before -is [System.Collections.IDictionary] -and $before.Contains('id') -and $before['id'] -is [string]) { [string]$before['id'] } else { $null }
        $paths = @()
        if ($kind -ceq 'update') {
            $paths = @(Get-AvmTerraformChangedAttribute -Change $change)
        }
        $replacePaths = @()
        if ($resourceChange.Contains('change') -and $change.Contains('replace_paths') -and $null -ne $change['replace_paths']) {
            $replacePaths = @($change['replace_paths'] | ForEach-Object { (@($_) | ForEach-Object { [string]$_ }) -join '.' })
        }
        $after = $change['after']
        $retryPatterns = @()
        if ($after -is [System.Collections.IDictionary] -and $after.Contains('retry') -and $after['retry'] -is [System.Collections.IDictionary] -and
            $after['retry'].Contains('error_message_regex')) {
            $retryPatterns = @($after['retry']['error_message_regex'] | ForEach-Object { [string]$_ })
        }
        $changes.Add([pscustomobject][ordered]@{
                Address         = $address
                PreviousAddress = $previous
                Type            = $type
                Kind            = $kind
                Importing       = $importing
                Telemetry       = @($Policy['telemetryAddressPatterns'] | Where-Object { $address -match $_ }).Count -gt 0
                AzureResource   = $Policy['nonAzureResourceTypes'] -cnotcontains $type -and $Policy['updateOnlyResourceTypes'] -cnotcontains $type
                UpdateOnly      = $Policy['updateOnlyResourceTypes'] -ccontains $type
                BeforeId        = $beforeId
                ChangedPaths    = [string[]]$paths
                ReplacePaths    = [string[]]$replacePaths
                RetryPatterns   = [string[]]$retryPatterns
            })
    }
    return [pscustomobject][ordered]@{
        Counts  = [pscustomobject]$counts
        Changes = $changes.ToArray()
    }
}

function Get-AvmTerraformChangedAttribute {
    <#
    .SYNOPSIS
        List the attribute paths an in-place update changes.

    .DESCRIPTION
        Compares the planned before and after values. Attributes that are
        unknown until apply are reported with '(known after apply)'.
        Sensitive attributes are reported by name only. Values are never
        returned.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Change,

        [int] $Limit = 25
    )

    $before = if ($Change['before'] -is [System.Collections.IDictionary]) { $Change['before'] } else { @{} }
    $after = if ($Change['after'] -is [System.Collections.IDictionary]) { $Change['after'] } else { @{} }
    $unknown = if ($Change.Contains('after_unknown') -and $Change['after_unknown'] -is [System.Collections.IDictionary]) { $Change['after_unknown'] } else { @{} }
    $sensitive = @{}
    foreach ($name in @('before_sensitive', 'after_sensitive')) {
        if ($Change.Contains($name) -and $Change[$name] -is [System.Collections.IDictionary]) {
            foreach ($key in $Change[$name].Keys) {
                if ($Change[$name][$key] -eq $true) { $sensitive[$key] = $true }
            }
        }
    }

    $paths = [System.Collections.Generic.List[string]]::new()
    $names = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($key in $before.Keys) { $null = $names.Add([string]$key) }
    foreach ($key in $after.Keys) { $null = $names.Add([string]$key) }
    foreach ($name in $names) {
        if ($unknown.Contains($name) -and $unknown[$name] -eq $true) {
            $paths.Add("$name (known after apply)")
            continue
        }
        if ($sensitive.ContainsKey($name)) {
            $beforeText = ConvertTo-Json -InputObject $before[$name] -Depth 30 -Compress -WarningAction SilentlyContinue
            $afterText = ConvertTo-Json -InputObject $after[$name] -Depth 30 -Compress -WarningAction SilentlyContinue
            if ($beforeText -cne $afterText) { $paths.Add("$name (sensitive)") }
            continue
        }
        foreach ($difference in @(Compare-AvmJsonValue -Before $before[$name] -After $after[$name] -Path $name -MaxLength 20)) {
            $paths.Add($difference.Path)
        }
    }
    if ($paths.Count -gt $Limit) {
        $extra = $paths.Count - $Limit
        return [string[]]@($paths | Select-Object -First $Limit) + "... $extra more"
    }
    return $paths.ToArray()
}

function Get-AvmTerraformUpgradePlanFinding {
    <#
    .SYNOPSIS
        Apply the hard rules to an upgrade plan.

    .DESCRIPTION
        Destroying or replacing an Azure resource fails the test, as does
        creating one that is not being imported, unless the module's allow
        list names the address and action. Allowed changes are reported as
        'info' with the recorded reason. Replacing resources that exist only
        in Terraform (random_uuid, time_sleep and so on) is 'review'.
        Telemetry and resources that only act on an existing Azure resource
        (azapi_update_resource, azapi_resource_action) are ignored: adding or
        removing them creates or deletes nothing in Azure.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)]
        [pscustomobject] $Summary,

        [AllowEmptyCollection()]
        [object[]] $Allow = @(),

        [AllowEmptyCollection()]
        [string[]] $PreexistingAddress = @()
    )

    $findings = foreach ($change in $Summary.Changes) {
        if ($change.Telemetry -or $change.UpdateOnly) { continue }
        $action = switch -CaseSensitive ($change.Kind) {
            'delete' { 'delete' }
            'replace' { 'delete' }
            'create' { 'create' }
            default { $null }
        }
        if (-not $action) { continue }
        $verb = if ($change.Kind -ceq 'replace') { 'replaces' } elseif ($action -ceq 'delete') { 'destroys' } else { 'creates' }
        $detail = if ($change.ReplacePaths.Count -gt 0) { ' (replace triggered by {0})' -f ($change.ReplacePaths -join ', ') } else { '' }
        $preexisting = $PreexistingAddress -ccontains $change.Address -or
        ($change.PreviousAddress -and $PreexistingAddress -ccontains $change.PreviousAddress)
        if ($preexisting) {
            $detail += '. The release already plans this on every run (see the noise floor), so it predates this change'
        }
        if (-not $change.AzureResource) {
            if ($action -ceq 'delete') {
                New-AvmUpgradeFinding -Rule 'upgrade-replaces-terraform-only-resource' -Severity 'review' -Address $change.Address `
                    -Message ('The upgrade {0} a Terraform-only {1}{2}.' -f $verb, $change.Type, $detail)
            }
            continue
        }
        $allowed = Find-AvmUpgradeAllowRule -Address $change.Address -Action $action -Allow $Allow
        $rule = if ($action -ceq 'delete') { 'upgrade-destroys-resource' } else { 'upgrade-creates-resource' }
        if ($allowed) {
            New-AvmUpgradeFinding -Rule $rule -Severity 'info' -Address $change.Address -ResourceId $change.BeforeId `
                -Message ('Allowed by module configuration: {0}' -f $allowed.Reason)
            continue
        }
        $message = if ($action -ceq 'create') {
            'The upgrade creates a new Azure resource instead of adopting an existing one. Use a moved or import block, or allow it with a reason.'
        }
        else {
            'The upgrade {0} an existing Azure resource{1}.' -f $verb, $detail
        }
        New-AvmUpgradeFinding -Rule $rule -Severity 'fail' -Address $change.Address -ResourceId $change.BeforeId -Message $message
    }
    return @($findings)
}

function Get-AvmTerraformStateResource {
    <#
    .SYNOPSIS
        List managed resources, their IDs and what they depend on from
        'terraform show -json' state.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        [System.Collections.IDictionary] $State
    )

    if ($null -eq $State -or -not $State.Contains('values') -or $null -eq $State['values']) { return @() }
    $pending = [System.Collections.Generic.Queue[object]]::new()
    $pending.Enqueue($State['values']['root_module'])
    $resources = while ($pending.Count -gt 0) {
        $module = $pending.Dequeue()
        if ($module -isnot [System.Collections.IDictionary]) { continue }
        if ($module.Contains('resources')) {
            foreach ($resource in @($module['resources'])) {
                if ($resource['mode'] -cne 'managed') { continue }
                $values = $resource['values']
                [pscustomobject][ordered]@{
                    Address   = [string]$resource['address']
                    Type      = [string]$resource['type']
                    Id        = if ($values -is [System.Collections.IDictionary] -and $values.Contains('id') -and $values['id'] -is [string]) { [string]$values['id'] } else { $null }
                    DependsOn = [string[]]@(if ($resource.Contains('depends_on')) { $resource['depends_on'] })
                }
            }
        }
        if ($module.Contains('child_modules')) {
            foreach ($child in @($module['child_modules'])) { $pending.Enqueue($child) }
        }
    }
    return @($resources)
}
