function Get-AvmTerraformPublicationModulePath {
    param([string] $Selection)

    if ($Selection -cnotmatch '\A(?<path>tf/(?:res/[a-z0-9-]+|ptn|utl)/[a-z0-9-]+)(?:/(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2})?\z') {
        throw [ArgumentException]::new('Specify one canonical Terraform module path or annotated release tag.')
    }
    return $Matches.path
}

function Get-AvmTerraformPublicationIdentity {
    param([string] $Root, [string] $Commit, [string] $ModulePath, [switch] $AllowMissing)

    $path = "$ModulePath/metadata.json"
    $file = "${Commit}:$path"
    if ($AllowMissing) {
        $entries = @(Get-AvmTerraformPublicationTree -Root $Root -Tree $Commit -Path $path)
        if ($entries.Count -eq 0) { return }
    }
    $json = (Invoke-AvmReleaseGit -Root $Root -Arguments @('cat-file', 'blob', $file)).StdOut
    ConvertTo-AvmTerraformMonorepoModule -Json $json -Metadata (ConvertFrom-AvmMetadataJson -Json $json) `
        -MetadataPath $path -ModulePath $ModulePath -RepositoryRoot $Root
}

function Test-AvmTerraformPublicationAncestry {
    param([string] $Root, [string] $Ancestor, [string] $Commit)

    $result = Invoke-AvmReleaseGit -Root $Root -Arguments @('merge-base', '--is-ancestor', $Ancestor, $Commit) -AllowFailure
    if ($result.ExitCode -notin 0, 1) {
        throw [InvalidOperationException]::new("Could not verify Terraform publication ancestry: $($result.StdErr)")
    }
    return $result.ExitCode -eq 0
}

function Get-AvmTerraformPublicationSourceTag {
    param([string] $Root, [string] $Main, [pscustomobject] $Module, [string[]] $Published)

    $tags = Get-AvmReleaseRemoteTags -Root $Root -Pattern "refs/tags/$($Module.ModulePath)/*" -IncludeObjectId
    $canonical = "\A$([regex]::Escape($Module.ModulePath))/(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}\z"
    $names = @($tags.Keys | Where-Object { $_ -cmatch $canonical })
    $commits = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($name in $names) { $null = $commits.Add($tags[$name].Commit) }
    foreach ($name in $names) {
        $record = $tags[$name]
        $onMain = $false
        $metadata = $null
        $notes = ''
        $ancestors = @()
        if ($record.ObjectId -cne $record.Commit) {
            $commitType = Invoke-AvmReleaseGit -Root $Root -Arguments @('cat-file', '-t', $record.Commit) -AllowFailure
            if ($commitType.ExitCode -eq 0 -and $commitType.StdOut.Trim() -ceq 'commit') {
                $onMain = Test-AvmTerraformPublicationAncestry -Root $Root -Ancestor $record.Commit -Commit $Main
            }
            if ($onMain) {
                Assert-AvmTerraformReleaseTagCandidate -Root $Root -Tag $name -Record $record
                $notes = ((Invoke-AvmReleaseGit -Root $Root -Arguments @('cat-file', 'tag', $record.ObjectId)).StdOut -split "`n`n", 2)[1]
                $version = $name.Substring($Module.ModulePath.Length + 1)
                if ($Published -cnotcontains "v$version" -and $Published -cnotcontains $version) {
                    $metadata = Get-AvmTerraformPublicationIdentity -Root $Root -Commit $record.Commit -ModulePath $Module.ModulePath -AllowMissing
                    $ancestors = @((Invoke-AvmReleaseGit -Root $Root -Arguments @('rev-list', $record.Commit)).StdOut -split '\r?\n' |
                            Where-Object { $commits.Contains($_) })
                }
            }
        }
        [pscustomobject]@{
            Ref = "refs/tags/$name"; ObjectId = $record.ObjectId; Commit = $record.Commit; IsOnMain = $onMain
            Notes = $notes; ModuleId = if ($metadata) { $metadata.ModuleId }
            Repository = if ($metadata) { $metadata.Repository }; AncestorCommits = $ancestors
        }
    }
}

function Get-AvmTerraformPublicationDestinationState {
    param([string] $Root, [string] $Repository, [string] $DefaultBranch)

    $remote = "https://github.com/$Repository.git"
    $defaultRef = "refs/heads/$DefaultBranch"
    $snapshotRef = 'refs/avm-publisher/default'
    $null = Invoke-AvmReleaseGit -Root $Root -Arguments @('init', '--quiet', '--template=')
    $null = Invoke-AvmReleaseGit -Root $Root -Arguments @('remote', 'add', 'origin', $remote)
    $null = Invoke-AvmReleaseGit -Root $Root -Arguments @('fetch', '--no-tags', '--no-recurse-submodules', '--filter=tree:0',
        'origin', "${defaultRef}:$snapshotRef") -Remote
    $tip = (Invoke-AvmReleaseGit -Root $Root -Arguments @('rev-parse', $snapshotRef)).StdOut.Trim()
    $lineage = (Invoke-AvmReleaseGit -Root $Root -Arguments @('rev-list', '--first-parent', $tip)).StdOut -split '\r?\n'
    $staging = (Invoke-AvmReleaseGit -Root $Root -Arguments @('ls-remote', '--refs', 'origin', 'refs/heads/avm-publisher/staging/*') -Remote).StdOut
    $pending = @(foreach ($line in $staging -split '\r?\n' | Where-Object { $_ }) {
            if ($line -cnotmatch '\A(?<commit>[0-9a-f]{40})\trefs/heads/avm-publisher/staging/(?<tag>v(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2})\z') {
                throw [AvmConfigurationException]::new('Invalid staging ref in Terraform publication destination.')
            }
            if ($lineage -cnotcontains $Matches.commit) { $Matches.tag }
        })
    if ($pending.Count -gt 1) { throw [AvmConfigurationException]::new('Multiple undelivered Terraform publications are staged.') }
    $legacy = @{}
    $legacyRefs = Get-AvmReleaseRemoteTags -Root $Root -Pattern 'refs/tags/*' -IncludeObjectId
    foreach ($name in $legacyRefs.Keys) {
        $entry = $legacyRefs[$name]
        $legacy[$name] = $entry.Commit
        if ($name -cmatch '\Av(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}\z' -and
            $entry.ObjectId -cne $entry.Commit -and $lineage -cnotcontains $entry.Commit -and $pending -cnotcontains $name) {
            $null = Invoke-AvmReleaseGit -Root $Root -Arguments @('fetch', '--no-tags', '--no-recurse-submodules', '--depth=1', 'origin',
                "refs/tags/$name") -Remote
            $subject = (Invoke-AvmReleaseGit -Root $Root -Arguments @('show', '-s', '--format=%s', $entry.Commit)).StdOut.Trim()
            if ($subject -ceq "Publish $name") {
                throw [AvmConfigurationException]::new("Publisher-owned tag '$name' is not staged or delivered.")
            }
        }
    }
    $published = @(for ($page = 1; ; $page++) {
            $releases = Invoke-AvmTerraformPublicationApi -Endpoint "repos/$Repository/releases?per_page=100&page=$page"
            if ($releases -isnot [array]) { throw [AvmConfigurationException]::new("Invalid GitHub Release list for '$Repository'.") }
            foreach ($release in $releases) {
                if ($release['draft'] -eq $false -and $release['tag_name'] -cnotin $pending) { $release['tag_name'] }
            }
            if ($releases.Count -lt 100) { break }
        })
    return [pscustomobject]@{ Parent = $tip; LegacyTags = $legacy; Published = $published; Pending = $pending }
}
