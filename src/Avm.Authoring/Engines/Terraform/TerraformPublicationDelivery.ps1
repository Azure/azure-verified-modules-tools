function Invoke-AvmTerraformPublicationGit {
    param([string] $Git, [string] $Root, [hashtable] $GitEnvironment, [string[]] $GitArgs,
        [hashtable] $AuthEnvironment, [switch] $Read, [string] $InputPath)

    $invoke = @{
        FilePath = $Git; WorkingDirectory = $Root; ArgumentList = $GitArgs
        EnvVars = $GitEnvironment; TimeoutSec = 120; IgnoreExitCode = $true; RetryNetworkFailure = [bool]$Read
    }
    if ($AuthEnvironment) {
        $invoke.EnvVars = $GitEnvironment.Clone()
        foreach ($key in $AuthEnvironment.Keys) { $invoke.EnvVars[$key] = $AuthEnvironment[$key] }
    }
    if ($InputPath) { $invoke.StandardInputPath = $InputPath }
    $result = Invoke-AvmProcess @invoke
    if ($result.ExitCode -ne 0) {
        $detail = if (-not $AuthEnvironment) { " $($result.StdErr.Trim())" }
        throw [InvalidOperationException]::new("Terraform publication Git $($GitArgs[0]) failed (exit $($result.ExitCode)).$detail")
    }
    return $result.StdOut
}

function Get-AvmTerraformPublicationPin {
    param([hashtable] $GitContext, [hashtable] $AuthEnvironment, [string] $Remote,
        [string] $Ref, [string] $Object, [string] $Tag)

    $null = Invoke-AvmTerraformPublicationGit @GitContext -AuthEnvironment $AuthEnvironment -Read `
        -GitArgs @('fetch', '--no-tags', '--no-recurse-submodules', $Remote, $Ref)
    if ((Invoke-AvmTerraformPublicationGit @GitContext -GitArgs @('rev-parse', 'FETCH_HEAD')).Trim() -cne $Object) {
        throw [AvmConfigurationException]::new("Publication ref '$Ref' changed during recovery.")
    }
    $commit = (Invoke-AvmTerraformPublicationGit @GitContext -GitArgs @('rev-parse', "$Object^{commit}")).Trim()
    $raw = Invoke-AvmTerraformPublicationGit @GitContext -GitArgs @('cat-file', 'commit', $commit)
    $sections = $raw -csplit "`n`n", 4
    if ($sections.Count -ne 4 -or $sections[1] -cne "Publish $Tag" -or
        $sections[0] -cnotmatch '\Atree (?<tree>[0-9a-f]{40})\nparent (?<parent>[0-9a-f]{40})\nauthor [^\n]+\ncommitter [^\n]+ (?<epoch>[0-9]+) \+0000\z') {
        throw [AvmConfigurationException]::new("Conflicting branch, staging ref or tag for '$Tag': no pinned publication commit.")
    }
    return @{
        Commit     = $commit; Tree = $Matches.tree; Parent = $Matches.parent; Epoch = $Matches.epoch
        Provenance = ConvertFrom-Json -InputObject $sections[2] -AsHashtable -NoEnumerate
        Trailers   = @($sections[3] -csplit "`n" | Where-Object { $_ })
    }
}

function Publish-AvmTerraformPublication {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [string] $ModuleId,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [ValidateRange(1, [long]::MaxValue)] [long] $RepositoryId,
        [Parameter(Mandatory)] [string] $DefaultBranch,
        [Parameter(Mandatory)] [ValidatePattern('\A[0-9a-f]{40}\z')] [string] $ExpectedParent,
        [Parameter(Mandatory)] [string] $SourceTag,
        [Parameter(Mandatory)] [ValidatePattern('\A[0-9a-f]{40}\z')] [string] $SourceObject,
        [Parameter(Mandatory)] [ValidatePattern('\A[0-9a-f]{40}\z')] [string] $SourceCommit,
        [Parameter(Mandatory)] [ValidatePattern('\A[0-9a-f]{40}\z')] [string] $ToolsRevision,
        [Parameter(Mandatory)] [ValidatePattern('\A[0-9a-f]{40}\z')] [string] $ValidatedTree,
        [Parameter(Mandatory)] [pscustomobject] $Projection,
        [Parameter(Mandatory)] [string[]] $PolicyPaths,
        [Parameter(Mandatory)] [DateTimeOffset] $SourceTimestamp,
        [long[]] $PullRequests = @(),
        [Parameter(Mandatory)] [securestring] $AppPrivateKey
    )

    $null = Assert-AvmTerraformMonorepoIdentity -ModuleId $ModuleId -ModulePath $ModulePath `
        -Repository $Repository -MetadataPath 'Reviewed publication identity'
    Assert-AvmTerraformPublishingPolicyPathSet -Paths $PolicyPaths
    if ($SourceTag -cnotmatch ('\A' + [regex]::Escape($ModulePath) + '/(?<version>(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2})\z') -or
        $SourceObject -ceq $SourceCommit -or $Projection.Tree -cne $ValidatedTree -or
        [string]::IsNullOrWhiteSpace($Projection.Notes) -or ($PullRequests | Where-Object { $_ -le 0 })) {
        throw [AvmConfigurationException]::new('Publication requires the selected source tag and exact validated projection.')
    }
    $version = $Matches.version
    $tag = "v$version"
    $defaultRef = "refs/heads/$DefaultBranch"
    $stagingRef = "refs/heads/avm-publisher/staging/$tag"
    $tagRef = "refs/tags/$tag"
    $aliasRef = "refs/tags/$version"
    if ($defaultRef.StartsWith('refs/heads/avm-publisher/staging/', [StringComparison]::Ordinal)) {
        throw [AvmConfigurationException]::new('The default branch must be outside the staging namespace.')
    }
    if (-not $PSCmdlet.ShouldProcess("$Repository ($RepositoryId)", "Stage and deliver $tag")) { return }

    $root = (Resolve-Path -LiteralPath $Projection.ObjectRepository).ProviderPath
    $git = Get-AvmApplicationPath -Name git
    $directory = [IO.Directory]::CreateDirectory((Join-Path $root ('.avm-delivery-' + [guid]::NewGuid().ToString('N'))))
    $gitEnv = @{ GIT_TERMINAL_PROMPT = '0'; GIT_CONFIG_NOSYSTEM = '1'; GIT_CONFIG_GLOBAL = (Join-Path $directory.FullName 'no-global-config') }
    foreach ($item in Get-ChildItem Env:GIT_*) {
        if (-not $gitEnv.ContainsKey($item.Name)) { $gitEnv[$item.Name] = $null }
    }
    $gitContext = @{ Git = $git; Root = $directory.FullName; GitEnvironment = $gitEnv }
    try {
        $null = Invoke-AvmTerraformPublicationGit @gitContext -GitArgs @('init', '--bare', '--quiet', '--object-format=sha1', '--template=')
        $gitEnv.GIT_OBJECT_DIRECTORY = Join-Path -Path $root -ChildPath '.git' -AdditionalChildPath 'objects'
        $gitEnv.GIT_DIR = $directory.FullName
        $null = Invoke-AvmTerraformPublicationGit @gitContext -GitArgs @('check-ref-format', $defaultRef)
        $bot = 'azure-verified-modules[bot]'
        $email = '187664033+azure-verified-modules[bot]@users.noreply.github.com'
        $sourceLink = "Source: https://github.com/Azure/avm/tree/$SourceCommit/$ModulePath"
        $token = Get-AvmTerraformPublicationToken -Repository $Repository -RepositoryId $RepositoryId `
            -DefaultBranch $DefaultBranch -AppPrivateKey $AppPrivateKey
        $remote = "https://github.com/$Repository.git"
        $releaseEndpoint = "repos/$Repository/releases"
        $authorization = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("x-access-token:$token"))
        $authEnv = @{
            GIT_CONFIG_COUNT = '2'; GIT_CONFIG_KEY_0 = "http.$remote.extraheader"
            GIT_CONFIG_VALUE_0 = "Authorization: Basic $authorization"
            GIT_CONFIG_KEY_1 = 'http.followRedirects'; GIT_CONFIG_VALUE_1 = 'false'
        }
        $candidate = $null
        $attempted = @{}
        while ($true) {
            $refs = @{}
            $listing = Invoke-AvmTerraformPublicationGit @gitContext -AuthEnvironment $authEnv -Read `
                -GitArgs @('ls-remote', '--refs', $remote, $defaultRef, $stagingRef, $tagRef, $aliasRef)
            foreach ($line in $listing -split '\r?\n' | Where-Object { $_ }) {
                if ($line -cnotmatch '\A([0-9a-f]{40})\t(.+)\z' -or
                    $Matches[2] -cnotin $defaultRef, $stagingRef, $tagRef, $aliasRef -or $refs.ContainsKey($Matches[2])) {
                    throw [AvmConfigurationException]::new('Unexpected refs in Terraform publication destination.')
                }
                $refs[$Matches[2]] = $Matches[1]
            }
            if (-not $refs[$defaultRef] -or $refs[$aliasRef]) {
                throw [AvmConfigurationException]::new("Missing default branch or conflicting tag alias for '$tag'.")
            }
            if (-not $candidate) {
                $default = $refs[$defaultRef]
                $null = Invoke-AvmTerraformPublicationGit @gitContext -AuthEnvironment $authEnv -Read `
                    -GitArgs @('fetch', '--no-tags', '--no-recurse-submodules', $remote, $defaultRef)
                if ((Invoke-AvmTerraformPublicationGit @gitContext -GitArgs @('rev-parse', 'FETCH_HEAD')).Trim() -cne $default) {
                    throw [AvmConfigurationException]::new('Default branch changed during Terraform publication.')
                }
                $pinRef = if ($refs[$stagingRef]) { $stagingRef } elseif ($refs[$tagRef]) { $tagRef }
                $tree = $ValidatedTree
                $parent = $ExpectedParent
                $tools = $ToolsRevision
                $epoch = $SourceTimestamp.ToUnixTimeSeconds()
                $paths = $PolicyPaths
                $links = @($sourceLink)
                $links += @($PullRequests | Sort-Object -Unique | ForEach-Object { "Pull request: https://github.com/Azure/avm/pull/$_" })
                $links += @($Projection.ContributorLinks | Sort-Object -Culture en-US -CaseSensitive -Unique | ForEach-Object { "Contributor: $_" })
                $trailers = @($Projection.Trailers | Sort-Object -Culture en-US -CaseSensitive -Unique)
                if ($pinRef) {
                    $pin = Get-AvmTerraformPublicationPin -GitContext $gitContext -AuthEnvironment $authEnv `
                        -Remote $remote -Ref $pinRef -Object $refs[$pinRef] -Tag $tag
                    if ($pin.Provenance -isnot [Collections.IDictionary] -or
                        $pin.Provenance['policyBlobs'] -isnot [Collections.IDictionary] -or
                        $pin.Provenance['releaseLinks'] -isnot [array] -or
                        $pin.Provenance['toolsRevision'] -cnotmatch '\A[0-9a-f]{40}\z') {
                        throw [AvmConfigurationException]::new("Invalid pinned publication provenance for '$tag'.")
                    }
                    $tree, $parent, $epoch = $pin.Tree, $pin.Parent, $pin.Epoch
                    $tools = $pin.Provenance['toolsRevision']
                    $paths = @($pin.Provenance['policyBlobs'].Keys)
                    $links = $pin.Provenance['releaseLinks']
                    $trailers = $pin.Trailers
                }
                if ($links.Count -eq 0 -or $links[0] -cne $sourceLink -or ($links | Select-Object -Skip 1 | Where-Object {
                            $_ -cnotmatch '\A(?:Pull request: https://github\.com/Azure/avm/pull/[1-9][0-9]*|Contributor: https://github\.com/[A-Za-z0-9][A-Za-z0-9-]{0,38})\z'
                        }) -or ($trailers | Where-Object { $_ -cnotmatch '\ACo-authored-by: [^<>\p{C}]+ <[^<>\s]+@users\.noreply\.github\.com>\z' })) {
                    throw [AvmConfigurationException]::new("Invalid Terraform publication links or contributor trailers for '$tag'.")
                }
                $releaseBody = "$($Projection.Notes)`n`n$($links -join "`n")"
                if ($releaseBody.Length -gt 125000) {
                    throw [AvmConfigurationException]::new("Release body for '$tag' exceeds GitHub's 125,000-character limit with the publication links. Frozen notes were not changed.")
                }
                if ((Invoke-AvmTerraformPublicationGit @gitContext -GitArgs @('cat-file', '-t', $tree)).Trim() -cne 'tree') {
                    throw [AvmConfigurationException]::new('Publication validation must identify a Git tree object.')
                }
                $manifest = Invoke-AvmTerraformPublicationGit @gitContext -GitArgs @('ls-tree', '-r', '-z', $tree)
                Assert-AvmTerraformPublishingPolicyPathSet -Paths $paths
                $policy = [ordered]@{}
                foreach ($path in $paths | Sort-Object -CaseSensitive -Unique) {
                    if ($manifest -cnotmatch ('(?:\A|\x00)100(?:644|755) blob ([0-9a-f]{40})\t' + [regex]::Escape($path) + '\x00')) {
                        throw [AvmConfigurationException]::new("Unverified publishing policy path '$path'.")
                    }
                    $policy[$path] = $Matches[1]
                }
                $provenance = ConvertTo-Json -Compress -Depth 5 -InputObject ([ordered]@{
                        sourceRef      = "refs/tags/$SourceTag"; sourceObject = $SourceObject; sourceCommit = $SourceCommit
                        destinationId  = $RepositoryId; toolsRevision = $tools; policyBlobs = $policy
                        manifestDigest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($manifest))).ToLowerInvariant()
                        notesDigest    = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Projection.Notes))).ToLowerInvariant()
                        tagger         = "$bot <$email>"; releaseLinks = $links
                    })
                $timestamp = "$epoch +0000"
                $gitEnv.GIT_AUTHOR_DATE = $gitEnv.GIT_COMMITTER_DATE = $timestamp
                $inputFile = Join-Path $directory.FullName 'publication-input'
                [IO.File]::WriteAllText($inputFile, "Publish $tag`n`n$provenance`n`n$($trailers -join "`n")`n")
                $candidate = (Invoke-AvmTerraformPublicationGit @gitContext -GitArgs @('-c', "user.name=$bot", '-c', "user.email=$email",
                        'commit-tree', $tree, '-p', $parent, '-F', $inputFile)).Trim()
                if ($pinRef -and $candidate -cne $pin.Commit) {
                    throw [AvmConfigurationException]::new("Conflicting pinned publication commit for '$tag'.")
                }
                [IO.File]::WriteAllText($inputFile,
                    "object $candidate`ntype commit`ntag $tag`ntagger $bot <$email> $timestamp`n`n$($Projection.Notes)`n`n$provenance`n")
                $tagObject = (Invoke-AvmTerraformPublicationGit @gitContext -GitArgs @('mktag') -InputPath $inputFile).Trim()
                $delivered = $false
                if ($default -cne $parent) {
                    $history = Invoke-AvmTerraformPublicationGit @gitContext -GitArgs @('rev-list', '--first-parent', "$parent..$default")
                    $delivered = ($history -split '\r?\n') -ccontains $candidate
                    if (-not $delivered) {
                        throw [AvmConfigurationException]::new('Default branch is not at the validated parent or on the delivered lineage.')
                    }
                }
            }
            if ($refs[$defaultRef] -cne $default -or
                ($refs[$stagingRef] -and $refs[$stagingRef] -cne $candidate) -or
                ($refs[$tagRef] -and $refs[$tagRef] -cne $tagObject) -or
                ($refs[$tagRef] -and -not $refs[$stagingRef] -and -not $delivered)) {
                throw [AvmConfigurationException]::new("Conflicting branch, staging ref or tag for '$tag'.")
            }
            $release = Get-AvmTerraformPublicationRelease -Endpoint $releaseEndpoint -Token $token -Tag $tag
            if ($release -and (-not $refs[$tagRef] -or $release['name'] -cne $tag -or
                    $release['body'] -cne $releaseBody -or $release['prerelease'] -ne $false -or
                    $release['draft'] -isnot [bool] -or ($release['draft'] -and $release['target_commitish'] -cne $candidate) -or
                    $release['assets'] -isnot [array] -or $release['assets'].Count -ne 0)) {
                throw [AvmConfigurationException]::new("Conflicting GitHub Release for '$tag'.")
            }
            $complete = $release -and -not $release['draft']
            if ($delivered -and (-not $refs[$tagRef] -or -not $complete)) {
                throw [AvmConfigurationException]::new("Delivered commit for '$tag' has a missing tag or complete Release.")
            }
            if ($complete) {
                return [pscustomobject]@{
                    Status            = if ($delivered) { 'Delivered' } else { 'AwaitingRegistry' }
                    Tag               = $tag
                    Commit            = $candidate
                    TagObject         = $tagObject
                    Tree              = $tree
                    Parent            = $parent
                    ReleaseBodySha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($releaseBody))).ToLowerInvariant()
                }
            }
            $next = if (-not $refs[$stagingRef]) { $stagingRef } elseif (-not $refs[$tagRef]) { $tagRef } else { 'Release' }
            if ($attempted.ContainsKey($next)) {
                throw [InvalidOperationException]::new("Terraform publication could not verify the write of '$next'.")
            }
            $attempted[$next] = $true
            Assert-AvmTerraformPublicationDestination -Repository $Repository -RepositoryId $RepositoryId `
                -DefaultBranch $DefaultBranch -Token $token
            if ($next -ceq 'Release') {
                if ($release) {
                    if ([string]$release['id'] -cnotmatch '\A[1-9][0-9]*\z') {
                        throw [AvmConfigurationException]::new("Invalid GitHub Release ID for '$tag'.")
                    }
                    $null = Invoke-AvmTerraformPublicationApi -Endpoint "$releaseEndpoint/$($release['id'])" `
                        -Token $token -Method PATCH -Body @{ draft = $false }
                }
                else {
                    $null = Invoke-AvmTerraformPublicationApi -Endpoint $releaseEndpoint -Token $token -Method POST `
                        -Body @{ tag_name = $tag; target_commitish = $candidate; name = $tag; body = $releaseBody; draft = $false; prerelease = $false }
                }
            }
            else {
                $object = if ($next -ceq $stagingRef) { $candidate } else { $tagObject }
                try {
                    $null = Invoke-AvmTerraformPublicationGit @gitContext -AuthEnvironment $authEnv `
                        -GitArgs @('push', "--force-with-lease=${next}:", $remote, "${object}:$next")
                }
                catch [TimeoutException], [InvalidOperationException] {
                    Write-AvmLog "Write of '$next' was not confirmed: $($_.Exception.Message) Checking the remote ref without retrying." -Level Warning
                }
            }
        }
    }
    finally { $directory.Delete($true) }
}
