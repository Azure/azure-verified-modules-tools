function Get-AvmModuleContext {
    <#
    .SYNOPSIS
        Classify a directory as a Bicep or Terraform module/monorepo context.

    .DESCRIPTION
        Treats -Path (default $PWD) as the authoritative module root and
        returns a context object the rest of the CLI consumes. Parent
        directories are never searched for module context.

        Resolution order (highest precedence first):
          1. Validated monorepo module metadata at the authoritative root.
          2. Direct *.tf or *.bicep module source at that root.
          3. An exact monorepo-root signature: tf/{res,ptn,utl} for Terraform,
             or bicepconfig.json plus avm/{res,ptn,utl} for Bicep.

        Terraform tf/... roots declared by metadata in an ancestor repository are
        classified as terraform-monorepo-module. Other Terraform roots
        containing terraform.tf are classified as terraform-module-repo; direct
        Terraform source roots without terraform.tf are terraform-module-path.
        Terraform monorepo roots are terraform-monorepo. Direct Bicep source
        roots are bicep-module.
        Convention folders such as tests, examples and modules do not
        participate in detection.

        The authoritative path and its full ancestor chain are rejected when
        any segment is a known nested or administrative folder, so source files
        inside them cannot become an accidental module root. This deliberately
        also rejects checkout paths whose higher ancestors use a reserved name.
        When both direct ecosystems are present, automatic detection throws and
        an explicit -Ecosystem selection is required.

        Throws AvmContextException when nothing matches, or when an
        explicit -Ecosystem value conflicts with what was detected.

    .PARAMETER Path
        Authoritative module root. Defaults to the current location. This is
        the canonical --module override.

    .PARAMETER Ecosystem
        Force the ecosystem instead of auto-detecting. One of 'auto',
        '        bicep' or 'terraform'. Defaults to 'auto'. Explicit selection resolves
        mixed module or monorepo signatures only when a matching exact-root
        signature exists.

    .PARAMETER Json
        Emit the result as a JSON document instead of a pscustomobject.

    .PARAMETER SkipModuleVersionCheck
        Skip the PowerShell Gallery check that otherwise stops the command when a
        newer Avm.Authoring version is available. Writes a warning once.

    .OUTPUTS
        pscustomobject with Kind, Root, Ecosystem, Scope, Owner.

    .EXAMPLE
        PS> Get-AvmModuleContext

    .EXAMPLE
        PS> avm context --ecosystem terraform ./my-module

    .EXAMPLE
        PS> avm context --json
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Position = 0)]
        [string] $Path,

        [ValidateSet('auto', 'bicep', 'terraform')]
        [string] $Ecosystem = 'auto',

        [switch] $Json,

        [switch] $SkipModuleVersionCheck
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    Test-AvmModuleVersion -SkipModuleVersionCheck:$SkipModuleVersionCheck

    if (-not $Path) {
        $Path = (Get-Location).ProviderPath
    }

    $ctx = Get-AvmModuleContextInternal -Path $Path -Ecosystem $Ecosystem

    if ($Json) {
        $ctx | ConvertTo-Json -Depth 3
    }
    else {
        $ctx
    }
}
