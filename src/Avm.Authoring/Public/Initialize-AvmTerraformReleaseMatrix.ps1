function Initialize-AvmTerraformReleaseMatrix {
    <#
    .SYNOPSIS
        Build the guarded release matrix for Terraform AVM monorepo modules.

    .DESCRIPTION
        Validates the Azure/avm checkout, resolves module identity from root
        metadata, and derives releases from merged pull requests since each
        module's latest canonical monorepo tag. Exactly one major, minor, or
        patch label selects the bump. Conventional-commit titles and
        module-scoped release-note files provide the release notes. Every
        request requires exactly one matching trusted publishing-only record.
        Matching existing target tags are retained as resumable requests.

    .PARAMETER Root
        Existing Azure/avm repository root checked out at TargetCommit.

    .PARAMETER TargetCommit
        Full lowercase source commit SHA on main.

    .PARAMETER ModulePath
        Optional exact module path. Omit to inspect all metadata-declared modules.

    .PARAMETER OnboardingModule
        Reviewed identity records with ModuleId, ModulePath, Repository,
        Environment, and ReleaseEnvironment.
        The Registry address is derived from the validated repository. Valid
        target metadata selects the exact matching publishing-only record.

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
        [AllowEmptyCollection()][object[]] $OnboardingModule = @(),
        [switch] $SkipModuleVersionCheck
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'
    Test-AvmModuleVersion -SkipModuleVersionCheck:$SkipModuleVersionCheck
    return Get-AvmTerraformReleasePlanInternal -Root $Root `
        -TargetCommit $TargetCommit -ModulePath $ModulePath `
        -OnboardingModule $OnboardingModule
}
