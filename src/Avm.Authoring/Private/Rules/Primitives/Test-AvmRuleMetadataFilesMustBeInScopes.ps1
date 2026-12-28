function Test-AvmRuleMetadataFilesMustBeInScopes {
    <#
    .SYNOPSIS
        Assert that metadata.json files exist only in AVM metadata scopes.

    .DESCRIPTION
        Enumerates authored metadata.json files and compares each parent with
        the scopes returned by Get-AvmMetadataScope. Generated and hidden
        directories are excluded by the shared directory walker.

    .PARAMETER Rule
        AvmRule pscustomobject declaring the metadata location invariant.

    .PARAMETER TargetRoot
        Absolute module or monorepo root to inspect.

    .PARAMETER Context
        Bicep or Terraform module context used to discover valid scopes.

    .OUTPUTS
        A pscustomobject with Status, Issues, and FilesChanged.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseSingularNouns', '',
        Justification = 'The function name matches the registered convention rule identifier.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] $Rule,
        [Parameter(Mandatory)] [string] $TargetRoot,
        [Parameter(Mandatory)] $Context
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $allowed = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($scope in @(Get-AvmMetadataScope `
                -Context $Context -IncludeModuleDirectories:($Context.Ecosystem -eq 'bicep'))) {
        $null = $allowed.Add([IO.Path]::GetFullPath($scope.Path))
    }

    $directories = [Collections.Generic.List[object]]::new()
    $directories.Add((Get-Item -LiteralPath $TargetRoot -Force))
    foreach ($directory in @(Get-AvmDescendantDirectory -Root $TargetRoot)) {
        $directories.Add($directory)
    }

    $issues = [Collections.Generic.List[object]]::new()
    foreach ($directory in $directories) {
        foreach ($file in @(Get-ChildItem -LiteralPath $directory.FullName `
                    -File -Filter 'metadata.json' -Force -ErrorAction SilentlyContinue |
                    Where-Object Name -CEQ 'metadata.json')) {
            if ($allowed.Contains([IO.Path]::GetFullPath($file.DirectoryName))) {
                continue
            }
            $relative = [IO.Path]::GetRelativePath(
                [IO.Path]::GetFullPath($TargetRoot),
                [IO.Path]::GetFullPath($file.FullName)).Replace('\', '/')
            $issues.Add([pscustomobject][ordered]@{
                    File     = $relative
                    Line     = 0
                    Column   = 0
                    Severity = $Rule.Severity
                    Code     = $Rule.Id
                    Message  = "File '$relative' is not in an AVM metadata scope; delete or move it."
                })
        }
    }

    return [pscustomobject][ordered]@{
        Status       = if ($issues.Count -gt 0) { 'fail' } else { 'pass' }
        Issues       = $issues.ToArray()
        FilesChanged = 0
    }
}
