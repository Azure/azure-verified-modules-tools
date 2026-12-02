function Assert-AvmTerraformReleaseContext {
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $TargetCommit,
        [Parameter(Mandatory)] [string] $BaseCommit
    )

    if ($TargetCommit -cnotmatch '^[0-9a-f]{40}$' -or
        $BaseCommit -cnotmatch '^[0-9a-f]{40}$') {
        throw [ArgumentException]::new(
            'Terraform release commits must be full lowercase SHA-1 identifiers.')
    }
    $resolvedRoot = (Resolve-Path -LiteralPath $Root -ErrorAction Stop).ProviderPath
    $head = Invoke-AvmBicepWorkflowGit -Root $resolvedRoot `
        -Arguments @('rev-parse', 'HEAD')
    if ($head.StdOut.Trim() -cne $TargetCommit) {
        throw [InvalidOperationException]::new(
            'The release checkout must be at the selected target commit.')
    }
    $origin = Invoke-AvmBicepWorkflowGit -Root $resolvedRoot `
        -Arguments @('config', '--get', 'remote.origin.url')
    if ($origin.StdOut.Trim() -cnotmatch
        '^(?:https://github\.com/|git@github\.com:)Azure/avm(?:\.git)?$') {
        throw [InvalidOperationException]::new(
            'Terraform monorepo releases are restricted to Azure/avm.')
    }
    $ancestor = Invoke-AvmBicepWorkflowGit -Root $resolvedRoot `
        -Arguments @('merge-base', '--is-ancestor', $BaseCommit, $TargetCommit) `
        -AllowFailure
    if ($ancestor.ExitCode -ne 0) {
        throw [InvalidOperationException]::new(
            'The release base must be an ancestor of the target commit.')
    }
}

function Read-AvmTerraformReleaseOnboardingIndex {
    param(
        [AllowEmptyCollection()][object[]] $OnboardingModule = @()
    )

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
                'ModuleId', 'ModulePath', 'Repository', 'RegistryAddress'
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

function Get-AvmTerraformReleaseBaseModule {
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $BaseCommit,
        [Parameter(Mandatory)] [pscustomobject] $Entry
    )

    $metadataPath = "$($Entry.ModulePath)/metadata.json"
    $result = Invoke-AvmBicepWorkflowGit -Root $Root `
        -Arguments @('show', "${BaseCommit}:$metadataPath") -AllowFailure
    if ($result.ExitCode -ne 0) {
        return $null
    }
    try {
        $metadata = ConvertFrom-AvmMetadataJson -Json $result.StdOut
        return ConvertTo-AvmTerraformMonorepoModule `
            -Json $result.StdOut `
            -Metadata $metadata `
            -MetadataPath "$BaseCommit`:$metadataPath" `
            -ModulePath $Entry.ModulePath `
            -RepositoryRoot $Root
    }
    catch [System.ArgumentException] {
        throw [AvmConfigurationException]::new(
            "$BaseCommit`:$metadataPath is not valid Terraform module metadata.",
            $_.Exception)
    }
}

function Test-AvmTerraformReleasePublishableChange {
    param(
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $ChangedPath
    )

    $prefix = "$ModulePath/"
    return @(
        $ChangedPath | Where-Object {
            $_.StartsWith($prefix, [StringComparison]::Ordinal) -and
            ($_ -cmatch '\.tf(?:\.json)?$' -or $_.EndsWith('/version.json', [StringComparison]::Ordinal))
        }
    ).Count -gt 0
}

function Get-AvmTerraformReleaseTagBase {
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $TargetCommit,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Tags
    )

    $pattern = "^$([regex]::Escape($ModulePath))/\d+\.\d+\.\d+$"
    $latest = @(
        $Tags.Keys |
            Where-Object { $_ -cmatch $pattern } |
            Sort-Object {
                [version]($_.Substring($_.LastIndexOf('/') + 1))
            } -Descending |
            Select-Object -First 1
    )
    if ($latest.Count -eq 0) {
        return ''
    }
    $base = [string]$Tags[$latest[0]]
    $available = Invoke-AvmBicepWorkflowGit -Root $Root `
        -Arguments @('cat-file', '-e', "${base}^{commit}") -AllowFailure
    if ($available.ExitCode -ne 0) {
        $null = Invoke-AvmBicepWorkflowGit -Root $Root `
            -Arguments @('fetch', '--no-tags', 'origin', $base) -Remote
    }
    $ancestor = Invoke-AvmBicepWorkflowGit -Root $Root `
        -Arguments @('merge-base', '--is-ancestor', $base, $TargetCommit) `
        -AllowFailure
    if ($ancestor.ExitCode -ne 0) {
        throw [InvalidOperationException]::new(
            "The latest release tag for $ModulePath is not an ancestor of the release target.")
    }
    $null = Invoke-AvmBicepWorkflowGit -Root $Root `
        -Arguments @('cat-file', '-e', "${base}:$ModulePath/version.json")
    return $base
}

function Get-AvmTerraformReleaseNote {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAlignAssignmentStatement', '',
        Justification = 'The scope fields match the shared Bicep version-input contract.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $Version
    )

    $moduleRoot = Resolve-AvmBicepWorkflowPath -Root $Root `
        -RelativePath $ModulePath
    $data = Get-AvmBicepVersionInput -Scope @{
        Path = $moduleRoot
        ModuleRelativePath = $ModulePath
    }
    $release = @(
        $data.Versions |
            Where-Object { $_.Version.ToString() -ceq $Version }
    )
    if ($release.Count -ne 1) {
        throw [InvalidDataException]::new(
            "Cannot read the changelog notes for $ModulePath $Version.")
    }
    $sections = @(
        $release[0].Sections | ForEach-Object {
            @("### $($_.Name)") + @($_.Content)
        }
    )
    return (@($sections | Where-Object { $_ -ne $null }) -join "`n").Trim()
}

function Get-AvmTerraformReleasePlanInternal {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAlignAssignmentStatement', '',
        Justification = 'Proposal fields preserve the established release workflow contract.')]
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $TargetCommit,
        [Parameter(Mandatory)] [string] $BaseCommit,
        [AllowEmptyCollection()][object[]] $OnboardingModule = @()
    )

    Assert-AvmTerraformReleaseContext -Root $Root `
        -TargetCommit $TargetCommit -BaseCommit $BaseCommit
    $resolvedRoot = (Resolve-Path -LiteralPath $Root).ProviderPath
    $changed = Invoke-AvmBicepWorkflowGit -Root $resolvedRoot -Arguments @(
        'diff', '--no-renames', '--name-only', '-z',
        $BaseCommit, $TargetCommit, '--', 'tf'
    )
    if ([string]::IsNullOrWhiteSpace($changed.StdOut)) {
        return @()
    }
    $changedPaths = @(
        $changed.StdOut.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)
    )
    $entries = Get-AvmTerraformMonorepoIndex -RepositoryRoot $resolvedRoot
    $onboarding = Read-AvmTerraformReleaseOnboardingIndex `
        -OnboardingModule $OnboardingModule
    $plan = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $entries) {
        if (-not (Test-AvmTerraformReleasePublishableChange `
                    -ModulePath $entry.ModulePath -ChangedPath $changedPaths)) {
            continue
        }
        $previousModule = Get-AvmTerraformReleaseBaseModule `
            -Root $resolvedRoot -BaseCommit $BaseCommit -Entry $entry
        $trustedOnboarding = @(
            $onboarding | Where-Object {
                $_.ModuleId -ceq $entry.ModuleId -or
                $_.ModulePath -ceq $entry.ModulePath
            }
        )
        if ($null -ne $previousModule) {
            if ($previousModule.ModuleId -cne $entry.ModuleId -or
                $previousModule.ModulePath -cne $entry.ModulePath -or
                $previousModule.Repository -cne $entry.Repository -or
                $previousModule.RegistryAddress -cne $entry.RegistryAddress) {
                throw [AvmConfigurationException]::new(
                    "Terraform module '$($entry.ModulePath)' changed publishing identity between $BaseCommit and $TargetCommit.")
            }
        }
        elseif ($trustedOnboarding.Count -gt 1) {
            throw [AvmConfigurationException]::new(
                "Terraform onboarding records for '$($entry.ModulePath)' are ambiguous.")
        }
        elseif ($trustedOnboarding.Count -eq 1 -and (
                $trustedOnboarding[0].ModuleId -cne $entry.ModuleId -or
                $trustedOnboarding[0].ModulePath -cne $entry.ModulePath -or
                $trustedOnboarding[0].Repository -cne $entry.Repository -or
                $trustedOnboarding[0].RegistryAddress -cne $entry.RegistryAddress)) {
            throw [AvmConfigurationException]::new(
                "Trusted Terraform onboarding identity for '$($entry.ModulePath)' conflicts with current metadata.")
        }
        elseif ($trustedOnboarding.Count -eq 0) {
            Write-AvmLog (
                "release: treating {0} at {1} as an onboarding baseline, not release intent." -f
                $entry.ModuleId, $TargetCommit
            ) -Level Info | Out-Null
            continue
        }

        $tags = Get-AvmBicepWorkflowRemoteTags -Root $resolvedRoot `
            -Pattern "$($entry.ModulePath)/*"
        $tagBase = Get-AvmTerraformReleaseTagBase -Root $resolvedRoot `
            -ModulePath $entry.ModulePath -TargetCommit $TargetCommit -Tags $tags
        $proposalPlan = @([pscustomobject]@{
                ModulePath = $entry.ModulePath
                BaseCommit = $tagBase
            })
        $proposals = @(Get-AvmBicepWorkflowReleaseProposalsInternal `
                -Root $resolvedRoot -TargetCommit $TargetCommit `
                -Plan $proposalPlan -RemoteTags $tags)
        if ($proposals.Count -ne 1) {
            throw [InvalidOperationException]::new(
                "Terraform release planning for '$($entry.ModulePath)' did not produce exactly one proposal.")
        }
        $proposal = $proposals[0]
        $version = $proposal.Tag.Substring($entry.ModulePath.Length + 1)
        Assert-AvmBicepWorkflowReleaseChangelog -Root $resolvedRoot `
            -ModulePath $entry.ModulePath -Version $version
        $plan.Add([pscustomobject]@{
                ModuleId = $entry.ModuleId
                ModulePath = $entry.ModulePath
                Repository = $entry.Repository
                RegistryAddress = $entry.RegistryAddress
                Version = $version
                Tag = $proposal.Tag
                Notes = Get-AvmTerraformReleaseNote -Root $resolvedRoot `
                    -ModulePath $entry.ModulePath -Version $version
                TargetCommit = $TargetCommit
                Reused = $proposal.Reused
            })
    }
    return $plan.ToArray()
}

function Set-AvmTerraformReleaseTagsInternal {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAlignAssignmentStatement', '',
        Justification = 'Proposal fields preserve the established release workflow contract.')]
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $ExpectedTag,
        [Parameter(Mandatory)] [string] $TargetCommit,
        [Parameter(Mandatory)] [string] $BaseCommit,
        [AllowEmptyCollection()][object[]] $OnboardingModule = @()
    )

    $plan = @(
        Get-AvmTerraformReleasePlanInternal -Root $Root `
            -TargetCommit $TargetCommit -BaseCommit $BaseCommit `
            -OnboardingModule $OnboardingModule |
            Where-Object { $_.ModulePath -ceq $ModulePath }
    )
    if ($plan.Count -ne 1 -or $plan[0].Tag -cne $ExpectedTag) {
        throw [InvalidOperationException]::new(
            'The planned Terraform release changed after selection. No tags were created.')
    }
    $proposal = [pscustomobject]@{
        Module = $plan[0].ModulePath
        Tag = $plan[0].Tag
        Commit = $plan[0].TargetCommit
        Reused = $plan[0].Reused
        Created = $false
    }
    $result = @(
        Set-AvmReleaseTagProposalsInternal -Root $Root -TargetCommit $TargetCommit `
            -Proposal @($proposal) -WhatIf:$WhatIfPreference -Confirm:$false
    )[0]
    return [pscustomobject]@{
        ModuleId = $plan[0].ModuleId
        ModulePath = $plan[0].ModulePath
        Tag = $result.Tag
        Commit = $TargetCommit
        Reused = $result.Reused
        Created = $result.Created
    }
}
