function Get-AvmArmResourceType {
    <#
    .SYNOPSIS
        Return the fully qualified ARM type of a resource ID, or $null.

    .DESCRIPTION
        Uses the last '/providers/<namespace>' segment so extension resources
        such as locks and role assignments resolve to their own type.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string] $Id
    )

    $segments = $Id.Trim('/').Split('/')
    $providerIndex = -1
    for ($index = 0; $index -lt $segments.Count - 1; $index++) {
        if ($segments[$index] -ieq 'providers') { $providerIndex = $index }
    }
    if ($providerIndex -lt 0) {
        if ($segments.Count -eq 4 -and $segments[0] -ieq 'subscriptions' -and $segments[2] -ieq 'resourceGroups') {
            return 'Microsoft.Resources/resourceGroups'
        }
        return $null
    }
    $remaining = @($segments | Select-Object -Skip ($providerIndex + 2))
    if ($remaining.Count -lt 2 -or $remaining.Count % 2 -ne 0) { return $null }
    $types = for ($index = 0; $index -lt $remaining.Count; $index += 2) { $remaining[$index] }
    return '{0}/{1}' -f $segments[$providerIndex + 1], ($types -join '/')
}

function Invoke-AvmArmRequest {
    <#
    .SYNOPSIS
        Send one Azure Resource Manager request through the Azure CLI.

    .DESCRIPTION
        Returns Status 'ok' with the parsed body, 'missing' when ARM reports
        the resource absent, or 'error' with a bounded message. Reads retry
        transient network failures; deletes do not.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [object] $Cli,

        [Parameter(Mandatory)]
        [ValidateSet('get', 'delete')]
        [string] $Method,

        [Parameter(Mandatory)]
        [string] $Url,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Policy
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $arguments = [string[]]@($Cli.ArgumentPrefix) + @('rest', '--method', $Method, '--url', $Url, '--output', 'json', '--only-show-errors')
    $result = Invoke-AvmProcess -FilePath $Cli.Path -ArgumentList $arguments -EnvVars $Cli.EnvVars `
        -Label ('az rest {0} {1}' -f $Method, ($Url -replace '\?.*$', '')) `
        -TimeoutSec $Policy['timeouts']['armRequestSeconds'] -IgnoreExitCode -RetryNetworkFailure:($Method -ceq 'get')
    if ($result.ExitCode -eq 0) {
        $body = $null
        if (-not [string]::IsNullOrWhiteSpace($result.StdOut)) {
            $body = ConvertFrom-Json -InputObject $result.StdOut -AsHashtable -NoEnumerate -ErrorAction Stop
        }
        return [pscustomobject]@{ Status = 'ok'; Body = $body; Error = $null }
    }
    $text = ('{0} {1}' -f $result.StdErr, $result.StdOut).Trim()
    if ($text -match $Policy['arm']['notFoundPattern']) {
        return [pscustomobject]@{ Status = 'missing'; Body = $null; Error = $null }
    }
    $message = $text -replace '\s+', ' '
    if ($message.Length -gt 300) { $message = $message.Substring(0, 300) }
    return [pscustomobject]@{ Status = 'error'; Body = $null; Error = $message }
}

function Resolve-AvmArmApiVersion {
    <#
    .SYNOPSIS
        List the API versions ARM advertises for a resource type, best first.

    .DESCRIPTION
        Stable versions come first, newest first, then preview versions.
        Some types work only with a preview version: the newest stable
        Microsoft.Insights/diagnosticSettings version rejects resource scopes.
        Nested types that the provider does not list, such as
        Microsoft.Network/networkSecurityGroups/securityRules, use the
        versions of the nearest listed parent type.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)]
        [object] $Cli,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [Parameter(Mandatory)]
        [string] $Type,

        [Parameter(Mandatory)]
        [hashtable] $Cache,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Policy
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $key = 'type:' + $Type.ToLowerInvariant()
    if ($Cache.ContainsKey($key)) { return $Cache[$key] }
    $namespace, $resourceType = $Type.Split('/', 2)
    $providerKey = 'provider:{0}:{1}' -f $SubscriptionId.ToLowerInvariant(), $namespace.ToLowerInvariant()
    if (-not $Cache.ContainsKey($providerKey)) {
        $url = '{0}/subscriptions/{1}/providers/{2}?api-version={3}' -f $Policy['arm']['endpoint'], $SubscriptionId, $namespace, $Policy['arm']['providerApiVersion']
        $response = Invoke-AvmArmRequest -Cli $Cli -Method get -Url $url -Policy $Policy
        $Cache[$providerKey] = if ($response.Status -ceq 'ok') { $response.Body } else { $null }
    }
    $provider = $Cache[$providerKey]
    $versions = [string[]]@()
    if ($null -ne $provider -and $provider.Contains('resourceTypes')) {
        $lookup = $resourceType
        while ($lookup) {
            $entry = @($provider['resourceTypes'] | Where-Object { [string]$_['resourceType'] -ieq $lookup }) | Select-Object -First 1
            if ($null -ne $entry) {
                $all = [string[]]@($entry['apiVersions'] | Sort-Object -Descending)
                $stable = [string[]]@($all | Where-Object { $_ -notmatch '-(?:preview|beta|alpha|privatepreview)$' })
                $versions = $stable + [string[]]@($all | Where-Object { $stable -cnotcontains $_ })
                break
            }
            $lookup = if ($lookup.Contains('/')) { $lookup.Substring(0, $lookup.LastIndexOf('/')) } else { $null }
        }
    }
    $Cache[$key] = $versions
    return $versions
}

function Get-AvmArmSnapshot {
    <#
    .SYNOPSIS
        Read the current ARM representation of each resource ID.

    .DESCRIPTION
        Returns an ordered dictionary keyed by lower-case resource ID. Each
        entry records the type, API version, status ('ok', 'missing' or
        'error') and the parsed body. A resource not read before tries the
        type's advertised versions in order, up to the policy's attempt
        limit, starting with the version that last worked for the type. The
        version that reads a resource is kept in the caller-owned cache, so
        later snapshots compare bodies of the same API version.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]] $Id,

        [Parameter(Mandatory)]
        [object] $Cli,

        [Parameter(Mandatory)]
        [hashtable] $ApiVersionCache,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Policy
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $snapshot = [ordered]@{}
    foreach ($resourceId in @($Id | Sort-Object -Unique)) {
        $key = $resourceId.ToLowerInvariant()
        if ($snapshot.Contains($key)) { continue }
        $type = Get-AvmArmResourceType -Id $resourceId
        $subscription = if ($resourceId -match '^/subscriptions/([^/]+)') { $Matches[1] } else { $null }
        $entry = [pscustomobject][ordered]@{
            Id         = $resourceId
            Type       = $type
            ApiVersion = $null
            Status     = 'error'
            Body       = $null
            Error      = $null
        }
        if (-not $type -or -not $subscription) {
            $entry.Error = 'The resource ID has no recognizable ARM type.'
        }
        else {
            $pinKey = 'resource:' + $key
            $workingKey = 'working:' + $type.ToLowerInvariant()
            $candidates = [string[]]@(
                if ($ApiVersionCache.ContainsKey($pinKey)) {
                    $ApiVersionCache[$pinKey]
                }
                else {
                    $advertised = Resolve-AvmArmApiVersion -Cli $Cli -SubscriptionId $subscription -Type $type -Cache $ApiVersionCache -Policy $Policy
                    $preferred = [string[]]@(if ($ApiVersionCache.ContainsKey($workingKey)) { $ApiVersionCache[$workingKey] })
                    $preferred + [string[]]@($advertised | Where-Object { $preferred -cnotcontains $_ }) | Select-Object -First $Policy['arm']['apiVersionAttempts']
                }
            )
            if ($candidates.Count -eq 0) {
                $entry.Error = "ARM advertises no API version for '$type'."
            }
            foreach ($version in $candidates) {
                $url = '{0}{1}?api-version={2}' -f $Policy['arm']['endpoint'], $resourceId, $version
                $response = Invoke-AvmArmRequest -Cli $Cli -Method get -Url $url -Policy $Policy
                $entry.ApiVersion = $version
                $entry.Status = $response.Status
                $entry.Body = $response.Body
                $entry.Error = $response.Error
                if ($response.Status -ceq 'ok') {
                    $ApiVersionCache[$pinKey] = $version
                    $ApiVersionCache[$workingKey] = $version
                    break
                }
            }
        }
        $snapshot[$key] = $entry
    }
    return $snapshot
}

function ConvertTo-AvmUpgradeShortValue {
    <#
    .SYNOPSIS
        Render a JSON value compactly for a report, truncated to a bound.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()]
        [object] $Value,

        [int] $MaxLength = 160
    )

    if ($null -eq $Value) { return 'null' }
    $text = ConvertTo-Json -InputObject $Value -Depth 30 -Compress -WarningAction SilentlyContinue
    if ($text.Length -gt $MaxLength) { $text = $text.Substring(0, $MaxLength) + '...' }
    return $text
}

function Get-AvmJsonListKey {
    <#
    .SYNOPSIS
        Name the property that identifies items in two JSON lists, if one does.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowEmptyCollection()] [object[]] $Before = @(),
        [AllowEmptyCollection()] [object[]] $After = @()
    )

    $items = @($Before) + @($After)
    if ($items.Count -eq 0) { return $null }
    foreach ($candidate in @('name', 'id')) {
        $usable = $true
        foreach ($list in @(, @($Before)) + @(, @($After))) {
            $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($item in $list) {
                if ($item -isnot [System.Collections.IDictionary] -or -not $item.Contains($candidate) -or
                    [string]::IsNullOrEmpty([string]$item[$candidate]) -or -not $seen.Add([string]$item[$candidate])) {
                    $usable = $false
                    break
                }
            }
            if (-not $usable) { break }
        }
        if ($usable) { return $candidate }
    }
    return $null
}

function Test-AvmJsonEmpty {
    <#
    .SYNOPSIS
        Tell whether a parsed JSON value is null, an empty string, object or list.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()] [object] $Value
    )

    if ($null -eq $Value) { return $true }
    if ($Value -is [string]) { return $Value.Length -eq 0 }
    if ($Value -is [System.Collections.IDictionary] -or $Value -is [System.Collections.IList]) { return $Value.Count -eq 0 }
    return $false
}

function Compare-AvmJsonValue {
    <#
    .SYNOPSIS
        List the paths where two parsed JSON documents differ.

    .DESCRIPTION
        Objects compare key by key, case-insensitively. Lists whose items all
        carry a unique 'name' (or 'id') compare by that key, so a removed
        item is reported as removed rather than as a shift of every later
        index. A list of plain values holding the same values in another
        order is one 'reordered' difference. Strings that look like ARM IDs
        compare case-insensitively. Null, absent and empty values are equal:
        AzureRM sent '' and {} where AzAPI modules omit the property.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [AllowNull()] [object] $Before,
        [AllowNull()] [object] $After,
        [string] $Path = '',
        [int] $MaxLength = 160
    )

    $differences = [System.Collections.Generic.List[object]]::new()
    if ((Test-AvmJsonEmpty -Value $Before) -and (Test-AvmJsonEmpty -Value $After)) { return $differences.ToArray() }
    $add = {
        param($kind, $path, $before, $after)
        $differences.Add([pscustomobject][ordered]@{
                Path   = if ($path) { $path } else { '(root)' }
                Kind   = $kind
                Before = ConvertTo-AvmUpgradeShortValue -Value $before -MaxLength $MaxLength
                After  = ConvertTo-AvmUpgradeShortValue -Value $after -MaxLength $MaxLength
            })
    }

    if ($Before -is [System.Collections.IDictionary] -and $After -is [System.Collections.IDictionary]) {
        $keys = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($key in $Before.Keys) { $null = $keys.Add([string]$key) }
        foreach ($key in $After.Keys) { $null = $keys.Add([string]$key) }
        foreach ($key in $keys) {
            $childPath = if ($Path) { '{0}.{1}' -f $Path, $key } else { $key }
            $beforeKey = @($Before.Keys | Where-Object { [string]$_ -ieq $key }) | Select-Object -First 1
            $afterKey = @($After.Keys | Where-Object { [string]$_ -ieq $key }) | Select-Object -First 1
            if ($null -eq $beforeKey) {
                if (-not (Test-AvmJsonEmpty -Value $After[$afterKey])) { & $add 'added' $childPath $null $After[$afterKey] }
                continue
            }
            if ($null -eq $afterKey) {
                if (-not (Test-AvmJsonEmpty -Value $Before[$beforeKey])) { & $add 'removed' $childPath $Before[$beforeKey] $null }
                continue
            }
            foreach ($difference in @(Compare-AvmJsonValue -Before $Before[$beforeKey] -After $After[$afterKey] -Path $childPath -MaxLength $MaxLength)) {
                $differences.Add($difference)
            }
        }
        return $differences.ToArray()
    }

    $beforeIsList = $Before -is [System.Collections.IList] -and $Before -isnot [string]
    $afterIsList = $After -is [System.Collections.IList] -and $After -isnot [string]
    if ($beforeIsList -and $afterIsList) {
        $listKey = Get-AvmJsonListKey -Before @($Before) -After @($After)
        if ($listKey) {
            $beforeItems = [ordered]@{}
            foreach ($item in $Before) { $beforeItems[([string]$item[$listKey]).ToLowerInvariant()] = $item }
            $afterItems = [ordered]@{}
            foreach ($item in $After) { $afterItems[([string]$item[$listKey]).ToLowerInvariant()] = $item }
            foreach ($itemKey in @($beforeItems.Keys) + @($afterItems.Keys | Where-Object { -not $beforeItems.Contains($_) })) {
                $label = if ($beforeItems.Contains($itemKey)) { [string]$beforeItems[$itemKey][$listKey] } else { [string]$afterItems[$itemKey][$listKey] }
                $childPath = '{0}[{1}={2}]' -f $Path, $listKey, $label
                if (-not $afterItems.Contains($itemKey)) { & $add 'removed' $childPath $beforeItems[$itemKey] $null; continue }
                if (-not $beforeItems.Contains($itemKey)) { & $add 'added' $childPath $null $afterItems[$itemKey]; continue }
                foreach ($difference in @(Compare-AvmJsonValue -Before $beforeItems[$itemKey] -After $afterItems[$itemKey] -Path $childPath -MaxLength $MaxLength)) {
                    $differences.Add($difference)
                }
            }
            return $differences.ToArray()
        }
        $count = [math]::Max($Before.Count, $After.Count)
        $scalars = @(@($Before) + @($After) | Where-Object { $_ -is [System.Collections.IDictionary] -or ($_ -is [System.Collections.IList] -and $_ -isnot [string]) }).Count -eq 0
        if ($scalars -and $Before.Count -eq $After.Count -and $count -gt 1) {
            $beforeSorted = (@($Before | ForEach-Object { ConvertTo-Json -InputObject $_ -Compress }) | Sort-Object -CaseSensitive) -join "`n"
            $afterSorted = (@($After | ForEach-Object { ConvertTo-Json -InputObject $_ -Compress }) | Sort-Object -CaseSensitive) -join "`n"
            if ($beforeSorted -ceq $afterSorted) {
                if ((ConvertTo-Json -InputObject @($Before) -Compress) -cne (ConvertTo-Json -InputObject @($After) -Compress)) {
                    & $add 'reordered' $Path $Before $After
                }
                return $differences.ToArray()
            }
        }
        for ($index = 0; $index -lt $count; $index++) {
            $childPath = '{0}[{1}]' -f $Path, $index
            if ($index -ge $After.Count) { & $add 'removed' $childPath $Before[$index] $null; continue }
            if ($index -ge $Before.Count) { & $add 'added' $childPath $null $After[$index]; continue }
            foreach ($difference in @(Compare-AvmJsonValue -Before $Before[$index] -After $After[$index] -Path $childPath -MaxLength $MaxLength)) {
                $differences.Add($difference)
            }
        }
        return $differences.ToArray()
    }

    $equal = if ($null -eq $Before -or $null -eq $After) {
        $null -eq $Before -and $null -eq $After
    }
    elseif ($Before -is [string] -and $After -is [string]) {
        if ($Before -match '^/subscriptions/' -or $After -match '^/subscriptions/') { $Before -ieq $After } else { $Before -ceq $After }
    }
    elseif (($Before -is [bool]) -ne ($After -is [bool])) {
        $false
    }
    elseif ($Before -is [System.Collections.IDictionary] -or $After -is [System.Collections.IDictionary] -or $beforeIsList -or $afterIsList) {
        $false
    }
    else {
        [string]$Before -ceq [string]$After
    }
    if (-not $equal) { & $add 'changed' $Path $Before $After }
    return $differences.ToArray()
}

function Test-AvmJsonPathMatch {
    <#
    .SYNOPSIS
        Test whether a difference path equals a rule path or lies beneath it.

    .DESCRIPTION
        With -AnyDepth the rule path may also start at any segment, so
        'etag' matches 'properties.securityRules[name=a].etag' too.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $Prefix,
        [switch] $AnyDepth
    )

    if ($AnyDepth) {
        return $Path -imatch ('(?:^|\.|\])' + [regex]::Escape($Prefix) + '(?:$|\.|\[)')
    }
    return $Path -ieq $Prefix -or
    $Path.StartsWith($Prefix + '.', [System.StringComparison]::OrdinalIgnoreCase) -or
    $Path.StartsWith($Prefix + '[', [System.StringComparison]::OrdinalIgnoreCase)
}

function Compare-AvmArmSnapshot {
    <#
    .SYNOPSIS
        Compare baseline and post-upgrade ARM snapshots.

    .DESCRIPTION
        For each baseline resource, reports whether it was deleted, could not
        be read, or changed. Paths that differ between the two baseline reads
        drift on their own and are ignored, as are the policy's volatile
        properties at any depth (a child's etag changes with its parent) and
        the module's ignore rules. Changes under a module's require rules have
        severity 'fail'; other changes are 'review'.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Baseline,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Repeat,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $After,
        [AllowEmptyCollection()] [string[]] $VolatileProperty = @(),
        [AllowEmptyCollection()] [object[]] $Ignore = @(),
        [AllowEmptyCollection()] [object[]] $Require = @(),
        [int] $MaxLength = 160
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $results = [System.Collections.Generic.List[object]]::new()
    foreach ($key in $Baseline.Keys) {
        $before = $Baseline[$key]
        $result = [pscustomobject][ordered]@{
            Id          = $before.Id
            Type        = $before.Type
            Outcome     = 'unchanged'
            Error       = $null
            Differences = @()
        }
        $afterEntry = if ($After.Contains($key)) { $After[$key] } else { $null }
        if ($before.Status -cne 'ok') {
            $result.Outcome = 'unreadable-baseline'
            $result.Error = $before.Error
        }
        elseif ($null -eq $afterEntry) {
            $result.Outcome = 'not-checked'
        }
        elseif ($afterEntry.Status -ceq 'missing') {
            $result.Outcome = 'deleted'
        }
        elseif ($afterEntry.Status -cne 'ok') {
            $result.Outcome = 'unreadable'
            $result.Error = $afterEntry.Error
        }
        else {
            $learned = @()
            if ($Repeat.Contains($key) -and $Repeat[$key].Status -ceq 'ok') {
                $learned = @(Compare-AvmJsonValue -Before $before.Body -After $Repeat[$key].Body -MaxLength $MaxLength | ForEach-Object Path)
            }
            $kept = foreach ($difference in @(Compare-AvmJsonValue -Before $before.Body -After $afterEntry.Body -MaxLength $MaxLength)) {
                $path = $difference.Path
                if (@($learned | Where-Object { Test-AvmJsonPathMatch -Path $path -Prefix $_ }).Count -gt 0) { continue }
                if (@($VolatileProperty | Where-Object { Test-AvmJsonPathMatch -Path $path -Prefix $_ -AnyDepth }).Count -gt 0) { continue }
                if (@($Ignore | Where-Object { $_.Type -ieq $before.Type -and (Test-AvmJsonPathMatch -Path $path -Prefix $_.Path) }).Count -gt 0) { continue }
                $required = @($Require | Where-Object { $_.Type -ieq $before.Type -and (Test-AvmJsonPathMatch -Path $path -Prefix $_.Path) }) | Select-Object -First 1
                $difference | Add-Member -NotePropertyName Severity -NotePropertyValue $(if ($required) { 'fail' } else { 'review' }) -PassThru |
                    Add-Member -NotePropertyName Reason -NotePropertyValue $(if ($required) { $required.Reason } else { $null }) -PassThru
            }
            $result.Differences = @($kept)
            if ($result.Differences.Count -gt 0) { $result.Outcome = 'changed' }
        }
        $results.Add($result)
    }
    return $results.ToArray()
}
