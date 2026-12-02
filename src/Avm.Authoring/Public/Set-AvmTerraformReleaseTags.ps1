function Set-AvmTerraformReleaseTags {
    <#
    .SYNOPSIS
        Create one guarded Terraform AVM monorepo release tag.

    .DESCRIPTION
        Revalidates the selected changelog request, module metadata, source
        commits, and exact expected tag immediately before creating the tag.
        Existing matching remote tags are reused without another mutation.

    .PARAMETER Root
        Existing Azure/avm repository root checked out at TargetCommit.

    .PARAMETER ModulePath
        Exact metadata-declared module root.

    .PARAMETER ExpectedTag
        Exact module-path-prefixed tag selected during release planning.

    .PARAMETER TargetCommit
        Full lowercase source commit SHA on main.

    .PARAMETER BaseCommit
        Full lowercase ancestor SHA used to select the request.

    .PARAMETER OnboardingModule
        Reviewed migration records used when the base commit predates metadata.
        Pass the same records used during release planning.

    .PARAMETER WhatIf
        Revalidate and report the selected tag without mutating Git state.

    .PARAMETER SkipModuleVersionCheck
        Skip the PowerShell Gallery version check for source or offline callers.

    .OUTPUTS
        A release-tag result record.

    .EXAMPLE
        PS> Set-AvmTerraformReleaseTags -Root . -ModulePath 'tf/ptn/example-repo' -ExpectedTag 'tf/ptn/example-repo/v0.1.4' -BaseCommit $base -TargetCommit $head
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '',
        Justification = 'The implementation owns remote tag mutation and receives the caller WhatIf preference.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '',
        Justification = 'The command returns all selected tag state for workflow compatibility.')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $ExpectedTag,
        [Parameter(Mandatory)] [string] $TargetCommit,
        [Parameter(Mandatory)] [string] $BaseCommit,
        [AllowEmptyCollection()][object[]] $OnboardingModule = @(),
        [switch] $SkipModuleVersionCheck
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'
    Test-AvmModuleVersion -SkipModuleVersionCheck:$SkipModuleVersionCheck
    $parameters = @{} + $PSBoundParameters
    $null = $parameters.Remove('SkipModuleVersionCheck')
    return Set-AvmTerraformReleaseTagsInternal @parameters
}
