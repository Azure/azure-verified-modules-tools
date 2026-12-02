function Invoke-AvmTerraformReleaseGit {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string[]] $Arguments,
        [switch] $AllowFailure,
        [switch] $Remote
    )

    $git = (Get-Command -Name git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    if ($Remote) {
        if ([string]::IsNullOrWhiteSpace($env:GITHUB_TOKEN)) {
            throw [AvmGitHubException]::new(
                'A scoped GitHub token is required for Terraform release tag reads or writes.', 0)
        }
        $authorization = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("x-access-token:$env:GITHUB_TOKEN"))
        $environment = @{
            GIT_TERMINAL_PROMPT = '0'
            GIT_CONFIG_COUNT    = '1'
            GIT_CONFIG_KEY_0    = 'http.https://github.com/.extraheader'
            GIT_CONFIG_VALUE_0  = "AUTHORIZATION: basic $authorization"
        }
    }
    return Invoke-AvmProcess -FilePath $git -WorkingDirectory $Root -ArgumentList $Arguments `
        -IgnoreExitCode:$AllowFailure.IsPresent -EnvVars $(if ($Remote) { $environment } else { @{} })
}

function Assert-AvmTerraformReleaseContext {
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $TargetCommit,
        [Parameter(Mandatory)] [string] $BaseCommit
    )

    if ($TargetCommit -cnotmatch '^[0-9a-f]{40}$' -or
        $BaseCommit -cnotmatch '^[0-9a-f]{40}$') {
        throw [ArgumentException]::new('Terraform release commits must be full lowercase SHA-1 identifiers.')
    }
    $resolvedRoot = (Resolve-Path -LiteralPath $Root -ErrorAction Stop).ProviderPath
    $head = Invoke-AvmTerraformReleaseGit -Root $resolvedRoot -Arguments @('rev-parse', 'HEAD')
    if ($head.StdOut.Trim() -cne $TargetCommit) {
        throw [InvalidOperationException]::new('The release checkout must be at the selected target commit.')
    }
    $origin = Invoke-AvmTerraformReleaseGit -Root $resolvedRoot -Arguments @('config', '--get', 'remote.origin.url')
    if ($origin.StdOut.Trim() -cnotmatch '^(?:https://github\.com/|git@github\.com:)Azure/avm(?:\.git)?$') {
        throw [InvalidOperationException]::new('Terraform monorepo releases are restricted to Azure/avm.')
    }
    $ancestor = Invoke-AvmTerraformReleaseGit -Root $resolvedRoot `
        -Arguments @('merge-base', '--is-ancestor', $BaseCommit, $TargetCommit) -AllowFailure
    if ($ancestor.ExitCode -ne 0) {
        throw [InvalidOperationException]::new('The release base must be an ancestor of the target commit.')
    }
}

function Get-AvmTerraformReleaseChangelog {
    param([Parameter(Mandatory)] [string] $Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw [ArgumentException]::new("Release module '$Path' requires an exact-case CHANGELOG.md.")
    }
    $lines = [System.IO.File]::ReadAllLines(
        $Path, [System.Text.UTF8Encoding]::new($false, $true))
    $firstHeading = $null
    $heading = $null
    $version = $null
    $codeFence = $false
    for ($index = 0; $index -lt $lines.Count; $index++) {
        $line = $lines[$index]
        if ($line -match '^\s*```') { $codeFence = -not $codeFence }
        if ($codeFence -or $line -notmatch '^##(?:\s+)(?<heading>.+)$') { continue }
        $firstHeading = $index
        $match = [regex]::Match($line, '^##\s+\[(?<version>v(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*))\]\s*$')
        if (-not $match.Success) {
            throw [ArgumentException]::new("The top release heading in '$Path' must use ## [vX.Y.Z].")
        }
        $heading = $match.Value
        $version = $match.Groups['version'].Value
        break
    }
    if ($null -eq $firstHeading) {
        throw [ArgumentException]::new("Release module '$Path' has no top-level version heading.")
    }
    $nextHeading = $lines.Count
    for ($index = $firstHeading + 1; $index -lt $lines.Count; $index++) {
        if ($lines[$index] -match '^##\s+') { $nextHeading = $index; break }
    }
    $noteLines = if ($nextHeading -gt ($firstHeading + 1)) {
        $lines[($firstHeading + 1)..($nextHeading - 1)]
    }
    else {
        @()
    }
    $notes = (($noteLines | Where-Object {
                -not [string]::IsNullOrWhiteSpace($_)
            }) -join "`n").Trim()
    if ([string]::IsNullOrWhiteSpace($notes)) {
        throw [ArgumentException]::new("Release module '$Path' version '$version' has no notes.")
    }
    [pscustomobject]@{
        Heading         = $heading
        Version         = $version
        Notes           = $notes
        HeadingLine     = $firstHeading
        NextHeadingLine = $nextHeading
        Lines           = $lines
    }
}

function Get-AvmTerraformReleaseRemoteTag {
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $Tag
    )

    $result = Invoke-AvmTerraformReleaseGit -Root $Root `
        -Arguments @('ls-remote', '--tags', '--refs', 'origin', "refs/tags/$Tag") -Remote
    $lines = @($result.StdOut -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($lines.Count -gt 1) {
        throw [System.IO.InvalidDataException]::new("Remote returned ambiguous tag '$Tag'.")
    }
    if ($lines.Count -eq 0) { return $null }
    $parts = $lines[0] -split '\s+'
    if ($parts.Count -ne 2 -or $parts[0] -cnotmatch '^[0-9a-f]{40}$' -or $parts[1] -cne "refs/tags/$Tag") {
        throw [System.IO.InvalidDataException]::new("Remote returned invalid tag '$Tag'.")
    }
    return $parts[0]
}

function Read-AvmTerraformReleaseOnboardingIndex {
    param(
        [AllowEmptyCollection()][object[]] $OnboardingModule = @()
    )

    $moduleIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $paths = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $entries = [System.Collections.Generic.List[object]]::new()
    foreach ($record in $OnboardingModule) {
        if ($null -eq $record) {
            throw [AvmConfigurationException]::new('Terraform onboarding records cannot be null.')
        }
        $values = @{}
        foreach ($name in @('ModuleId', 'ModulePath', 'Repository', 'RegistryAddress')) {
            $propertyValue = if ($record -is [System.Collections.IDictionary]) {
                if ($record.Contains($name)) { $record[$name] } else { $null }
            }
            else {
                $property = $record.PSObject.Properties[$name]
                if ($null -ne $property) { $property.Value } else { $null }
            }
            if ($propertyValue -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$propertyValue)) {
                throw [AvmConfigurationException]::new(
                    "Terraform onboarding records require a non-empty '$name'.")
            }
            $values[$name] = [string]$propertyValue
        }
        $null = Assert-AvmTerraformMonorepoIdentity -ModuleId $values.ModuleId -ModulePath $values.ModulePath `
            -Repository $values.Repository -RegistryAddress $values.RegistryAddress `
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
    $result = Invoke-AvmTerraformReleaseGit -Root $Root `
        -Arguments @('show', "${BaseCommit}:$metadataPath") -AllowFailure
    if ($result.ExitCode -ne 0) {
        return $null
    }
    try {
        $metadata = ConvertFrom-AvmMetadataJson -Json $result.StdOut
        return ConvertTo-AvmTerraformMonorepoModule -Json $result.StdOut -Metadata $metadata `
            -MetadataPath "$BaseCommit`:$metadataPath" -ModulePath $Entry.ModulePath -RepositoryRoot $Root
    }
    catch [System.ArgumentException] {
        throw [AvmConfigurationException]::new(
            "$BaseCommit`:$metadataPath is not valid Terraform module metadata.", $_.Exception)
    }
}

function Get-AvmTerraformReleasePlanInternal {
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $TargetCommit,
        [Parameter(Mandatory)] [string] $BaseCommit,
        [AllowEmptyCollection()][object[]] $OnboardingModule = @()
    )

    Assert-AvmTerraformReleaseContext -Root $Root -TargetCommit $TargetCommit -BaseCommit $BaseCommit
    $resolvedRoot = (Resolve-Path -LiteralPath $Root).ProviderPath
    $changed = Invoke-AvmTerraformReleaseGit -Root $resolvedRoot `
        -Arguments @('diff', '--name-only', '-z', $BaseCommit, $TargetCommit)
    if ([string]::IsNullOrWhiteSpace($changed.StdOut)) {
        return @()
    }
    $changedPaths = [System.Collections.Generic.HashSet[string]]::new(
        [string[]]$changed.StdOut.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries),
        [StringComparer]::Ordinal)
    $entries = Get-AvmTerraformMonorepoIndex -RepositoryRoot $resolvedRoot
    $onboarding = Read-AvmTerraformReleaseOnboardingIndex -OnboardingModule $OnboardingModule
    $plan = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $entries) {
        $changelogPath = "$($entry.ModulePath)/CHANGELOG.md"
        if (-not $changedPaths.Contains($changelogPath)) { continue }
        $previousModule = Get-AvmTerraformReleaseBaseModule -Root $resolvedRoot `
            -BaseCommit $BaseCommit -Entry $entry
        $trustedOnboarding = @(
            $onboarding | Where-Object {
                $_.ModuleId -ceq $entry.ModuleId -or $_.ModulePath -ceq $entry.ModulePath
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
        $fullPath = Join-Path $resolvedRoot $changelogPath.Replace('/', [IO.Path]::DirectorySeparatorChar)
        $changelog = Get-AvmTerraformReleaseChangelog -Path $fullPath
        $tag = "$($entry.ModulePath)/$($changelog.Version)"
        $null = Invoke-AvmTerraformReleaseGit -Root $resolvedRoot `
            -Arguments @('check-ref-format', "refs/tags/$tag")
        $remoteCommit = Get-AvmTerraformReleaseRemoteTag -Root $resolvedRoot -Tag $tag
        if ($null -ne $remoteCommit) {
            if ($remoteCommit -cne $TargetCommit) {
                throw [InvalidOperationException]::new(
                    "Release tag '$tag' already exists at a different commit.")
            }
            continue
        }
        $previous = Invoke-AvmTerraformReleaseGit -Root $resolvedRoot `
            -Arguments @('show', "${BaseCommit}:$changelogPath") -AllowFailure
        if ($previous.ExitCode -eq 0) {
            $previousPath = [IO.Path]::GetTempFileName()
            try {
                [IO.File]::WriteAllText(
                    $previousPath, $previous.StdOut, [Text.UTF8Encoding]::new($false))
                $old = Get-AvmTerraformReleaseChangelog -Path $previousPath
                $oldSuffix = $old.Lines[$old.HeadingLine..($old.Lines.Count - 1)] -join "`n"
                $newSuffix = if ($changelog.NextHeadingLine -lt $changelog.Lines.Count) {
                    $changelog.Lines[$changelog.NextHeadingLine..($changelog.Lines.Count - 1)] -join "`n"
                }
                else {
                    ''
                }
                if ($newSuffix -cne $oldSuffix) {
                    throw [ArgumentException]::new(
                        "Release module '$($entry.ModulePath)' changed previously published changelog entries.")
                }
            }
            finally {
                Remove-Item -LiteralPath $previousPath -Force -ErrorAction SilentlyContinue `
                    -WhatIf:$false -Confirm:$false
            }
        }
        $plan.Add([pscustomobject]@{
                ModuleId        = $entry.ModuleId
                ModulePath      = $entry.ModulePath
                Repository      = $entry.Repository
                RegistryAddress = $entry.RegistryAddress
                Version         = $changelog.Version
                Tag             = $tag
                Notes           = $changelog.Notes
                TargetCommit    = $TargetCommit
            })
    }
    return $plan.ToArray()
}

function Set-AvmTerraformReleaseTagsInternal {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $ExpectedTag,
        [Parameter(Mandatory)] [string] $TargetCommit,
        [Parameter(Mandatory)] [string] $BaseCommit,
        [AllowEmptyCollection()][object[]] $OnboardingModule = @()
    )

    $plan = @(Get-AvmTerraformReleasePlanInternal -Root $Root `
            -TargetCommit $TargetCommit -BaseCommit $BaseCommit -OnboardingModule $OnboardingModule |
            Where-Object { $_.ModulePath -ceq $ModulePath })
    if ($plan.Count -eq 0 -and
        (Get-AvmTerraformReleaseRemoteTag -Root $Root -Tag $ExpectedTag) -ceq $TargetCommit) {
        return [pscustomobject]@{
            ModuleId = $null; ModulePath = $ModulePath
            Tag = $ExpectedTag; Commit = $TargetCommit; Reused = $true; Created = $false
        }
    }
    if ($plan.Count -ne 1 -or $plan[0].Tag -cne $ExpectedTag) {
        throw [InvalidOperationException]::new(
            'The planned Terraform release changed after selection. No tags were created.')
    }
    $proposal = $plan[0]
    if (-not $PSCmdlet.ShouldProcess("$($proposal.Tag) at $TargetCommit", 'Create and push Terraform release tag')) {
        return [pscustomobject]@{
            ModuleId = $proposal.ModuleId; ModulePath = $proposal.ModulePath
            Tag = $proposal.Tag; Commit = $TargetCommit; Reused = $false; Created = $false
        }
    }
    $git = (Get-Command -Name git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $local = Invoke-AvmTerraformReleaseGit -Root $Root `
        -Arguments @('rev-parse', '-q', '--verify', "refs/tags/$($proposal.Tag)^{}") -AllowFailure
    if ($local.ExitCode -eq 0 -and $local.StdOut.Trim() -cne $TargetCommit) {
        throw [InvalidOperationException]::new(
            "Local release tag '$($proposal.Tag)' points to a different commit.")
    }
    if ($local.ExitCode -ne 0) {
        $null = Invoke-AvmProcess -FilePath $git -WorkingDirectory $Root `
            -ArgumentList @('tag', $proposal.Tag, $TargetCommit)
    }
    $confirmed = $false
    try {
        $pushed = Invoke-AvmTerraformReleaseGit -Root $Root `
            -Arguments @('push', 'origin', "refs/tags/$($proposal.Tag):refs/tags/$($proposal.Tag)") `
            -AllowFailure -Remote
        $confirmed = $pushed.ExitCode -eq 0
    }
    catch [TimeoutException] {
        Write-AvmLog "Publishing $($proposal.Tag) timed out; checking remote state without retrying." -Level Warning
    }
    $remoteCommit = Get-AvmTerraformReleaseRemoteTag -Root $Root -Tag $proposal.Tag
    if ((-not $confirmed -and $remoteCommit -cne $TargetCommit) -or
        ($null -ne $remoteCommit -and $remoteCommit -cne $TargetCommit)) {
        throw [InvalidOperationException]::new(
            "Publishing '$($proposal.Tag)' failed without a matching remote tag; the push was not retried.")
    }
    return [pscustomobject]@{
        ModuleId = $proposal.ModuleId; ModulePath = $proposal.ModulePath
        Tag = $proposal.Tag; Commit = $TargetCommit; Reused = $false; Created = $true
    }
}
