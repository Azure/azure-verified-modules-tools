function Set-AvmTerraformReleaseTags {
    <#
    .SYNOPSIS
        Create one guarded Terraform AVM monorepo release tag.

    .DESCRIPTION
        Revalidates the selected pull requests, release notes, module metadata,
        trusted publishing-only match, exact expected tag, and proposal
        identifier immediately before creating the annotated tag. Existing
        matching remote tags are reused without another mutation.

    .PARAMETER Root
        Existing Azure/avm repository root checked out at TargetCommit.

    .PARAMETER ModulePath
        Exact metadata-declared module root.

    .PARAMETER ExpectedTag
        Exact module-path-prefixed tag selected during release planning.

    .PARAMETER ExpectedProposalId
        SHA-256 identifier for the complete approved release proposal.

    .PARAMETER TargetCommit
        Full lowercase source commit SHA on main.

    .PARAMETER OnboardingModule
        Reviewed migration records, including protected test and release
        environment names. Pass the same records used during release planning;
        valid target metadata selects the exact publishing-only record.

    .PARAMETER WhatIf
        Revalidate and report the selected tag without mutating Git state.

    .PARAMETER SkipModuleVersionCheck
        Skip the PowerShell Gallery version check for source or offline callers.

    .OUTPUTS
        A release-tag result record.

    .EXAMPLE
        PS> Set-AvmTerraformReleaseTags -Root . -ModulePath 'tf/ptn/example-repo' -ExpectedTag 'tf/ptn/example-repo/0.1.4' -ExpectedProposalId $proposalId -TargetCommit $head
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
        [Parameter(Mandatory)] [string] $ExpectedProposalId,
        [Parameter(Mandatory)] [string] $TargetCommit,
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
