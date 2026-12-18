function Assert-AvmTerraformReleaseContext {
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $TargetCommit
    )

    if ($TargetCommit -cnotmatch '^[0-9a-f]{40}$') {
        throw [ArgumentException]::new(
            'Terraform release commits must be full lowercase SHA-1 identifiers.')
    }
    $resolvedRoot = (Resolve-Path -LiteralPath $Root -ErrorAction Stop).ProviderPath
    $head = Invoke-AvmReleaseGit -Root $resolvedRoot `
        -Arguments @('rev-parse', 'HEAD')
    if ($head.StdOut.Trim() -cne $TargetCommit) {
        throw [InvalidOperationException]::new(
            'The release checkout must be at the selected target commit.')
    }
    $origin = Invoke-AvmReleaseGit -Root $resolvedRoot `
        -Arguments @('config', '--get', 'remote.origin.url')
    if ($origin.StdOut.Trim() -cnotmatch
        '^(?:https://github\.com/|git@github\.com:)Azure/avm(?:\.git)?$') {
        throw [InvalidOperationException]::new(
            'Terraform monorepo releases are restricted to Azure/avm.')
    }
}

function Assert-AvmTerraformReleaseTagCandidate {
    param([string] $Root, [string] $Tag, [object] $Record)

    if ($Record.ObjectId -ceq $Record.Commit) {
        throw [AvmConfigurationException]::new(
            "Terraform release tag '$Tag' is occupied by a lightweight tag. Import tags must be annotated in the monorepo; legacy tags can stay lightweight.")
    }
    $available = Invoke-AvmReleaseGit -Root $Root `
        -Arguments @('cat-file', '-e', $Record.ObjectId) -AllowFailure
    if ($available.ExitCode -ne 0) {
        $null = Invoke-AvmReleaseGit -Root $Root `
            -Arguments @('fetch', '--no-tags', '--no-write-fetch-head', 'origin', "refs/tags/$Tag") -Remote
    }
    $object = Invoke-AvmReleaseGit -Root $Root -Arguments @('cat-file', 'tag', $Record.ObjectId)
    $parts = $object.StdOut -split "`n`n", 2
    if ($parts.Count -ne 2 -or [string]::IsNullOrWhiteSpace($parts[1]) -or
        -not $parts[0].StartsWith("object $($Record.Commit)`ntype commit`ntag $Tag`n", [StringComparison]::Ordinal)) {
        throw [AvmConfigurationException]::new("Terraform release tag '$Tag' does not annotate the expected commit.")
    }
}

function Get-AvmTerraformReleaseTagState {
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $TargetCommit,
        [Parameter(Mandatory)] [Collections.IDictionary] $Tags,
        [string] $ExpectedTag
    )

    $prefix = "$ModulePath/"
    $versionPattern = '(?<version>(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*))\z'
    $pattern = '^' + [regex]::Escape($prefix) + $versionPattern
    $versions = @{}
    foreach ($tag in @($Tags.Keys)) {
        if (-not $tag.StartsWith($prefix, [StringComparison]::Ordinal)) { continue }
        $match = [regex]::Match([string]$tag, $pattern)
        $version = $null
        if (-not $match.Success) {
            Write-Warning "Ignoring Terraform release tag '$tag': not a supported stable SemVer for '$ModulePath'."
            continue
        }
        if (-not [version]::TryParse($match.Groups['version'].Value, [ref]$version)) {
            throw [AvmConfigurationException]::new("Terraform release tag '$tag' exceeds the supported version range.")
        }
        $versions[[string]$tag] = $version
    }
    $ordered = @($versions.Keys | Sort-Object { $versions[$_] } -Descending)
    if ($ordered.Count -gt 0) {
        Assert-AvmTerraformReleaseTagCandidate -Root $Root -Tag $ordered[0] -Record $Tags[$ordered[0]]
    }
    $laterCommit = $TargetCommit
    $laterRef = 'the release target'
    foreach ($tag in $ordered) {
        $commit = $Tags[$tag].Commit
        if ($commit -cne $laterCommit) {
            $available = Invoke-AvmReleaseGit -Root $Root `
                -Arguments @('cat-file', '-e', "${commit}^{commit}") -AllowFailure
            if ($available.ExitCode -ne 0) {
                $null = Invoke-AvmReleaseGit -Root $Root `
                    -Arguments @('fetch', '--no-tags', 'origin', $commit) -Remote
            }
            $ancestor = Invoke-AvmReleaseGit -Root $Root `
                -Arguments @('merge-base', '--is-ancestor', $commit, $laterCommit) -AllowFailure
            if ($ancestor.ExitCode -eq 1) {
                throw [AvmConfigurationException]::new("Terraform release tag '$tag' is not an ancestor of $laterRef.")
            }
            if ($ancestor.ExitCode -ne 0) {
                throw [InvalidOperationException]::new("Cannot verify Terraform release ancestry for '$tag': $($ancestor.StdErr)")
            }
        }
        $laterCommit = $commit
        $laterRef = "'$tag'"
    }
    $reusedTag = if ($ordered.Count -gt 0 -and
        $Tags[$ordered[0]].Commit -ceq $TargetCommit) {
        $ordered[0]
    }
    else { $null }
    if ($reusedTag -and $reusedTag -cne $ExpectedTag) {
        return [pscustomobject]@{ ReusedTag = $reusedTag }
    }
    $baselineTag = @($ordered | Where-Object { $_ -cne $reusedTag } |
            Select-Object -First 1)
    $baseCommit = if ($baselineTag.Count -eq 0) { '' } else {
        [string]$Tags[$baselineTag[0]].Commit
    }
    $baseVersion = if ($baselineTag.Count -eq 0) {
        [version]'0.0.0'
    }
    else {
        [version]$baselineTag[0].Substring($ModulePath.Length + 1)
    }
    if ($baseCommit -and $reusedTag) {
        Assert-AvmTerraformReleaseTagCandidate -Root $Root -Tag $baselineTag[0] -Record $Tags[$baselineTag[0]]
    }
    return [pscustomobject]@{
        BaseCommit     = $baseCommit
        BaseTag        = if ($baselineTag.Count -eq 0) { '' } else { $baselineTag[0] }
        BaseVersion    = $baseVersion
        HighestVersion = if ($reusedTag) { $versions[$reusedTag] } else { $baseVersion }
        ReusedTag      = $reusedTag
    }
}

function Test-AvmTerraformReleaseTreeChanged {
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $BaseCommit,
        [Parameter(Mandatory)] [string] $TargetCommit
    )

    if ([string]::IsNullOrEmpty($BaseCommit)) {
        $tree = Invoke-AvmReleaseGit -Root $Root `
            -Arguments @('ls-tree', '--name-only', $TargetCommit, '--', $ModulePath)
        return -not [string]::IsNullOrWhiteSpace($tree.StdOut)
    }
    $diff = Invoke-AvmReleaseGit -Root $Root -Arguments @(
        'diff', '--quiet', '--no-renames', $BaseCommit, $TargetCommit,
        '--', $ModulePath
    ) -AllowFailure
    if ($diff.ExitCode -notin @(0, 1)) {
        throw [InvalidOperationException]::new(
            "Cannot determine the net release tree change for '$ModulePath': $($diff.StdErr)")
    }
    if ($diff.ExitCode -eq 0) { return $false }
    $files = Invoke-AvmReleaseGit -Root $Root -Arguments @(
        'diff', '--no-renames', '--name-only', '-z', $BaseCommit, $TargetCommit,
        '--', $ModulePath
    )
    $changed = @($files.StdOut -split "`0" | Where-Object { $_ })
    # Depends on avm.tf.monorepo-metadata-files-must-be-in-scopes rejecting stray metadata before merge.
    return @(Test-AvmMetadataOnlyModuleChangesInternal -Root $Root `
            -BaseCommit $BaseCommit -HeadCommit $TargetCommit -ChangedFiles $changed `
            -ModulePaths @($ModulePath) -Ecosystem terraform -SkipScopeValidation).Count -eq 0
}

function Assert-AvmTerraformReleaseTitle {
    param([long] $PullRequestNumber, [string] $Title)

    if ([string]::IsNullOrWhiteSpace($Title) -or $Title -cnotmatch
        '^(?:build|chore|ci|docs|feat|fix|perf|refactor|revert|style|test)(?:\([^)]+\))?!?: \S.*$') {
        throw [AvmConfigurationException]::new(
            "Pull request #$PullRequestNumber must have a conventional-commit title.")
    }
}

function Assert-AvmTerraformReleasePullRequest {
    param([Parameter(Mandatory)] [object] $PullRequest)

    $number = [long]$PullRequest.number
    Assert-AvmTerraformReleaseTitle -PullRequestNumber $number -Title ([string]$PullRequest.title)
    $labels = @($PullRequest.labels | ForEach-Object { [string]$_.name })
    $bumpLabels = @($labels | Where-Object {
            $_ -cin @('major', 'minor', 'patch')
        })
    if ($bumpLabels.Count -ne 1) {
        throw [AvmConfigurationException]::new(
            "Pull request #$number must have exactly one major, minor, or patch label.")
    }
    return $bumpLabels[0]
}

function Read-AvmTerraformReleaseAdditionalNote {
    param([AllowEmptyString()] [string] $Body = '')

    $Body = $Body.Replace("`r`n", "`n")
    Add-Type -AssemblyName Markdig.Signed
    $start = -1
    $end = $Body.Length
    foreach ($block in [Markdig.Markdown]::Parse($Body)) {
        if ($block -isnot [Markdig.Syntax.HeadingBlock] -or $block.Level -ne 1) {
            continue
        }
        $heading = $Body.Substring($block.Span.Start, $block.Span.Length)
        if ($heading -imatch '^#[ \t]+Additional Release Notes(?:[ \t]+#+)?[ \t]*$') {
            if ($start -ge 0) {
                throw [AvmConfigurationException]::new(
                    'The pull request has more than one Additional Release Notes heading.')
            }
            $start = $block.Span.End + 1
        }
        elseif ($start -ge 0) {
            $end = [Math]::Min($end, $block.Span.Start)
        }
    }
    if ($start -lt 0) { return '' }
    return [regex]::Replace(
        $Body.Substring($start, $end - $start), '<!--[\s\S]*?(?:-->|$)', '',
        [Text.RegularExpressions.RegexOptions]::None,
        [TimeSpan]::FromSeconds(1)).Trim()
}

function Get-AvmTerraformReleasePullRequest {
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $TargetCommit,
        [AllowEmptyString()] [string] $BaseCommit = ''
    )

    $range = if ($BaseCommit) { "$BaseCommit..$TargetCommit" } else { $TargetCommit }
    # Keep import merges in the walk even when the baseline is on the merged branch.
    $history = Invoke-AvmReleaseGit -Root $Root -Arguments @(
        'log', '--first-parent', '--sparse', '--no-renames',
        '--diff-filter=ACDMRTUXB', '--format=%H', $range, '--', $ModulePath
    )
    $commits = @($history.StdOut -split '\r?\n' | Where-Object { $_ -ne '' })
    $requests = [Collections.Generic.SortedDictionary[long, object]]::new()
    foreach ($commit in $commits) {
        if (Test-AvmTerraformReleaseCommitMetadataOnly `
                -Root $Root -ModulePath $ModulePath -Commit $commit) {
            continue
        }
        $associated = @(Invoke-AvmGitHubApiCollection `
                -Endpoint "repos/Azure/avm/commits/$commit/pulls")
        $matched = @($associated | Where-Object {
                $_.merged_at -and $_.merge_commit_sha -ceq $commit
            })
        if ($matched.Count -ne 1) {
            throw [AvmConfigurationException]::new(
                "Module change commit $commit must resolve to exactly one merged pull request.")
        }
        $pull = $matched[0]
        $number = [long]$pull.number
        if ($requests.ContainsKey($number)) { continue }
        $bump = Assert-AvmTerraformReleasePullRequest -PullRequest $pull
        $additionalNote = Read-AvmTerraformReleaseAdditionalNote `
            -Body ([string]$pull.body)
        $requests.Add($number, [pscustomobject]@{
                Number         = $number
                Title          = [string]$pull.title
                Bump           = $bump
                MergeCommit    = $commit
                MergedAt       = [datetimeoffset]$pull.merged_at
                AdditionalNote = $additionalNote
            })
    }
    return @($requests.Values)
}

function Test-AvmTerraformReleaseCommitMetadataOnly {
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $Commit
    )

    $parent = Invoke-AvmReleaseGit -Root $Root `
        -Arguments @('rev-parse', "${Commit}^") -AllowFailure
    if ($parent.ExitCode -ne 0) { return $false }
    $base = $parent.StdOut.Trim()
    $files = Invoke-AvmReleaseGit -Root $Root -Arguments @(
        'diff', '--no-renames', '--name-only', '-z', $base, $Commit, '--', $ModulePath
    )
    $changed = @($files.StdOut -split "`0" | Where-Object { $_ })
    # Depends on avm.tf.monorepo-metadata-files-must-be-in-scopes rejecting stray metadata before merge.
    return @(Test-AvmMetadataOnlyModuleChangesInternal -Root $Root `
            -BaseCommit $base -HeadCommit $Commit -ChangedFiles $changed `
            -ModulePaths @($ModulePath) -Ecosystem terraform `
            -SkipScopeValidation) -contains $ModulePath
}

function Get-AvmTerraformReleaseBump {
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $PullRequest)

    $rank = @{ patch = 1; minor = 2; major = 3 }
    $highest = @($PullRequest | Sort-Object {
            $rank[$_.Bump]
        } -Descending | Select-Object -First 1)
    if ($highest.Count -eq 0) { return '' }
    return [string]$highest[0].Bump
}

function Get-AvmTerraformNextVersion {
    param(
        [Parameter(Mandatory)] [version] $BaseVersion,
        [Parameter(Mandatory)] [string] $Bump
    )

    # shortcut: map major to minor until automated v1+ releases are re-enabled.
    if ($Bump -cin @('major', 'minor')) {
        return [version]::new(
            $BaseVersion.Major, $BaseVersion.Minor + 1, 0)
    }
    if ($Bump -ceq 'patch') {
        return [version]::new(
            $BaseVersion.Major, $BaseVersion.Minor, $BaseVersion.Build + 1)
    }
    throw [ArgumentException]::new(
        "Unsupported Terraform release bump '$Bump'.")
}

function Get-AvmTerraformReleaseNote {
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $PullRequest
    )

    $ordered = @($PullRequest | Sort-Object Number)
    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add('## Pull requests')
    foreach ($request in $ordered) {
        $lines.Add("- #$($request.Number) $($request.Title) [$($request.Bump)]")
    }
    $breaking = @($ordered | Where-Object {
            $_.Bump -ceq 'major' -or $_.Title -cmatch '^[-a-z]+(?:\([^)]+\))?!:' -or
            $_.AdditionalNote -match '(?m)^[ \t]*(?:(?:#{1,6}[ \t]+)?breaking[ -]changes?(?:[ \t]*:|[ \t]*(?:[ \t]#+[ \t]*)?\r?$)|\*\*breaking[ -]changes?(?:[ \t]*:\*\*|\*\*[ \t]*:))'
        })
    if ($breaking.Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Breaking changes')
        foreach ($request in $breaking) {
            $lines.Add("- #$($request.Number) $($request.Title)")
        }
    }
    $additional = @($ordered | Where-Object {
            -not [string]::IsNullOrWhiteSpace([string]$_.AdditionalNote)
        })
    if ($additional.Count -gt 0) {
        $lines.Add('')
        $lines.Add('## Additional release notes')
        foreach ($note in $additional) {
            $lines.Add('')
            $lines.Add("### #$($note.Number) $($note.Title)")
            $lines.Add($note.AdditionalNote)
        }
    }
    return ($lines -join "`n").Trim()
}

function Get-AvmTerraformReleaseProposalId {
    param([Parameter(Mandatory)] [object] $Plan)

    $identity = [ordered]@{
        moduleId     = $Plan.ModuleId
        modulePath   = $Plan.ModulePath
        repository   = $Plan.Repository
        tag          = $Plan.Tag
        bump         = $Plan.Bump
        pullRequests = @($Plan.PullRequests | Sort-Object)
        notes        = $Plan.Notes
        taggerName   = $Plan.TaggerName
        taggerEmail  = $Plan.TaggerEmail
        targetCommit = $Plan.TargetCommit
    }
    $bytes = [Text.Encoding]::UTF8.GetBytes((
            ConvertTo-Json -InputObject $identity -Compress))
    return [Convert]::ToHexString(
        [Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
}

function Get-AvmTerraformReleasePlanInternal {
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $TargetCommit,
        [AllowEmptyString()] [string] $ModulePath = '',
        [string] $ExpectedTag
    )

    Assert-AvmTerraformReleaseContext -Root $Root -TargetCommit $TargetCommit
    $resolvedRoot = (Resolve-Path -LiteralPath $Root).ProviderPath
    $entries = @(Get-AvmTerraformMonorepoIndex -RepositoryRoot $resolvedRoot)
    if ($ModulePath) {
        $entries = @($entries | Where-Object { $_.ModulePath -ceq $ModulePath })
        if ($entries.Count -ne 1) {
            throw [ArgumentException]::new(
                "Terraform release module '$ModulePath' does not match metadata.")
        }
    }
    $plan = [Collections.Generic.List[object]]::new()
    foreach ($entry in $entries) {
        $tags = Get-AvmReleaseRemoteTags -Root $resolvedRoot `
            -Pattern "$($entry.ModulePath)/*" -IncludeObjectId
        try {
            $state = Get-AvmTerraformReleaseTagState -Root $resolvedRoot `
                -ModulePath $entry.ModulePath -TargetCommit $TargetCommit -Tags $tags -ExpectedTag $ExpectedTag
        }
        catch [AvmConfigurationException] {
            if ($ModulePath) { throw }
            Write-Warning "Skipping Terraform release for '$($entry.ModulePath)': $($_.Exception.Message)"
            continue
        }
        if ($state.ReusedTag -and $state.ReusedTag -cne $ExpectedTag) { continue }
        if (-not (Test-AvmTerraformReleaseTreeChanged `
                    -Root $resolvedRoot -ModulePath $entry.ModulePath `
                    -BaseCommit $state.BaseCommit -TargetCommit $TargetCommit)) {
            continue
        }
        $version = $state.HighestVersion
        if ($version.Major -lt 1) {
            $pullRequests = @(Get-AvmTerraformReleasePullRequest `
                    -Root $resolvedRoot -ModulePath $entry.ModulePath `
                    -TargetCommit $TargetCommit -BaseCommit $state.BaseCommit)
            if ($pullRequests.Count -eq 0) { continue }
            $bump = Get-AvmTerraformReleaseBump -PullRequest $pullRequests
            $version = Get-AvmTerraformNextVersion `
                -BaseVersion $state.BaseVersion -Bump $bump
        }
        $tag = "$($entry.ModulePath)/$version"
        if ($version.Major -ge 1) {
            $message = "Terraform release '$tag' is blocked: automated releases are limited to 0.x. The v1+ tag ruleset reserves creation for engineering owners."
            if ($ModulePath) {
                throw [InvalidOperationException]::new($message)
            }
            Write-Warning $message
            continue
        }
        if ($state.ReusedTag -and $state.ReusedTag -cne $tag) {
            throw [InvalidOperationException]::new(
                "Existing release tag '$($state.ReusedTag)' does not match the derived proposal '$tag'.")
        }
        $notes = Get-AvmTerraformReleaseNote -PullRequest $pullRequests
        $proposal = [pscustomobject]@{
            ModuleId          = $entry.ModuleId
            ModulePath        = $entry.ModulePath
            Repository        = $entry.Repository
            RegistryAddress   = $entry.RegistryAddress
            BaseVersion       = $state.BaseVersion.ToString()
            Version           = $version.ToString()
            Tag               = $tag
            Bump              = $bump
            PullRequests      = @($pullRequests.Number)
            PullRequestLabels = @($pullRequests | ForEach-Object {
                    [pscustomobject]@{ Number = $_.Number; Label = $_.Bump }
                })
            Notes             = $notes
            TargetCommit      = $TargetCommit
            Reused            = [bool]$state.ReusedTag
        }
        Add-AvmTerraformReleaseProvenance -Proposal $proposal
        $plan.Add($proposal)
    }
    return $plan.ToArray()
}

function Set-AvmTerraformReleaseTagsInternal {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $ExpectedTag,
        [Parameter(Mandatory)] [string] $ExpectedProposalId,
        [Parameter(Mandatory)] [string] $TargetCommit
    )

    $plan = @(
        Get-AvmTerraformReleasePlanInternal -Root $Root `
            -ModulePath $ModulePath -TargetCommit $TargetCommit -ExpectedTag $ExpectedTag
    )
    if ($plan.Count -ne 1 -or $plan[0].Tag -cne $ExpectedTag -or
        $plan[0].ProposalId -cne $ExpectedProposalId) {
        throw [InvalidOperationException]::new(
            'The approved Terraform release proposal changed. No tags were created.')
    }
    $proposal = [pscustomobject]@{
        Module      = $plan[0].ModulePath
        Tag         = $plan[0].Tag
        Commit      = $plan[0].TargetCommit
        Annotation  = $plan[0].Annotation
        TaggerName  = $plan[0].TaggerName
        TaggerEmail = $plan[0].TaggerEmail
        Reused      = $plan[0].Reused
        Created     = $false
    }
    $parameters = @{
        Root                 = $Root
        TargetCommit         = $TargetCommit
        Proposal             = @($proposal)
        RequiredRemoteBranch = 'refs/heads/main'
    }
    if ($WhatIfPreference) { $parameters.WhatIf = $true }
    if ($PSBoundParameters.ContainsKey('Confirm')) {
        $parameters.Confirm = [bool]$PSBoundParameters.Confirm
    }
    $result = @(Set-AvmReleaseTagProposalsInternal @parameters)[0]
    return [pscustomobject]@{
        ModuleId   = $plan[0].ModuleId
        ModulePath = $plan[0].ModulePath
        Tag        = $result.Tag
        Bump       = $plan[0].Bump
        ProposalId = $plan[0].ProposalId
        Notes      = $plan[0].Notes
        Annotation = $plan[0].Annotation
        Commit     = $TargetCommit
        Reused     = $result.Reused
        Created    = $result.Created
    }
}

function Add-AvmTerraformReleaseProvenance {
    param([Parameter(Mandatory)] [pscustomobject] $Proposal)

    $Proposal | Add-Member -NotePropertyMembers @{
        TaggerName  = 'azure-verified-modules[bot]'
        TaggerEmail = '187664033+azure-verified-modules[bot]@users.noreply.github.com'
    }
    $Proposal | Add-Member -NotePropertyName ProposalId `
        -NotePropertyValue (Get-AvmTerraformReleaseProposalId -Plan $Proposal)
    $Proposal | Add-Member -NotePropertyName Annotation -NotePropertyValue (@(
            "AVM Terraform release $($Proposal.Tag)"
            "Bump: $($Proposal.Bump)"
            "Pull requests: $(($Proposal.PullRequests | ForEach-Object { "#$_" }) -join ', ')"
            "Proposal digest: $($Proposal.ProposalId)"
            ''
            $Proposal.Notes
        ) -join "`n")
}
