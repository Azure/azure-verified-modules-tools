function Initialize-AvmTerraformReleaseMatrix {
    <#
    .SYNOPSIS
        Build the guarded release matrix for Terraform AVM monorepo modules.

    .DESCRIPTION
        Validates the Azure/avm checkout, resolves module identity from root
        metadata, and derives releases from merged pull requests since each
        module's latest canonical monorepo tag. Exactly one major, minor, or
        patch label selects the bump. Temporarily, major increments the minor
        version. Malformed version tags are warned about and ignored. A canonical
        version outside the supported range, an unverified baseline, or an
        out-of-order tag blocks the module. A tag with no net module change since
        its predecessor blocks the module unless it matches a reviewed import.
        Fleet planning warns and continues.
        A module whose latest valid tag points at the target has no new release.
        Fleet planning warns and skips changes above a v1+ baseline.
        Explicit requests to release changes above a v1+ baseline fail.
        Conventional-commit titles and optional Additional Release Notes
        sections provide the release notes.

    .PARAMETER Root
        Existing Azure/avm repository root checked out at TargetCommit.

    .PARAMETER TargetCommit
        Full lowercase source commit SHA on main.

    .PARAMETER ModulePath
        Optional exact module path. Omit to inspect all metadata-declared modules.

    .PARAMETER SkipModuleVersionCheck
        Skip the PowerShell Gallery version check for source or offline callers.

    .OUTPUTS
        An array of module release plan records.

    .EXAMPLE
        PS> Initialize-AvmTerraformReleaseMatrix -Root . -TargetCommit $head
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $TargetCommit,
        [AllowEmptyString()] [string] $ModulePath = '',
        [switch] $SkipModuleVersionCheck
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'
    Test-AvmModuleVersion -SkipModuleVersionCheck:$SkipModuleVersionCheck
    return Get-AvmTerraformReleasePlanInternal -Root $Root `
        -TargetCommit $TargetCommit -ModulePath $ModulePath
}
