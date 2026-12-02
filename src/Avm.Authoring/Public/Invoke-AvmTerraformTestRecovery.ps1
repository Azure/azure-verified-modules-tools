function Invoke-AvmTerraformTestRecovery {
    <#
    .SYNOPSIS
        Resume Terraform E2E destruction from a persisted state file.

    .DESCRIPTION
        Verifies the exact recorded repository commit, module path, and example,
        reinitializes its Terraform backend with the current authenticated
        environment, and destroys the recorded example without rerunning source
        checks or apply. The state file contains no credentials. It is removed
        only after a successful destroy.

    .PARAMETER RepositoryRoot
        Exact repository checkout used for the interrupted E2E run.

    .PARAMETER StatePath
        Persisted Terraform E2E recovery JSON.

    .PARAMETER AllowPathFallback
        Allow a path-resolved Terraform binary with the pinned version.

    .PARAMETER SkipModuleVersionCheck
        Skip the installed Avm.Authoring version check.

    .OUTPUTS
        A recovery result with Status and StatePath.

    .EXAMPLE
        Invoke-AvmTerraformTestRecovery -RepositoryRoot . -StatePath recovery.json
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '',
        Justification = 'The internal implementation owns ShouldProcess and receives the caller preference.')]
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string] $RepositoryRoot,
        [Parameter(Mandatory)][string] $StatePath,
        [switch] $AllowPathFallback,
        [switch] $SkipModuleVersionCheck
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'
    Test-AvmModuleVersion -SkipModuleVersionCheck:$SkipModuleVersionCheck
    Invoke-AvmTerraformE2eRecoveryInternal -RepositoryRoot $RepositoryRoot `
        -StatePath $StatePath -AllowPathFallback:$AllowPathFallback `
        -WhatIf:$WhatIfPreference -Confirm:$false
}
