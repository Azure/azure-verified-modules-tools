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
    $frontier = $null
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
        if (!$frontier -or $version -gt $frontier) { $frontier = $version }
    }

    $prefix = "refs/tags/$ModulePath/"
    $versions = @{}
    foreach ($tag in $SourceTags) {
        if (-not $tag.Ref.StartsWith($prefix, [StringComparison]::Ordinal)) { continue }
        $text = $tag.Ref.Substring($prefix.Length)
        $version = $null
        if ($text -cnotmatch "\A$stableVersion\z" -or -not [version]::TryParse($text, [ref]$version)) {
            [pscustomobject]@{
                Ref = $tag.Ref; Version = $text; ObjectId = $tag.ObjectId; Commit = $tag.Commit
                Status = 'Rejected'; Reason = 'Invalid version'
            }
            continue
        }
        if ($versions.ContainsKey($version)) {
            throw [AvmConfigurationException]::new("Duplicate source tag record for '$($tag.Ref)'.")
        }
        $versions[$version] = $tag
    }

    $held = $false
    foreach ($version in @($versions.Keys | Sort-Object)) {
        $tag = $versions[$version]
        $key = $version.ToString()
        $status = 'Pending'
        $reason = ''
        if ($tag.ObjectId -cnotmatch $sha -or $tag.Commit -cnotmatch $sha -or $tag.IsOnMain -ne $true) {
            $status = 'Rejected'
            $reason = 'Invalid tag object or commit outside main'
        }
        elseif ($ImportMappings.ContainsKey($key)) {
            $mapping = $ImportMappings[$key]
            if ($mapping.SourceCommit -ceq $tag.Commit -and $legacy.ContainsKey($key) -and
                $mapping.LegacyCommit -ceq $legacy[$key]) {
                $status = 'Historical'
            }
            else {
                $status = 'Blocked'
                $reason = 'Historical tag does not match the import mapping'
            }
        }
        elseif ($legacy.ContainsKey($key)) {
            $status = 'Blocked'
            $reason = 'Existing legacy tag has no matching import mapping'
        }
        elseif ($frontier -and $version -lt $frontier) {
            [pscustomobject]@{
                Ref = $tag.Ref; Version = $key; ObjectId = $tag.ObjectId; Commit = $tag.Commit
                Status = 'Rejected'; Reason = 'Version is older than the legacy tag frontier'
            }
            continue
        }
        elseif ($tag.ObjectId -ceq $tag.Commit -or [string]::IsNullOrWhiteSpace($tag.Notes) -or
            $tag.ModuleId -cne $ModuleId -or $tag.Repository -cne $Repository) {
            $status = 'Rejected'
            $reason = 'New tag lacks release notes or matching module identity'
        }
        elseif ($held) {
            $status = 'Blocked'
            $reason = 'An earlier version needs reconciliation'
        }

        if ($status -in @('Blocked', 'Rejected')) { $held = $true }
        [pscustomobject]@{
            Ref      = $tag.Ref
            Version  = $key
            ObjectId = $tag.ObjectId
            Commit   = $tag.Commit
            Status   = $status
            Reason   = $reason
        }
    }
}
