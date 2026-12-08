function Test-AvmTerraformImportMapping {
    param([object] $Mapping, [string] $Version, [object] $SourceTag)

    if ($Mapping -isnot [Collections.IDictionary] -or -not $SourceTag) { return $false }
    $sha = '\A[0-9a-f]{40}\z'
    foreach ($field in @('SourceObjectId', 'SourceCommit', 'LegacyCommit')) {
        if ($Mapping[$field] -isnot [string] -or $Mapping[$field] -cnotmatch $sha) { return $false }
    }
    return ($Mapping['SourceObjectId'] -ceq $SourceTag.ObjectId -and
        $Mapping['SourceCommit'] -ceq $SourceTag.Commit -and
        $Mapping['SourceObjectId'] -cne $Mapping['SourceCommit'] -and
        $Mapping['LegacyRef'] -is [string] -and $Mapping['LegacyRef'] -cin @($Version, "v$Version"))
}

function Select-AvmTerraformPublicationVersion {
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $ModuleId,
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [long] $ExpectedRepositoryId,
        [Parameter(Mandatory)] [long] $RepositoryId,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $SourceTags,
        [Parameter(Mandatory)] [hashtable] $LegacyTags,
        [hashtable] $ImportMappings = @{}
    )

    $null = Assert-AvmTerraformMonorepoIdentity -ModuleId $ModuleId -ModulePath $ModulePath `
        -Repository $Repository -MetadataPath 'Reviewed main metadata'
    if ($ExpectedRepositoryId -le 0 -or $RepositoryId -ne $ExpectedRepositoryId) {
        throw [AvmConfigurationException]::new("Unexpected publishing repository ID for '$Repository'.")
    }

    $stableVersion = '(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)'
    $sha = '\A[0-9a-f]{40}\z'
    $legacy = @{}
    $versions = @{}
    foreach ($name in $LegacyTags.Keys) {
        $match = [regex]::Match($name, "\Av?(?<version>$stableVersion)\z")
        if (-not $match.Success) { continue }
        $key = $match.Groups['version'].Value
        $version = $null
        if (-not [version]::TryParse($key, [ref]$version)) {
            throw [AvmConfigurationException]::new("Unsupported legacy tag version '$key' in '$Repository'.")
        }
        $commit = [string]$LegacyTags[$name]
        if ($commit -cnotmatch $sha -or ($legacy.ContainsKey($key) -and $legacy[$key] -cne $commit)) {
            throw [AvmConfigurationException]::new("Conflicting legacy tag targets for '$Repository' version '$key'.")
        }
        $legacy[$key] = $commit
        $versions[$version] = $null
    }

    $prefix = "refs/tags/$ModulePath/"
    $held = $false
    foreach ($tag in $SourceTags) {
        if (-not $tag.Ref.StartsWith($prefix, [StringComparison]::Ordinal)) { continue }
        $text = $tag.Ref.Substring($prefix.Length)
        $version = $null
        $canonical = $text -cmatch "\A$stableVersion\z"
        if (-not $canonical -or -not [version]::TryParse($text, [ref]$version)) {
            if ($canonical) { $held = $true }
            [pscustomobject]@{
                Ref = $tag.Ref; Version = $text; ObjectId = $tag.ObjectId; Commit = $tag.Commit
                Status = if ($canonical) { 'Blocked' } else { 'Rejected' }
                Reason = if ($canonical) { 'Version exceeds the supported range' } else { 'Invalid version' }
            }
            continue
        }
        if ($versions[$version]) {
            throw [AvmConfigurationException]::new("Duplicate source tag record for '$($tag.Ref)'.")
        }
        $versions[$version] = $tag
    }

    foreach ($key in $ImportMappings.Keys) {
        $version = $null
        if ($key -cnotmatch "\A$stableVersion\z" -or -not [version]::TryParse($key, [ref]$version)) {
            throw [AvmConfigurationException]::new("Invalid historical version '$key' in '$Repository'.")
        }
        if (-not $versions.ContainsKey($version)) { $versions[$version] = $null }
    }

    $ordered = @($versions.Keys | Sort-Object)
    $historical = @{}
    $discrepancies = @{}
    $frontier = $null
    foreach ($version in $ordered) {
        $tag = $versions[$version]
        $key = $version.ToString()
        if ($ImportMappings.ContainsKey($key)) {
            $mapping = $ImportMappings[$key]
            if ((Test-AvmTerraformImportMapping -Mapping $mapping -Version $key -SourceTag $tag) -and
                $tag.IsOnMain -eq $true -and $LegacyTags.Keys -ccontains $mapping.LegacyRef -and
                $mapping.LegacyCommit -ceq $LegacyTags[$mapping.LegacyRef]) {
                $historical[$key] = $true
                $frontier = $version
            }
            else {
                $discrepancies[$key] = 'Historical tag does not match the import mapping'
            }
        }
        elseif ($legacy.ContainsKey($key)) {
            $discrepancies[$key] = 'Existing legacy tag has no matching import mapping'
        }
    }

    $held = $held -or $discrepancies.Count -gt 0
    $previous = $null
    # TreeId is the module subtree at Commit; AncestorCommits contains verified predecessors from the same snapshot.
    foreach ($version in $ordered) {
        $tag = $versions[$version]
        $key = $version.ToString()
        $status = 'Pending'
        $reason = ''
        if ($historical.ContainsKey($key)) {
            $status = 'Historical'
            $previous = $tag
        }
        elseif ($discrepancies.ContainsKey($key)) {
            $status = 'Blocked'
            $reason = $discrepancies[$key]
        }
        elseif ($frontier -and $version -lt $frontier) {
            $status = 'Rejected'
            $reason = 'Version is older than verified history'
        }
        elseif ($tag.ObjectId -cnotmatch $sha -or $tag.Commit -cnotmatch $sha -or $tag.IsOnMain -ne $true) {
            $status = 'Rejected'
            $reason = 'Invalid tag object or commit outside main'
        }
        elseif ($tag.ObjectId -ceq $tag.Commit -or [string]::IsNullOrWhiteSpace($tag.Notes) -or
            $tag.ModuleId -cne $ModuleId -or $tag.Repository -cne $Repository) {
            $status = 'Rejected'
            $reason = 'New tag lacks release notes or matching module identity'
        }
        elseif ($held) {
            $status = 'Blocked'
            $reason = 'The module has an unresolved tag discrepancy'
        }
        elseif ($previous -and ($tag.Commit -ceq $previous.Commit -or
                $tag.AncestorCommits -cnotcontains $previous.Commit -or
                $tag.TreeId -cnotmatch $sha -or $previous.TreeId -cnotmatch $sha -or
                $tag.TreeId -ceq $previous.TreeId)) {
            $status = 'Blocked'
            $reason = 'No evidence of a forward commit with a changed module tree'
        }

        if ($status -eq 'Pending') { $previous = $tag }
        if ($status -in @('Blocked', 'Rejected') -and (-not $frontier -or $version -ge $frontier)) { $held = $true }
        [pscustomobject]@{
            Ref      = "$prefix$key"
            Version  = $key
            ObjectId = if ($tag) { $tag.ObjectId }
            Commit   = if ($tag) { $tag.Commit }
            Status   = $status
            Reason   = $reason
        }
    }
}
