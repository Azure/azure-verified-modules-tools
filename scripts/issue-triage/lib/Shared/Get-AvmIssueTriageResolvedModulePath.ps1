#Requires -Version 7.4

function Get-AvmIssueTriageResolvedModulePath {
    <#
    .SYNOPSIS
        Read a validated top-level module path from module-scope.json, or an empty string.
    .PARAMETER OutputDirectory
        Directory that holds module-scope.json.
    .EXAMPLE
        Get-AvmIssueTriageResolvedModulePath -OutputDirectory /tmp/gh-aw/agent
    .OUTPUTS
        String with the module path, or an empty string when the scope is unresolved or invalid.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [string] $OutputDirectory)

    $scope = Read-AvmIssueTriageJsonFile -Path (Join-Path -Path $OutputDirectory -ChildPath 'module-scope.json')
    if ($scope -isnot [Collections.IDictionary] -or $scope['resolved'] -isnot [bool] -or -not $scope['resolved']) { return '' }
    $path = $scope['module_path']
    if ($path -is [string] -and $path -cmatch '^avm/(res|ptn|utl)/[a-z0-9-]+/[a-z0-9-]+$') { return $path }
    return ''
}
