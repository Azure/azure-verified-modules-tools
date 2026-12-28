function Assert-AvmReleaseChangelog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $Version
    )

    $context = "CHANGELOG.md for $ModulePath release $Version"
    $path = Resolve-AvmReleasePath -Root $Root -RelativePath $ModulePath
    try {
        $data = Get-AvmReleaseVersionInput -Scope @{
            Path               = $path
            ModuleRelativePath = $ModulePath
        }
    }
    catch [IO.IOException], [UnauthorizedAccessException], [Text.DecoderFallbackException],
    [Management.Automation.CommandNotFoundException],
    [Management.Automation.ItemNotFoundException] {
        throw [InvalidOperationException]::new(
            "${context}: cannot read changelog data: $($_.Exception.Message)",
            $_.Exception)
    }
    if ($null -eq $data -or $data.VersionError) {
        throw [ArgumentException]::new(
            "${context}: cannot inspect valid version.json data.")
    }
    if ($data.ChangelogFiles.Count -ne 1 -or
        $data.ChangelogFiles[0].Name -cne 'CHANGELOG.md' -or
        $data.ChangelogFiles[0].PSIsContainer -or
        ($data.ChangelogFiles[0].Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw [ArgumentException]::new(
            "${context}: a regular exact-case changelog file is required.")
    }
    if ($data.ChangelogError) {
        throw [ArgumentException]::new(
            "${context}: changelog is unreadable as UTF-8: $($data.ChangelogError)")
    }
    if (@($data.Headings | Where-Object { $null -eq $_.Version }).Count -gt 0) {
        throw [ArgumentException]::new(
            "${context}: release headings must use '## MAJOR.MINOR.PATCH'.")
    }
    $heading = "^## $([regex]::Escape($Version))\s*$"
    $releases = @($data.Versions | Where-Object { $_.Text -cmatch $heading })
    if ($releases.Count -ne 1) {
        throw [ArgumentException]::new(
            "${context}: exactly one expected-version section is required.")
    }
    $sections = $releases[0].Sections
    foreach ($section in $sections) {
        $content = @($section.Content | Where-Object {
                -not [string]::IsNullOrWhiteSpace($_)
            })
        if ($section.Positions.Count -ne 1 -or
            $content.Count -eq 0) {
            throw [ArgumentException]::new(
                "${context}: exactly one nonempty '$($section.Name)' section is required.")
        }
    }
    if ($sections[0].Positions[0] -ge $sections[1].Positions[0]) {
        throw [ArgumentException]::new(
            "${context}: Changes must precede Breaking Changes.")
    }
}
