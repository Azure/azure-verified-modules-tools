function Initialize-AvmTerraformReleaseMatrix {
    <#
    .SYNOPSIS
        Build the guarded release matrix for Terraform AVM monorepo modules.

    .DESCRIPTION
        Validates the Azure/avm checkout and source commits, resolves module
        identity from root metadata at the target and base commits, and returns
        release requests using the shared Bicep model: version.json supplies
        MAJOR.MINOR, tags supply the next PATCH, and CHANGELOG.md documents the
        exact target version. Trusted onboarding records are used only when a
        base commit predates module metadata. Matching existing target tags are
        retained as resumable requests.

    .PARAMETER Root
        Existing Azure/avm repository root checked out at TargetCommit.

    .PARAMETER TargetCommit
        Full lowercase source commit SHA on main.

    .PARAMETER BaseCommit
        Full lowercase ancestor SHA used to isolate release requests.

    .PARAMETER OnboardingModule
        Reviewed migration records with ModuleId, ModulePath, Repository and
        RegistryAddress. Used only when the base commit has no module metadata.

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
        [AllowEmptyCollection()][object[]] $OnboardingModule = @(),
        [switch] $SkipModuleVersionCheck
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'
    Test-AvmModuleVersion -SkipModuleVersionCheck:$SkipModuleVersionCheck
    return Get-AvmTerraformReleasePlanInternal -Root $Root `
        -TargetCommit $TargetCommit -BaseCommit $BaseCommit -OnboardingModule $OnboardingModule
}
