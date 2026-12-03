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

function Read-AvmTerraformReleaseOnboardingIndex {
    param([AllowEmptyCollection()][object[]] $OnboardingModule = @())

    $moduleIds = [System.Collections.Generic.HashSet[string]]::new(
        [StringComparer]::Ordinal)
    $paths = [System.Collections.Generic.HashSet[string]]::new(
        [StringComparer]::Ordinal)
    $entries = [System.Collections.Generic.List[object]]::new()
    foreach ($record in $OnboardingModule) {
        if ($null -eq $record) {
            throw [AvmConfigurationException]::new(
                'Terraform onboarding records cannot be null.')
        }
        $values = @{}
        foreach ($name in @(
                'Mode', 'ModuleId', 'ModulePath', 'Repository', 'RegistryAddress',
                'Environment', 'ReleaseEnvironment'
            )) {
            $propertyValue = if ($record -is [System.Collections.IDictionary]) {
                if ($record.Contains($name)) { $record[$name] } else { $null }
            }
            else {
                $property = $record.PSObject.Properties[$name]
                if ($null -ne $property) { $property.Value } else { $null }
            }
            if ($propertyValue -isnot [string] -or
                [string]::IsNullOrWhiteSpace([string]$propertyValue)) {
                throw [AvmConfigurationException]::new(
                    "Terraform onboarding records require a non-empty '$name'.")
            }
            $values[$name] = [string]$propertyValue
        }
        if ($values.Mode -cnotin @('legacy', 'frozen', 'publishing-only')) {
            throw [AvmConfigurationException]::new(
                "Terraform onboarding record '$($values.ModuleId)' has invalid mode '$($values.Mode)'.")
        }
        if ($values.Environment -cne "tf-$($values.ModuleId)" -or
            $values.ReleaseEnvironment -cne "$($values.Environment)-release") {
            throw [AvmConfigurationException]::new(
                "Terraform onboarding record '$($values.ModuleId)' has invalid protected environment names.")
        }
        $null = Assert-AvmTerraformMonorepoIdentity `
            -ModuleId $values.ModuleId `
            -ModulePath $values.ModulePath `
            -Repository $values.Repository `
            -RegistryAddress $values.RegistryAddress `
            -MetadataPath 'trusted Terraform onboarding record'
        if (-not $moduleIds.Add($values.ModuleId)) {
            throw [AvmConfigurationException]::new(
                "Terraform onboarding records contain duplicate module ID '$($values.ModuleId)'.")
        }
        if (-not $paths.Add($values.ModulePath)) {
            throw [AvmConfigurationException]::new(
                "Terraform onboarding records contain duplicate module path '$($values.ModulePath)'.")
        }
        $entries.Add([pscustomobject]$values)
    }
    return $entries.ToArray()
}

function Get-AvmTerraformReleaseTagState {
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $TargetCommit,
        [Parameter(Mandatory)] [Collections.IDictionary] $Tags
    )

    $pattern = "^$([regex]::Escape($ModulePath))/\d+\.\d+\.\d+$"
    $ordered = @($Tags.Keys | Where-Object { $_ -cmatch $pattern } |
            Sort-Object {
                [version]($_.Substring($_.LastIndexOf('/') + 1))
            } -Descending)
    $reusedTag = if ($ordered.Count -gt 0 -and
        $Tags[$ordered[0]] -ceq $TargetCommit) {
        $ordered[0]
    }
    else { $null }
    $baselineTag = @($ordered | Where-Object { $_ -cne $reusedTag } |
            Select-Object -First 1)
    $baseCommit = if ($baselineTag.Count -eq 0) { '' } else {
        [string]$Tags[$baselineTag[0]]
    }
    $baseVersion = if ($baselineTag.Count -eq 0) {
        [version]'0.0.0'
    }
    else {
        [version]$baselineTag[0].Substring($ModulePath.Length + 1)
    }
    if ($baseCommit) {
        $available = Invoke-AvmReleaseGit -Root $Root `
            -Arguments @('cat-file', '-e', "${baseCommit}^{commit}") -AllowFailure
        if ($available.ExitCode -ne 0) {
            $null = Invoke-AvmReleaseGit -Root $Root `
                -Arguments @('fetch', '--no-tags', 'origin', $baseCommit) -Remote
        }
        $ancestor = Invoke-AvmReleaseGit -Root $Root `
            -Arguments @('merge-base', '--is-ancestor', $baseCommit, $TargetCommit) `
            -AllowFailure
        if ($ancestor.ExitCode -ne 0) {
            throw [InvalidOperationException]::new(
                "The latest release tag for $ModulePath is not an ancestor of the release target.")
        }
    }
    return [pscustomobject]@{
        BaseCommit  = $baseCommit
        BaseTag     = if ($baselineTag.Count -eq 0) { '' } else { $baselineTag[0] }
        BaseVersion = $baseVersion
        ReusedTag   = $reusedTag
    }
}

function Assert-AvmTerraformReleasePullRequest {
    param([Parameter(Mandatory)] [object] $PullRequest)

    $number = [long]$PullRequest.number
    $title = [string]$PullRequest.title
    if ([string]::IsNullOrWhiteSpace($title) -or $title -cnotmatch
        '^(?:build|chore|ci|docs|feat|fix|perf|refactor|revert|style|test)(?:\([^)]+\))?!?: \S.*$') {
        throw [AvmConfigurationException]::new(
            "Pull request #$number must have a conventional-commit title.")
    }
    $labels = @($PullRequest.labels | ForEach-Object { [string]$_.name })
    $bumpLabels = @($labels | Where-Object {
            $_ -cin @('major', 'minor', 'patch', 'no-release')
        })
    if ($bumpLabels.Count -ne 1) {
        throw [AvmConfigurationException]::new(
            "Pull request #$number must have exactly one major, minor, patch, or no-release label.")
    }
    if ($bumpLabels[0] -ceq 'no-release') {
        throw [AvmConfigurationException]::new(
            "Pull request #$number touches a release module and cannot use no-release.")
    }
    return $bumpLabels[0]
}

function Get-AvmTerraformReleasePullRequest {
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $TargetCommit,
        [AllowEmptyString()] [string] $BaseCommit = ''
    )

    $range = if ($BaseCommit) { "$BaseCommit..$TargetCommit" } else { $TargetCommit }
    $history = Invoke-AvmReleaseGit -Root $Root `
        -Arguments @('log', '--format=%H', $range, '--', $ModulePath)
    $commits = @($history.StdOut -split '\r?\n' | Where-Object { $_ -ne '' })
    $requests = [Collections.Generic.SortedDictionary[long, object]]::new()
    foreach ($commit in $commits) {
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
        $files = @(Invoke-AvmGitHubApiCollection `
                -Endpoint "repos/Azure/avm/pulls/$number/files")
        $releaseNotes = [Collections.Generic.List[object]]::new()
        $prefix = "$ModulePath/.release-notes/"
        foreach ($file in @($files | Where-Object {
                    $_.status -ceq 'added' -and
                    ([string]$_.filename).StartsWith(
                        $prefix, [StringComparison]::Ordinal)
                } | Sort-Object filename)) {
            $name = ([string]$file.filename).Substring($prefix.Length)
            $timestamp = [datetime]::MinValue
            if ($name -cnotmatch '^(?<stamp>\d{14})\.md$' -or
                -not [datetime]::TryParseExact(
                    $Matches.stamp,
                    'ddMMyyyyHHmmss',
                    [Globalization.CultureInfo]::InvariantCulture,
                    [Globalization.DateTimeStyles]::None,
                    [ref]$timestamp)) {
                throw [AvmConfigurationException]::new(
                    "Pull request #$number adds invalid release note '$($file.filename)'.")
            }
            $content = Invoke-AvmReleaseGit -Root $Root `
                -Arguments @('show', "${commit}:$($file.filename)")
            if ([string]::IsNullOrWhiteSpace($content.StdOut)) {
                throw [AvmConfigurationException]::new(
                    "Pull request #$number adds empty release note '$($file.filename)'.")
            }
            $releaseNotes.Add([pscustomobject]@{
                    Path    = [string]$file.filename
                    Content = $content.StdOut.Trim()
                })
        }
        $requests.Add($number, [pscustomobject]@{
                Number          = $number
                Title           = [string]$pull.title
                Bump            = $bump
                MergeCommit     = $commit
                MergedAt        = [datetimeoffset]$pull.merged_at
                AdditionalNotes = @($releaseNotes)
            })
    }
    return @($requests.Values)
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

    if ($Bump -ceq 'major') {
        if ($BaseVersion.Major -eq 0) {
            return [version]::new(0, $BaseVersion.Minor + 1, 0)
        }
        return [version]::new($BaseVersion.Major + 1, 0, 0)
    }
    if ($Bump -ceq 'minor') {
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

    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add('## Pull requests')
    foreach ($request in @($PullRequest | Sort-Object Number)) {
        $lines.Add("- #$($request.Number) $($request.Title) [$($request.Bump)]")
    }
    $additional = @($PullRequest | ForEach-Object {
            $_.AdditionalNotes
        } | Where-Object { $_ -and -not [string]::IsNullOrWhiteSpace($_.Content) })
    if ($additional.Count -gt 0) {
        $lines.Add('')
        $lines.Add('## Additional release notes')
        foreach ($note in @($additional | Sort-Object Path)) {
            $lines.Add('')
            $lines.Add($note.Content)
        }
    }
    return ($lines -join "`n").Trim()
}

function Get-AvmTerraformReleaseProposalId {
    param([Parameter(Mandatory)] [object] $Plan)

    $identity = [ordered]@{
        moduleId     = $Plan.ModuleId
        modulePath   = $Plan.ModulePath
        tag          = $Plan.Tag
        bump         = $Plan.Bump
        pullRequests = @($Plan.PullRequests | Sort-Object)
        notes        = $Plan.Notes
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
        [AllowEmptyCollection()][object[]] $OnboardingModule = @()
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
    $onboarding = @(Read-AvmTerraformReleaseOnboardingIndex `
            -OnboardingModule $OnboardingModule)
    $plan = [Collections.Generic.List[object]]::new()
    foreach ($entry in $entries) {
        $tags = Get-AvmReleaseRemoteTags -Root $resolvedRoot `
            -Pattern "$($entry.ModulePath)/*"
        $state = Get-AvmTerraformReleaseTagState -Root $resolvedRoot `
            -ModulePath $entry.ModulePath -TargetCommit $TargetCommit -Tags $tags
        $pullRequests = @(Get-AvmTerraformReleasePullRequest `
                -Root $resolvedRoot -ModulePath $entry.ModulePath `
                -TargetCommit $TargetCommit -BaseCommit $state.BaseCommit)
        if ($pullRequests.Count -eq 0) { continue }
        $trustedPublishing = @(
            $onboarding | Where-Object {
                $_.Mode -ceq 'publishing-only' -and
                $_.ModuleId -ceq $entry.ModuleId -and
                $_.ModulePath -ceq $entry.ModulePath -and
                $_.Repository -ceq $entry.Repository -and
                $_.RegistryAddress -ceq $entry.RegistryAddress
            }
        )
        if ($trustedPublishing.Count -ne 1) {
            throw [AvmConfigurationException]::new(
                "Terraform release '$($entry.ModulePath)' requires exactly one trusted publishing-only configuration match.")
        }
        $bump = Get-AvmTerraformReleaseBump -PullRequest $pullRequests
        $version = Get-AvmTerraformNextVersion `
            -BaseVersion $state.BaseVersion -Bump $bump
        $tag = "$($entry.ModulePath)/$version"
        if ($state.ReusedTag -and $state.ReusedTag -cne $tag) {
            throw [InvalidOperationException]::new(
                "Existing release tag '$($state.ReusedTag)' does not match the derived proposal '$tag'.")
        }
        $notes = Get-AvmTerraformReleaseNote -PullRequest $pullRequests
        $proposal = [pscustomobject]@{
            ModuleId           = $entry.ModuleId
            ModulePath         = $entry.ModulePath
            Repository         = $entry.Repository
            RegistryAddress    = $entry.RegistryAddress
            Environment        = $trustedPublishing[0].Environment
            ReleaseEnvironment = $trustedPublishing[0].ReleaseEnvironment
            Version            = $version.ToString()
            Tag                = $tag
            Bump               = $bump
            PullRequests       = @($pullRequests.Number)
            Notes              = $notes
            Annotation         = @(
                "AVM Terraform release $tag"
                "Bump: $bump"
                "Pull requests: $((@($pullRequests.Number) | ForEach-Object { "#$_" }) -join ', ')"
                ''
                $notes
            ) -join "`n"
            TargetCommit       = $TargetCommit
            Reused             = [bool]$state.ReusedTag
        }
        $proposal | Add-Member -NotePropertyName ProposalId `
            -NotePropertyValue (Get-AvmTerraformReleaseProposalId -Plan $proposal)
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
        [Parameter(Mandatory)] [string] $TargetCommit,
        [AllowEmptyCollection()][object[]] $OnboardingModule = @()
    )

    $plan = @(
        Get-AvmTerraformReleasePlanInternal -Root $Root `
            -ModulePath $ModulePath -TargetCommit $TargetCommit `
            -OnboardingModule $OnboardingModule
    )
    if ($plan.Count -ne 1 -or $plan[0].Tag -cne $ExpectedTag -or
        $plan[0].ProposalId -cne $ExpectedProposalId) {
        throw [InvalidOperationException]::new(
            'The approved Terraform release proposal changed. No tags were created.')
    }
    $proposal = [pscustomobject]@{
        Module     = $plan[0].ModulePath
        Tag        = $plan[0].Tag
        Commit     = $plan[0].TargetCommit
        Annotation = $plan[0].Annotation
        Reused     = $plan[0].Reused
        Created    = $false
    }
    $parameters = @{
        Root         = $Root
        TargetCommit = $TargetCommit
        Proposal     = @($proposal)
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
