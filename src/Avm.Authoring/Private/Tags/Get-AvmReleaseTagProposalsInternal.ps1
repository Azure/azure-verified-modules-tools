function Get-AvmReleaseTagProposalsInternal {
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $TargetCommit,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Plan,
        [Collections.IDictionary] $RemoteTags
    )

    $proposals = [Collections.Generic.List[object]]::new()
    foreach ($candidate in $Plan) {
        $relative = $candidate.ModulePath
        $candidateBase = $candidate.BaseCommit
        $versionPath = Resolve-AvmReleasePath -Root $Root `
            -RelativePath "$relative/version.json"
        $version = (ConvertFrom-Json -InputObject (
                Get-Content -LiteralPath $versionPath -Raw)).version
        if ($version -isnot [string] -or $version -cnotmatch '^\d+\.\d+$') {
            throw [ArgumentException]::new(
                "The version file for $relative must contain MAJOR.MINOR.")
        }
        $tags = if ($PSBoundParameters.ContainsKey('RemoteTags')) {
            $RemoteTags
        }
        else { Get-AvmReleaseRemoteTags -Root $Root -Pattern "$relative/$version.*" }
        $valid = @($tags.Keys | Where-Object {
                $_ -cmatch "^$([regex]::Escape("$relative/$version."))\d+$"
            })
        $existing = @($valid | Where-Object { $tags[$_] -ceq $TargetCommit } |
                Sort-Object { [version]($_.Substring($_.LastIndexOf('/') + 1)) } -Descending)
        $reused = $existing.Count -gt 0
        if ($reused) { $tag = $existing[0] }
        else {
            $changedVersion = $false
            if (-not [string]::IsNullOrEmpty($candidateBase)) {
                $previous = Invoke-AvmReleaseGit -Root $Root `
                    -Arguments @('show', "${candidateBase}:$relative/version.json") `
                    -AllowFailure
                $changedVersion = $previous.ExitCode -ne 0 -or (ConvertFrom-Json `
                        -InputObject $previous.StdOut).version -cne $version
            }
            $patch = 0
            if (-not $changedVersion -and $valid.Count -gt 0) {
                $patch = 1 + ($valid | ForEach-Object {
                        [int]$_.Substring($_.LastIndexOf('.') + 1)
                    } | Measure-Object -Maximum).Maximum
            }
            $tag = "$relative/$version.$patch"
        }
        $null = Invoke-AvmReleaseGit -Root $Root `
            -Arguments @('check-ref-format', "refs/tags/$tag")
        if ($tags.Contains($tag) -and $tags[$tag] -cne $TargetCommit) {
            throw [InvalidOperationException]::new(
                "Release tag $tag already points to a different commit.")
        }
        $proposals.Add([pscustomobject]@{
                Module  = $relative
                Tag     = $tag
                Commit  = $TargetCommit
                Reused  = $reused
                Created = $false
            })
    }
    return $proposals.ToArray()
}
