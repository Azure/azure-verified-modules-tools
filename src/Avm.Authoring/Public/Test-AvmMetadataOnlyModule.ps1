function Test-AvmMetadataOnlyModule {
    <#
    .SYNOPSIS
        Select modules whose net metadata changes do not require generated-file checks.

    .DESCRIPTION
        Compares changed metadata.json files between two Git commits. A module is
        selected only when every changed file in that module is an existing
        metadata scope and none of the fields consumed by generated module files
        changed. Formatting and unrelated metadata fields do not prevent the
        shortcut. Newly added metadata files do not qualify, while a metadata
        file missing from the head commit fails explicitly.

    .PARAMETER Root
        Repository root containing the selected module paths and Git history.

    .PARAMETER BaseCommit
        Full commit SHA containing the previous metadata content.

    .PARAMETER HeadCommit
        Full commit SHA containing the proposed metadata content.

    .PARAMETER ChangedFiles
        Repository-relative paths changed between the two commits.

    .PARAMETER ModulePaths
        Repository-relative module roots eligible for metadata-only routing.

    .PARAMETER Ecosystem
        Module ecosystem whose metadata contract should be applied.

    .PARAMETER SkipModuleVersionCheck
        Skip the PowerShell Gallery check for source or offline callers.

    .OUTPUTS
        String module paths qualifying for metadata-only routing.

    .EXAMPLE
        Test-AvmMetadataOnlyModule -Root . -BaseCommit $base -HeadCommit $head `
            -ChangedFiles @('tf/ptn/example/metadata.json') `
            -ModulePaths @('tf/ptn/example') -Ecosystem terraform

    .EXAMPLE
        Test-AvmMetadataOnlyModule -Root . -BaseCommit $base -HeadCommit $head `
            -ChangedFiles @('avm/res/storage/account/metadata.json') `
            -ModulePaths @('avm/res/storage/account') -Ecosystem bicep
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [ValidatePattern('^[0-9a-f]{40}$')] [string] $BaseCommit,
        [Parameter(Mandatory)] [ValidatePattern('^[0-9a-f]{40}$')] [string] $HeadCommit,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $ChangedFiles,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $ModulePaths,
        [Parameter(Mandatory)] [ValidateSet('bicep', 'terraform')] [string] $Ecosystem,
        [switch] $SkipModuleVersionCheck
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'
    Test-AvmModuleVersion -SkipModuleVersionCheck:$SkipModuleVersionCheck
    return Test-AvmMetadataOnlyModuleChangesInternal -Root $Root `
        -BaseCommit $BaseCommit -HeadCommit $HeadCommit -ChangedFiles $ChangedFiles `
        -ModulePaths $ModulePaths -Ecosystem $Ecosystem
}
