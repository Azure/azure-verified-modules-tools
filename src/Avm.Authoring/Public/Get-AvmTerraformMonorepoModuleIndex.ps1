function Get-AvmTerraformMonorepoModuleIndex {
    <#
    .SYNOPSIS
        Derive validated Terraform monorepo module identity from metadata.

    .DESCRIPTION
        Reads root metadata.json files under an Azure/avm tf tree and returns the
        validated ModuleId, ModulePath, Repository and RegistryAddress for each
        module. The path is derived from the metadata file location. Each entry
        is validated independently; workflow consumers select exact roots.

    .PARAMETER RepositoryRoot
        Azure/avm repository root containing the tf directory.

    .PARAMETER SkipModuleVersionCheck
        Skip the PowerShell Gallery version check for source or offline callers.

    .OUTPUTS
        pscustomobject[] with module identity and source-path fields.

    .EXAMPLE
        PS> Get-AvmTerraformMonorepoModuleIndex -RepositoryRoot . -SkipModuleVersionCheck
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)]
        [string] $RepositoryRoot,

        [switch] $SkipModuleVersionCheck
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    Test-AvmModuleVersion -SkipModuleVersionCheck:$SkipModuleVersionCheck
    return Get-AvmTerraformMonorepoIndex -RepositoryRoot $RepositoryRoot
}
