function Initialize-AvmTerraformReleaseMatrix {
    <#
    .SYNOPSIS
        Build the guarded release matrix for Terraform AVM monorepo modules.

    .DESCRIPTION
        Validates the Azure/avm checkout and source commits, maps changed
        changelogs through tf/module-map.json, and returns reviewed stable SemVer
        release requests. Historical or already-tagged versions are omitted.

    .PARAMETER Root
        Existing Azure/avm repository root checked out at TargetCommit.

    .PARAMETER TargetCommit
        Full lowercase source commit SHA on main.

    .PARAMETER BaseCommit
        Full lowercase ancestor SHA used to isolate release requests.

    .PARAMETER SkipModuleVersionCheck
        Skip the PowerShell Gallery version check for source or offline callers.

    .OUTPUTS
        An array of module release plan records.

    .EXAMPLE
        PS> Initialize-AvmTerraformReleaseMatrix -Root . -BaseCommit $base -TargetCommit $head
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $TargetCommit,
        [Parameter(Mandatory)] [string] $BaseCommit,
        [switch] $SkipModuleVersionCheck
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'
    Test-AvmModuleVersion -SkipModuleVersionCheck:$SkipModuleVersionCheck
    return Get-AvmTerraformReleasePlanInternal -Root $Root `
        -TargetCommit $TargetCommit -BaseCommit $BaseCommit
}
