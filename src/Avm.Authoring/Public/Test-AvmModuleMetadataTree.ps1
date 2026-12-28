function Test-AvmModuleMetadataTree {
    <#
    .SYNOPSIS
        Validate every metadata scope in an AVM module.

    .DESCRIPTION
        Resolves a Bicep or Terraform module context and runs the native metadata
        assertion suite for its root and recognized child metadata scopes.
        The command is read-only and requires no tools beyond the authoring
        module's packaged metadata validators.

    .PARAMETER Path
        Module root to validate.

    .PARAMETER Ecosystem
        Force the Bicep or Terraform module ecosystem.

    .PARAMETER SkipModuleVersionCheck
        Skip the standard installed-module version check for source or offline callers.

    .OUTPUTS
        A result with Status and aggregated metadata Issues.

    .EXAMPLE
        Test-AvmModuleMetadataTree -Path . -Ecosystem terraform -SkipModuleVersionCheck

    .EXAMPLE
        Test-AvmModuleMetadataTree -Path avm/res/storage/storage-account -Ecosystem bicep
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Position = 0)]
        [string] $Path = $PWD.Path,

        [Parameter(Mandatory)]
        [ValidateSet('bicep', 'terraform')]
        [string] $Ecosystem,

        [switch] $SkipModuleVersionCheck
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'
    Test-AvmModuleVersion -SkipModuleVersionCheck:$SkipModuleVersionCheck
    $context = Get-AvmModuleContextInternal -Path $Path -Ecosystem $Ecosystem
    return Test-AvmMetadataModules -Context $context
}
