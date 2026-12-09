#Requires -Version 7.4

function Get-AvmIssueTriageFormField {
    <#
    .SYNOPSIS
        Read an issue-form answer: the first non-blank line under an exact heading.
    .DESCRIPTION
        Stops at the next `### ` heading, trims ASCII whitespace, and treats the
        `_No response_` marker for empty optional fields as no answer.
    .PARAMETER Body
        Issue body with carriage returns removed.
    .PARAMETER Heading
        Exact heading line, including the leading `### `.
    .EXAMPLE
        Get-AvmIssueTriageFormField -Body $body -Heading '### Module Name'
    .OUTPUTS
        String with the answer, or an empty string.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Body,
        [Parameter(Mandatory)] [string] $Heading
    )

    $found = $false
    foreach ($line in $Body.Split("`n")) {
        if ($line -ceq $Heading) { $found = $true; continue }
        if (-not $found) { continue }
        if ($line.StartsWith('### ', [StringComparison]::Ordinal)) { return '' }
        if ($line -cmatch '[^ \t]') {
            $value = $line.Trim([char[]]" `t`n`v`f`r")
            if ($value -ceq '_No response_') { return '' }
            return $value
        }
    }
    return ''
}

function Get-AvmIssueTriageModulePathMention {
    <#
    .SYNOPSIS
        Extract slash and dotted AVM module paths from issue text, sorted and unique.
    .DESCRIPTION
        Dotted forms such as avm.res.storage.storage-account are returned in slash form.
    .PARAMETER Text
        Issue title or body.
    .EXAMPLE
        Get-AvmIssueTriageModulePathMention -Text 'Blob fails in avm/res/storage/storage-account'
    .OUTPUTS
        String array of module paths.
    #>
    [CmdletBinding()]
    [OutputType([string[]], [object[]])]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Text)

    $paths = [Collections.Generic.List[string]]::new()
    foreach ($match in [regex]::Matches($Text, 'avm/(res|ptn|utl)/[a-z0-9-]+(/[a-z0-9-]+)+')) { $paths.Add($match.Value) }
    foreach ($match in [regex]::Matches($Text, 'avm\.(res|ptn|utl)\.[a-z0-9-]+(\.[a-z0-9-]+)+')) { $paths.Add($match.Value.Replace('.', '/')) }
    return , (Get-AvmIssueTriageSortedUniqueString -InputObject $paths)
}

function Resolve-AvmIssueTriageNearestModulePath {
    <#
    .SYNOPSIS
        Walk a mentioned path up to the nearest directory that holds a main.bicep.
    .PARAMETER WorkspacePath
        Checkout of the repository's default branch.
    .PARAMETER Path
        Mentioned module path, such as avm/res/storage/storage-account/blob-service.
    .EXAMPLE
        Resolve-AvmIssueTriageNearestModulePath -WorkspacePath $env:GITHUB_WORKSPACE -Path 'avm/res/storage/storage-account/blob-service'
    .OUTPUTS
        String with the nearest module path, or $null when none exists.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string] $WorkspacePath,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Path
    )

    $current = $Path
    while ($current -cmatch '^avm/(res|ptn|utl)/[a-z0-9-]+/[a-z0-9-]+') {
        if ([IO.File]::Exists("$WorkspacePath/$current/main.bicep")) { return $current }
        $current = $current.Substring(0, $current.LastIndexOf('/'))
    }
    return $null
}

function Write-AvmIssueTriageUnresolvedModuleScope {
    <#
    .SYNOPSIS
        Write module-scope.json and triage-module-scope.md for a module scope that was not resolved.
    .PARAMETER OutputDirectory
        Directory that receives the module scope files.
    .PARAMETER Reason
        Short reason shown in the public scope line.
    .PARAMETER Mentioned
        Module paths found in the issue, with their source and resolved path.
    .EXAMPLE
        Write-AvmIssueTriageUnresolvedModuleScope -OutputDirectory /tmp/gh-aw/agent -Reason 'invalid issue number'
    .OUTPUTS
        None. Writes module-scope.json and triage-module-scope.md.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)] [string] $OutputDirectory,
        [Parameter(Mandatory)] [string] $Reason,
        [AllowEmptyCollection()] [Collections.Generic.List[object]] $Mentioned = [Collections.Generic.List[object]]::new()
    )

    if (-not $PSCmdlet.ShouldProcess($OutputDirectory, 'Write unresolved module scope')) { return }
    Write-AvmIssueTriageJsonFile -Path (Join-Path -Path $OutputDirectory -ChildPath 'module-scope.json') -InputObject ([ordered]@{
            version = 1; loaded = $true; resolved = $false; reason = $Reason; source = $null
            module_path = $null; child_module_path = $null; mentioned_modules = $Mentioned
        })
    Write-AvmIssueTriageTextFile -Path (Join-Path -Path $OutputDirectory -ChildPath 'triage-module-scope.md') `
        -Content "- **Module scope:** not resolved ($Reason). Duplicate, PR, and release evidence fell back to repository-wide searches.`n"
    Write-Host "Module scope: unresolved ($Reason)"
}

function Get-AvmIssueTriagePublishedModuleVersion {
    <#
    .SYNOPSIS
        List the exact `<path>/<x.y.z>` tag versions of a module, version sorted.
    .PARAMETER Repository
        Repository that holds the tags, in owner/name form.
    .PARAMETER ModulePath
        Module path that prefixes the tags.
    .EXAMPLE
        Get-AvmIssueTriagePublishedModuleVersion -Repository Azure/bicep-registry-modules -ModulePath 'avm/res/storage/storage-account'
    .OUTPUTS
        String array of versions, oldest first.
    #>
    [CmdletBinding()]
    [OutputType([string[]], [object[]])]
    param(
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [string] $ModulePath
    )

    $pages = Invoke-AvmIssueTriageGitHubCli -ArgumentList @(
        'api', '--paginate', '--slurp', "repos/$Repository/git/matching-refs/tags/$ModulePath/")
    $pattern = '^refs/tags/' + [regex]::Escape($ModulePath) + '/([0-9]+\.[0-9]+\.[0-9]+)$'
    $versions = foreach ($reference in @(Get-AvmIssueTriagePaginatedItem -PaginatedResponse $pages)) {
        $name = Get-AvmIssueTriageJsonProperty -InputObject $reference -Path 'ref'
        if ($name -is [string]) {
            $match = [regex]::Match($name, $pattern)
            if ($match.Success) { $match.Groups[1].Value }
        }
    }
    return , (Get-AvmIssueTriageSortedVersion -InputObject ([string[]]@($versions)))
}

function Get-AvmIssueTriageModuleOwner {
    <#
    .SYNOPSIS
        Read string owners from metadata.json, or $null when the file cannot be read.
    .PARAMETER MetadataPath
        Path of the module's metadata.json.
    .EXAMPLE
        Get-AvmIssueTriageModuleOwner -MetadataPath (Join-Path -Path $env:GITHUB_WORKSPACE -ChildPath 'avm/res/storage/storage-account/metadata.json')
    .OUTPUTS
        List[object] of owner strings, or $null.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.List[object]], [object[]])]
    param([Parameter(Mandatory)] [string] $MetadataPath)

    $metadata = Read-AvmIssueTriageJsonFile -Path $MetadataPath
    if ($null -eq $metadata) { return $null }
    try {
        $owners = Get-AvmIssueTriageJsonFallback -Value (Get-AvmIssueTriageJsonProperty -InputObject $metadata -Path 'owners') `
            -Fallback ([Collections.Generic.List[object]]::new())
    }
    catch { return $null }
    if ($owners -is [Collections.IDictionary]) { $values = @($owners.Values) }
    elseif ($owners -is [Collections.Generic.List[object]]) { $values = $owners.ToArray() }
    else { return $null }
    $result = [Collections.Generic.List[object]]::new()
    foreach ($owner in $values) { if ($owner -is [string]) { $result.Add($owner) } }
    return , $result
}

function Get-AvmIssueTriageDeclaredModuleVersion {
    <#
    .SYNOPSIS
        Read the digits and dots of version.json's version field, or an empty string.
    .PARAMETER VersionPath
        Path of the module's version.json.
    .EXAMPLE
        Get-AvmIssueTriageDeclaredModuleVersion -VersionPath (Join-Path -Path $env:GITHUB_WORKSPACE -ChildPath 'avm/res/storage/storage-account/version.json')
    .OUTPUTS
        String.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [string] $VersionPath)

    $document = Read-AvmIssueTriageJsonFile -Path $VersionPath
    try { $version = Get-AvmIssueTriageJsonProperty -InputObject $document -Path 'version' }
    catch { return '' }
    if (-not (Test-AvmIssueTriageJsonTruthy -Value $version)) { return '' }
    $text = if ($version -is [string]) { $version }
    elseif ($version -is [bool]) { 'true' }
    else { ConvertTo-AvmIssueTriageJson -InputObject $version }
    return [regex]::Replace($text, '[^0-9.]', '')
}

function Get-AvmIssueTriageModuleConsumerPin {
    <#
    .SYNOPSIS
        Find published-version pins of a module from other modules, excluding test fixtures.
    .DESCRIPTION
        Searches every regular *.bicep file under avm/ in ordinal path order, so the
        result is deterministic.
    .PARAMETER WorkspacePath
        Checkout of the repository's default branch.
    .PARAMETER ModulePath
        Top-level module path whose pins are searched for.
    .EXAMPLE
        Get-AvmIssueTriageModuleConsumerPin -WorkspacePath $env:GITHUB_WORKSPACE -ModulePath 'avm/res/storage/storage-account'
    .OUTPUTS
        List[object] of ordered dictionaries with file, line, and version.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.List[object]], [object[]])]
    param(
        [Parameter(Mandatory)] [string] $WorkspacePath,
        [Parameter(Mandatory)] [string] $ModulePath
    )

    $needle = "'br/public:${ModulePath}:"
    $pattern = [regex]::new("'br/public:" + [regex]::Escape($ModulePath) + ":[0-9]+\.[0-9]+\.[0-9]+'")
    $files = [string[]]@(Get-AvmIssueTriageFileSystemEntry -Root $WorkspacePath -RelativePath 'avm' |
            Where-Object { $_.IsFile -and $_.Name.EndsWith('.bicep', [StringComparison]::Ordinal) } |
            ForEach-Object Path)
    [Array]::Sort($files, [StringComparer]::Ordinal)
    $pins = [Collections.Generic.List[object]]::new()
    foreach ($file in $files) {
        if ($file.StartsWith("$ModulePath/", [StringComparison]::Ordinal) -or $file.Contains('/tests/')) { continue }
        $content = [IO.File]::ReadAllText((Join-Path -Path $WorkspacePath -ChildPath $file))
        if (-not $content.Contains($needle)) { continue }
        $lines = $content.Split("`n")
        for ($index = 0; $index -lt $lines.Count; $index++) {
            foreach ($match in $pattern.Matches($lines[$index])) {
                $pins.Add([ordered]@{
                        file    = $file
                        line    = [long]($index + 1)
                        version = $match.Value.Substring($needle.Length).TrimEnd("'")
                    })
            }
        }
    }
    return , $pins
}

function Save-AvmIssueTriageModuleScope {
    <#
    .SYNOPSIS
        Resolve which Bicep module an issue is about and write module-scope.json and triage-module-scope.md.
    .DESCRIPTION
        Uses the issue form's Module Name answer, then a module path in the title, then
        one in the body. Writes an unresolved contract first so an interrupted run never
        leaves stale scope. Values copied from the issue are reduced to safe characters
        because the rendered line is published in a public comment.
    .PARAMETER Repository
        Repository that owns the issue, in owner/name form.
    .PARAMETER IssueNumber
        Issue to read.
    .PARAMETER WorkspacePath
        Checkout of the repository's default branch.
    .PARAMETER OutputDirectory
        Directory that receives the module scope files.
    .PARAMETER Configuration
        Issue triage configuration from Get-AvmIssueTriageConfiguration.
    .PARAMETER Cache
        Run-scoped issue cache shared with Get-AvmIssueTriageTargetIssue.
    .EXAMPLE
        Save-AvmIssueTriageModuleScope -Repository Azure/bicep-registry-modules -IssueNumber 7593 -WorkspacePath $env:GITHUB_WORKSPACE `
            -OutputDirectory /tmp/gh-aw/agent -Configuration $configuration -Cache $cache
    .OUTPUTS
        None. Writes module-scope.json and triage-module-scope.md.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $IssueNumber,
        [Parameter(Mandatory)] [string] $WorkspacePath,
        [Parameter(Mandatory)] [string] $OutputDirectory,
        [Parameter(Mandatory)] [hashtable] $Configuration,
        [Parameter(Mandatory)] [hashtable] $Cache
    )

    if (-not $PSCmdlet.ShouldProcess($OutputDirectory, 'Write module scope evidence')) { return }
    Write-AvmIssueTriageUnresolvedModuleScope -OutputDirectory $OutputDirectory -Reason 'module scope step did not finish'
    if ($IssueNumber -cnotmatch '^[1-9][0-9]*$') {
        Write-AvmIssueTriageUnresolvedModuleScope -OutputDirectory $OutputDirectory -Reason 'invalid issue number'
        return
    }
    try { $issue = Get-AvmIssueTriageTargetIssue -Repository $Repository -IssueNumber $IssueNumber -Cache $Cache }
    catch {
        Write-AvmIssueTriageUnresolvedModuleScope -OutputDirectory $OutputDirectory -Reason 'issue metadata unavailable'
        return
    }

    $text = @{
        title = ([string](Get-AvmIssueTriageJsonFallback -Value (Get-AvmIssueTriageJsonProperty -InputObject $issue -Path 'title') -Fallback '')).Replace("`r", '')
        body  = ([string](Get-AvmIssueTriageJsonFallback -Value (Get-AvmIssueTriageJsonProperty -InputObject $issue -Path 'body') -Fallback '')).Replace("`r", '')
    }
    $dropdown = Select-AvmIssueTriageCodePointPrefix -Count 120 -Text ([regex]::Replace(
            (Get-AvmIssueTriageFormField -Body $text.body -Heading '### Module Name'), '[^a-z0-9/-]', ''))
    $reportedVersion = Select-AvmIssueTriageCodePointPrefix -Count 40 -Text ([regex]::Replace(
            (Get-AvmIssueTriageFormField -Body $text.body -Heading '### (Optional) Module Version'), '[^0-9A-Za-z.,_ -]', ''))

    $mentioned = [Collections.Generic.List[object]]::new()
    foreach ($source in @('title', 'body')) {
        $paths = Get-AvmIssueTriageModulePathMention -Text $text[$source]
        foreach ($path in $paths) {
            $mentioned.Add([ordered]@{
                    mentioned = $path
                    source    = $source
                    resolved  = Resolve-AvmIssueTriageNearestModulePath -WorkspacePath $WorkspacePath -Path $path
                })
        }
    }

    $candidate = $null
    $origin = $null
    if ($dropdown) {
        $candidate = Resolve-AvmIssueTriageNearestModulePath -WorkspacePath $WorkspacePath -Path $dropdown
        $origin = 'template_module_name'
    }
    foreach ($source in @('title', 'body')) {
        if ($candidate) { break }
        $candidate = @($mentioned | Where-Object { $_.source -ceq $source -and $null -ne $_.resolved } | ForEach-Object { $_.resolved }) |
            Select-Object -First 1
        $origin = "${source}_path"
    }
    if (-not $candidate) {
        Write-AvmIssueTriageUnresolvedModuleScope -OutputDirectory $OutputDirectory -Mentioned $mentioned `
            -Reason 'no existing avm/res, avm/ptn, or avm/utl module path in the issue'
        return
    }

    $top = (@($candidate.Split('/')) | Select-Object -First 4) -join '/'
    if ($top -cnotmatch '^avm/(res|ptn|utl)/[a-z0-9-]+/[a-z0-9-]+$' -or -not [IO.File]::Exists("$WorkspacePath/$top/main.bicep")) {
        Write-AvmIssueTriageUnresolvedModuleScope -OutputDirectory $OutputDirectory -Mentioned $mentioned `
            -Reason "resolved path $candidate has no top-level module"
        return
    }
    $child = if ($candidate -cne $top) { $candidate } else { '' }

    try {
        $entries = @(Get-AvmIssueTriageFileSystemEntry -Root $WorkspacePath -RelativePath $top)
        $children = [string[]]@($entries | Where-Object { $_.Name -ceq 'main.bicep' -and -not $_.Path.Contains('/tests/') } |
                ForEach-Object { $_.Path.Substring(0, $_.Path.LastIndexOf('/')) } | Where-Object { $_ -cne $top })
        [Array]::Sort($children, [StringComparer]::Ordinal)
        $scenarios = [string[]]@(Get-AvmIssueTriageFileSystemEntry -Root $WorkspacePath -RelativePath "$top/tests/e2e" -NoRecurse |
                Where-Object IsDirectory | ForEach-Object Name)
        [Array]::Sort($scenarios, [StringComparer]::Ordinal)
        $bicepFiles = @($entries | Where-Object { $_.IsFile -and $_.Name.EndsWith('.bicep', [StringComparison]::Ordinal) })
        $sources = [string[]]@($bicepFiles | Where-Object { -not $_.Path.Contains('/tests/') } | ForEach-Object Path)
        [Array]::Sort($sources, [StringComparer]::Ordinal)
        $commonTypes = foreach ($file in $bicepFiles) {
            $content = [IO.File]::ReadAllText((Join-Path -Path $WorkspacePath -ChildPath $file.Path))
            foreach ($match in [regex]::Matches($content, 'br/public:avm/utl/types/avm-common-types:[0-9.]+')) {
                $match.Value.Substring($match.Value.LastIndexOf(':') + 1)
            }
        }
        $commonTypes = Get-AvmIssueTriageSortedVersion -InputObject ([string[]]@($commonTypes)) -Unique
        $owners = Get-AvmIssueTriageModuleOwner -MetadataPath (Join-Path -Path $WorkspacePath -ChildPath $top -AdditionalChildPath 'metadata.json')
        $moduleVersion = Get-AvmIssueTriageDeclaredModuleVersion -VersionPath (Join-Path -Path $WorkspacePath -ChildPath $top -AdditionalChildPath 'version.json')
        $consumers = Get-AvmIssueTriageModuleConsumerPin -WorkspacePath $WorkspacePath -ModulePath $top

        $tagsOk = $true
        try { $versions = Get-AvmIssueTriagePublishedModuleVersion -Repository $Repository -ModulePath $top }
        catch {
            $tagsOk = $false
            $versions = [string[]]@()
        }
        $childLatest = ''
        if ($child) {
            try {
                $childVersions = Get-AvmIssueTriagePublishedModuleVersion -Repository $Repository -ModulePath $child
                if ($childVersions.Count -gt 0) { $childLatest = $childVersions[-1] }
            }
            catch { $childLatest = '' }
        }

        $optional = { param([string] $Value) if ($Value.Length -gt 0) { $Value } else { $null } }
        $limits = $Configuration['limits']
        $sourceLimit = [int]$limits['sourceFileCount']
        $pinLimit = [int]$limits['consumerPinCount']
        $others = Get-AvmIssueTriageSortedUniqueString -InputObject @($mentioned | Where-Object { $null -ne $_.resolved } |
                ForEach-Object { (@($_.resolved.Split('/')) | Select-Object -First 4) -join '/' })
        $scope = [ordered]@{
            version                        = 1
            loaded                         = $true
            resolved                       = $true
            reason                         = $null
            source                         = $origin
            module_path                    = $top
            module_type                    = $top.Split('/')[1]
            child_module_path              = & $optional $child
            child_latest_published_version = & $optional ([string]$childLatest)
            template_module_name           = & $optional $dropdown
            mentioned_modules              = $mentioned
            other_modules_mentioned        = [string[]]@($others | Where-Object { $_ -cne $top })
            owners                         = $owners
            version_file                   = & $optional $moduleVersion
            reported_version               = & $optional $reportedVersion
            published                      = [ordered]@{
                lookup_succeeded = $tagsOk
                count            = [long]$versions.Count
                latest_version   = & $optional ([string](@($versions) | Select-Object -Last 1))
            }
            child_modules                  = $children
            e2e_scenarios                  = $scenarios
            source_files                   = [string[]]@($sources | Select-Object -First $sourceLimit)
            source_files_truncated         = $sources.Count -gt $sourceLimit
            avm_common_types_versions      = $commonTypes
            consumers                      = [ordered]@{
                count     = [long]$consumers.Count
                pins      = @($consumers | Select-Object -First $pinLimit)
                truncated = $consumers.Count -gt $pinLimit
            }
        }
        $line = Format-AvmIssueTriageModuleScopeLine -Scope $scope
    }
    catch {
        Write-Host "Module scope assembly failed: $($_.Exception.Message)"
        Write-AvmIssueTriageUnresolvedModuleScope -OutputDirectory $OutputDirectory -Mentioned $mentioned -Reason 'module scope assembly failed'
        return
    }
    Write-AvmIssueTriageJsonFile -Path (Join-Path -Path $OutputDirectory -ChildPath 'module-scope.json') -InputObject $scope
    Write-AvmIssueTriageTextFile -Path (Join-Path -Path $OutputDirectory -ChildPath 'triage-module-scope.md') -Content "$line`n"
    Write-Host $line
}

function Format-AvmIssueTriageModuleScopeLine {
    <#
    .SYNOPSIS
        Render the one-line module scope summary that the agent pastes into its comment.
    .PARAMETER Scope
        Resolved module scope, as written to module-scope.json.
    .EXAMPLE
        Format-AvmIssueTriageModuleScopeLine -Scope $scope
    .OUTPUTS
        String with one Markdown list item, without a trailing newline.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [Collections.IDictionary] $Scope)

    $origins = @{ template_module_name = 'the Module Name field'; title_path = 'a path in the title'; body_path = 'a path in the body' }
    $line = '- **Module scope:** `' + $Scope['module_path'] + '`'
    if ($Scope['child_module_path']) { $line += ' (child `' + $Scope['child_module_path'] + '`)' }
    $line += ', from ' + $origins[$Scope['source']]
    $line += '. `version.json`: ' + (Get-AvmIssueTriageJsonFallback -Value $Scope['version_file'] -Fallback 'missing')
    $published = $Scope['published']
    $line += '; latest published: ' + $(if ($published['lookup_succeeded']) {
            Get-AvmIssueTriageJsonFallback -Value $published['latest_version'] -Fallback 'none'
        }
        else { 'lookup failed' })
    $line += '; reported: ' + (Get-AvmIssueTriageJsonFallback -Value $Scope['reported_version'] -Fallback 'not given')
    $line += "; $(@($Scope['child_modules']).Count) child module(s), $(@($Scope['e2e_scenarios']).Count) E2E scenario(s), "
    $line += "$($Scope['consumers']['count']) pinned reference(s) from other modules."
    $others = @($Scope['other_modules_mentioned'])
    if ($others.Count -gt 0) {
        $line += ' Also mentioned: ' + (@($others | ForEach-Object { '`' + $_ + '`' }) -join ', ') + '.'
    }
    return $line
}
