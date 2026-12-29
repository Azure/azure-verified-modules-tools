#Requires -Version 7.4

function Get-AvmIssueTriageFileSystemEntry {
    <#
    .SYNOPSIS
        Enumerate entries below a directory like `find` without following symbolic links.
    .DESCRIPTION
        Returns objects with the root-relative Path (always '/' separated), Name, and
        whether the entry is a real directory or regular file. Symbolic links are
        returned but never traversed and are neither files nor directories. A missing
        start directory yields nothing.
    .PARAMETER Root
        Absolute directory that relative paths are resolved against.
    .PARAMETER RelativePath
        Root-relative directory to enumerate, '/' separated.
    .PARAMETER NoRecurse
        Return only the direct children of RelativePath.
    .EXAMPLE
        Get-AvmIssueTriageFileSystemEntry -Root $env:GITHUB_WORKSPACE -RelativePath 'avm/res/storage/storage-account'
    .OUTPUTS
        PSCustomObject with Path, Name, IsDirectory, and IsFile, one per entry.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $RelativePath,
        [switch] $NoRecurse
    )

    $options = [IO.EnumerationOptions]::new()
    $options.RecurseSubdirectories = $false
    $options.AttributesToSkip = [IO.FileAttributes]0
    $options.IgnoreInaccessible = $true
    $options.MatchType = [IO.MatchType]::Simple
    $pending = [Collections.Generic.Stack[string]]::new()
    $pending.Push($RelativePath)
    while ($pending.Count -gt 0) {
        $relative = $pending.Pop()
        $directory = [IO.DirectoryInfo]::new((Join-Path -Path $Root -ChildPath $relative))
        if (-not $directory.Exists) { continue }
        $children = [Collections.Generic.List[IO.FileSystemInfo]]::new()
        $children.AddRange($directory.EnumerateFileSystemInfos('*', $options))
        foreach ($child in $children) {
            $isLink = $null -ne $child.LinkTarget
            $isDirectory = -not $isLink -and $child -is [IO.DirectoryInfo]
            [pscustomobject]@{
                Path        = "$relative/$($child.Name)"
                Name        = $child.Name
                IsDirectory = $isDirectory
                IsFile      = -not $isLink -and $child -is [IO.FileInfo]
            }
            if ($isDirectory -and -not $NoRecurse) { $pending.Push("$relative/$($child.Name)") }
        }
    }
}
