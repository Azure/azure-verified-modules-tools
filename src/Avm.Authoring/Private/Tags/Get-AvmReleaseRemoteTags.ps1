function Get-AvmReleaseRemoteTags {
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '',
        Justification = 'The function returns the complete remote tag collection.')]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $Pattern,
        [switch] $IncludeObjectId
    )

    $result = Invoke-AvmReleaseGit -Root $Root `
        -Arguments @('ls-remote', '--tags', 'origin', $Pattern) -Remote
    $tags = @{}
    $peeled = @{}
    foreach ($line in $result.StdOut -split '\r?\n') {
        if ($line -ceq '') { continue }
        $match = [regex]::Match($line, '^([0-9a-f]{40})\s+refs/tags/(.+?)(\^\{\})?$')
        if (-not $match.Success) {
            throw [InvalidOperationException]::new('Git returned an invalid remote tag record.')
        }
        $name = $match.Groups[2].Value
        if ($match.Groups[3].Success) { $peeled[$name] = $match.Groups[1].Value }
        else { $tags[$name] = $match.Groups[1].Value }
    }
    if ($IncludeObjectId) {
        foreach ($name in @($tags.Keys)) {
            $tags[$name] = [pscustomobject]@{
                ObjectId = $tags[$name]
                Commit   = if ($peeled.ContainsKey($name)) { $peeled[$name] } else { $tags[$name] }
            }
        }
    }
    else {
        foreach ($name in $peeled.Keys) { $tags[$name] = $peeled[$name] }
    }
    return $tags
}
