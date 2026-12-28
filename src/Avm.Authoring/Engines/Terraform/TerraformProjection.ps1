function Get-AvmTerraformPublicationTree {
    param([string] $Root, [string] $Tree, [string] $Path, [switch] $IncludeTrees)

    $argsList = @('ls-tree', '-r', '-z', '--full-tree')
    if ($IncludeTrees) { $argsList += '-t' }
    $argsList += $Tree
    if ($Path) { $argsList += @('--', $Path) }
    $result = Invoke-AvmReleaseGit -Root $Root -Arguments $argsList
    foreach ($record in $result.StdOut.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)) {
        if ($record -cnotmatch '\A(?<mode>[0-7]{6}) (?:blob|commit|tree) (?<object>[0-9a-f]{40})\t(?<path>.+)\z') {
            throw [AvmConfigurationException]::new("Invalid Git manifest record for '$Tree'.")
        }
        [pscustomobject]@{ Path = $Matches.path; Mode = $Matches.mode; Object = $Matches.object }
    }
}

function Assert-AvmTerraformProjectionTree {
    param([string] $Root, [string] $Tree, [Collections.IDictionary] $Expected)

    $actual = @(Get-AvmTerraformPublicationTree -Root $Root -Tree $Tree -IncludeTrees)
    foreach ($file in $actual) {
        if ($file.Mode -ceq '040000' -and @($Expected.Keys | Where-Object {
                    $_.StartsWith("$($file.Path)/", [StringComparison]::Ordinal)
                }).Count) { continue }
        $entry = $Expected[$file.Path]
        if ($null -eq $entry -or $entry.Path -cne $file.Path -or
            $entry.Mode -cne $file.Mode -or $entry.Object -cne $file.Object) {
            throw [AvmConfigurationException]::new("Candidate Git tree differs from the intended projection at '$($file.Path)'.")
        }
    }
    if (@($actual | Where-Object Mode -CNE '040000').Count -ne $Expected.Count) {
        throw [AvmConfigurationException]::new('Candidate Git tree is missing projected paths.')
    }
}

function Get-AvmTerraformPublishingPolicyPath {
    'LICENSE', 'SECURITY.md', 'CONTRIBUTING.md', 'CODE_OF_CONDUCT.md', 'SUPPORT.md'
}

function Assert-AvmTerraformPublishingPolicyPathSet {
    param([string[]] $Paths)

    $required = @(Get-AvmTerraformPublishingPolicyPath)
    if ($Paths.Count -ne $required.Count -or ($required | Where-Object { $Paths -cnotcontains $_ })) {
        throw [AvmConfigurationException]::new('Invalid shared publishing policy paths: expected exactly the five central policy files.')
    }
}

function Get-AvmTerraformPublicationPolicy {
    param(
        [Parameter(Mandatory)] [string] $ToolsRoot,
        [Parameter(Mandatory)] [string] $Revision,
        [Parameter(Mandatory)] [string] $ModulePath
    )

    $generated = @{}
    $blobs = @{}
    foreach ($path in Get-AvmTerraformPublishingPolicyPath) {
        $file = "repository-management/repository-sync/publishing-files/$path"
        $entries = @(Get-AvmTerraformPublicationTree -Root $ToolsRoot -Tree $Revision -Path $file)
        if ($entries.Count -ne 1 -or $entries[0].Path -cne $file -or $entries[0].Mode -cne '100644') {
            throw [AvmConfigurationException]::new("Missing reviewed publishing policy '$path'.")
        }
        $bytes = [IO.File]::ReadAllBytes((Join-Path $ToolsRoot $file))
        if ((Get-AvmGitBlobSha -Bytes $bytes) -cne $entries[0].Object) {
            throw [AvmConfigurationException]::new("Unreviewed shared publishing policy bytes at '$path'.")
        }
        $content = [Text.UTF8Encoding]::new($false, $true).GetString($bytes)
        if ($path -ceq 'CONTRIBUTING.md') {
            $content = $content.Replace('{{modulePath}}', $ModulePath)
            $bytes = [Text.Encoding]::UTF8.GetBytes($content)
        }
        $generated[$path] = $content
        $blobs[$path] = Get-AvmGitBlobSha -Bytes $bytes
    }
    return @{ GeneratedFiles = $generated; PolicyBlobs = $blobs }
}

function Add-AvmTerraformProjectionPolicy {
    param([string] $Destination, [Collections.IDictionary] $Expected, [hashtable] $Policy)

    Assert-AvmTerraformPublishingPolicyPathSet -Paths @($Policy.GeneratedFiles.Keys)
    Assert-AvmTerraformPublishingPolicyPathSet -Paths @($Policy.PolicyBlobs.Keys)
    foreach ($path in $Policy.GeneratedFiles.Keys) {
        $bytes = [Text.Encoding]::UTF8.GetBytes($Policy.GeneratedFiles[$path])
        $object = Get-AvmGitBlobSha -Bytes $bytes
        if ($object -cne $Policy.PolicyBlobs[$path]) {
            throw [AvmConfigurationException]::new("Unreviewed shared publishing policy bytes at '$path'.")
        }
        $target = Join-Path $Destination $path
        [IO.File]::WriteAllBytes($target, $bytes)
        if (-not $IsWindows) {
            [IO.File]::SetUnixFileMode($target, [IO.UnixFileMode]'UserRead,UserWrite,GroupRead,OtherRead')
        }
        $Expected[$path] = [pscustomobject]@{ Path = $path; Mode = '100644'; Object = $object }
    }
}

function Get-AvmTerraformProjectionCredit {
    param([string] $Root, [string] $ModulePath, [string] $Commit, [string] $PreviousCommit,
        [hashtable[]] $PullRequestAuthors)

    $range = $Commit
    if ($PreviousCommit) {
        $null = Invoke-AvmReleaseGit -Root $Root -Arguments @('merge-base', '--is-ancestor', $PreviousCommit, $Commit)
        $range = "$PreviousCommit..$Commit"
    }
    $history = Invoke-AvmReleaseGit -Root $Root -Arguments @(
        'log', '--full-history', '--format=%an <%ae>%n%(trailers:key=Co-authored-by,unfold)',
        $range, '--', $ModulePath)
    $credits = @{}
    $contributors = @{}
    $unresolved = @{}
    foreach ($line in $history.StdOut -split '\r?\n') {
        if ($line -notmatch '\A(?:(?<credit>Co-authored-by):[ \t]+)?(?<name>[^<>\p{C}]+) <(?<email>[^<>\s]+@[^<>\s]+)>\z') { continue }
        $name, $email, $isCoAuthor = $Matches['name'], $Matches['email'], $Matches['credit']
        $emailShapedName = $name -match '\S+@\S+'
        if ($email -match '\A(?:(?<id>[1-9][0-9]*)\+)?(?<login>[a-z0-9][a-z0-9-]{0,38})@users\.noreply\.github\.com\z') {
            $login = $Matches.login
            if (-not $credits.ContainsKey($login) -or $Matches['id']) {
                if ($emailShapedName) { $name = $login }
                $credits[$login] = "$name <$email>"
            }
        }
        elseif ($isCoAuthor) {
            if ($emailShapedName) { $name = 'Unidentified co-author' }
            $unresolved[$email] = $name
        }
    }
    foreach ($author in $PullRequestAuthors) {
        $login = [string]$author['Login']
        if ($login -notmatch '\A[a-z0-9][a-z0-9-]{0,38}\z') {
            throw [AvmConfigurationException]::new('Invalid GitHub contributor login in Terraform publication.')
        }
        $contributors[$login] = "https://github.com/$login"
        $id = [string]$author['Id']
        if ($id -cmatch '\A[1-9][0-9]*\z') {
            $credits[$login] = "$login <$id+$login@users.noreply.github.com>"
        }
    }
    return @{
        Trailers            = @($credits.Keys | Sort-Object | ForEach-Object { "Co-authored-by: $($credits[$_])" })
        ContributorLinks    = @($contributors.Keys | Sort-Object | ForEach-Object { $contributors[$_] })
        UnresolvedCoAuthors = @($unresolved.Values | Sort-Object -Unique)
    }
}

function New-AvmTerraformPublicationProjection {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $Tag,
        [Parameter(Mandatory)] [ValidatePattern('\A[0-9a-f]{40}\z')] [string] $TagObject,
        [Parameter(Mandatory)] [ValidatePattern('\A[0-9a-f]{40}\z')] [string] $Commit,
        [ValidatePattern('\A[0-9a-f]{40}\z')] [string] $PreviousCommit,
        [hashtable[]] $PullRequestAuthors = @(),
        [Parameter(Mandatory)] [hashtable] $Policy,
        [Parameter(Mandatory)] [string] $Destination,
        [switch] $SkipModuleVersionCheck
    )

    if (-not $PSCmdlet.ShouldProcess($ModulePath, "Prepare local Terraform publication at $Destination")) { return }
    if ($Tag -cnotmatch ('\A' + [regex]::Escape($ModulePath) + '/(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\z')) {
        throw [AvmConfigurationException]::new("Invalid Terraform publication tag '$Tag'.")
    }
    $git = (Get-Command -Name git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $ref = Invoke-AvmReleaseGit -Root $Root -Arguments @('show-ref', '--verify', '--hash', "refs/tags/$Tag")
    if ($ref.StdOut.Trim() -cne $TagObject) {
        throw [AvmConfigurationException]::new("Terraform publication tag '$Tag' changed after selection.")
    }
    $tagFile = New-TemporaryFile
    try {
        $null = Invoke-AvmProcess -FilePath $git -WorkingDirectory $Root `
            -ArgumentList @('cat-file', 'tag', $TagObject) -StandardOutputPath $tagFile.FullName
        $rawTag = [Text.UTF8Encoding]::new($false, $true).GetString([IO.File]::ReadAllBytes($tagFile.FullName))
    }
    catch [Text.DecoderFallbackException] {
        throw [AvmConfigurationException]::new("Terraform publication tag '$Tag' is not valid UTF-8.", $_.Exception)
    }
    finally {
        Remove-Item -LiteralPath $tagFile.FullName
    }
    $parts = $rawTag -split "`n`n", 2
    if ($parts.Count -ne 2 -or [string]::IsNullOrWhiteSpace($parts[1]) -or
        -not $parts[0].StartsWith("object $Commit`ntype commit`ntag $Tag`n", [StringComparison]::Ordinal)) {
        throw [AvmConfigurationException]::new("Terraform publication tag '$Tag' does not annotate '$Commit'.")
    }
    $annotation = $parts[1]
    $signature = [regex]::Match($annotation, '(?m)^-----BEGIN (?<kind>PGP SIGNATURE|PGP MESSAGE|SSH SIGNATURE|SIGNED MESSAGE)-----\r?$', 'RightToLeft')
    if ($signature.Success -and $annotation.Substring($signature.Index + $signature.Length) -cmatch
        "(?m)^-----END $($signature.Groups['kind'].Value)-----\r?\n?\z") {
        $annotation = $annotation.Substring(0, $signature.Index)
    }
    if ([string]::IsNullOrWhiteSpace($annotation)) {
        throw [AvmConfigurationException]::new("Terraform publication tag '$Tag' has no release notes.")
    }
    $header = '\AAVM Terraform release ' + [regex]::Escape($Tag) +
    '\nBump: [^\n]+\nPull requests: [^\n]*\nProposal digest: [0-9a-f]{64}\n\n'
    $notes = $annotation -creplace $header, ''
    $credit = Get-AvmTerraformProjectionCredit -Root $Root -ModulePath $ModulePath -Commit $Commit `
        -PreviousCommit $PreviousCommit -PullRequestAuthors $PullRequestAuthors

    $export = Export-AvmTerraformModule -Root $Root -ModulePath $ModulePath -Commit $Commit `
        -Destination $Destination -SkipModuleVersionCheck:$SkipModuleVersionCheck
    Add-AvmTerraformProjectionPolicy -Destination $export.Destination -Expected $export.Manifest -Policy $Policy
    $objectDirectory = Join-Path (Split-Path -Parent $export.Destination) ('.avm-projection-' + [guid]::NewGuid().ToString('N'))
    $repo = (New-Item -ItemType Directory -Path $objectDirectory).FullName
    $null = Invoke-AvmReleaseGit -Root $repo -Arguments @('init', '--quiet', '--object-format=sha1')
    $index = foreach ($file in Get-ChildItem -LiteralPath $export.Destination -Recurse -Force) {
        $path = [IO.Path]::GetRelativePath($export.Destination, $file.FullName).Replace('\', '/')
        if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw [AvmConfigurationException]::new("Candidate contains linked path '$path'.")
        }
        if ($file.PSIsContainer) { continue }
        $entry = $export.Manifest[$path]
        if (-not $entry -or $entry.Path -cne $path) {
            throw [AvmConfigurationException]::new("Candidate contains unexpected file '$path'.")
        }
        $mode = $entry.Mode
        if (-not $IsWindows) {
            if ([IO.File]::GetUnixFileMode($file.FullName) -band [IO.UnixFileMode]::UserExecute) {
                $mode = '100755'
            }
            else {
                $mode = '100644'
            }
        }
        $blob = (Invoke-AvmReleaseGit -Root $repo -Arguments @(
                'hash-object', '-w', '--no-filters', '--', $file.FullName)).StdOut.Trim()
        "$mode $blob`t$path`0"
    }
    $indexPath = Join-Path $repo 'projection-index'
    [IO.File]::WriteAllText($indexPath, ($index -join ''))
    $null = Invoke-AvmProcess -FilePath $git -WorkingDirectory $repo -StandardInputPath $indexPath `
        -ArgumentList @('update-index', '-z', '--index-info')
    Remove-Item -LiteralPath $indexPath
    $tree = (Invoke-AvmReleaseGit -Root $repo -Arguments @('write-tree')).StdOut.Trim()
    Assert-AvmTerraformProjectionTree -Root $repo -Tree $tree -Expected $export.Manifest

    return [pscustomobject]@{
        Destination = $export.Destination; Manifest = $export.Manifest; ObjectRepository = $repo; Tree = $tree
        Notes = $notes; Annotation = $annotation; Trailers = $credit.Trailers; ContributorLinks = $credit.ContributorLinks
        UnresolvedCoAuthors = $credit.UnresolvedCoAuthors
    }
}
