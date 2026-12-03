function Invoke-AvmCheckConvention {
    <#
    .SYNOPSIS
        Run convention checks against the resolved module.

    .DESCRIPTION
        Routes to the engine matching the module's ecosystem:

          - bicep      -> first-party layout, version, changelog, test-source,
                          compiled ARM, checked-in JSON, and workflow
                          checks
          - terraform  -> built-in AVM convention rules

        The ecosystem is determined by Get-AvmModuleContext from exact-root
        metadata, module sources, and monorepo signatures, with the -Ecosystem filter.
        Bicep workflows are required for modules with reserved test
        subscriptions in the root .reserved-test-subscriptions.json map
        and optional for other modules, including when the map is absent.
        Inspected workflows require powershell-yaml 0.4.12. Install it
        separately with Install-PSResource; invalid YAML fails the check.
        Bicep rules run in process as the packaged Pester suite under
        Resources/bicep/conventions, so Pester 5.5.0 or later must be
        installed. A rule that throws is reported as an error issue.

        Routed by the dispatcher: 'avm check convention'.

    .PARAMETER Path
        Working directory whose enclosing module to check. Defaults to
        the current location.

    .PARAMETER Ecosystem
        Force the ecosystem selector. Defaults to 'auto'.

    .PARAMETER AllowPathFallback
        When set, accept a PATH-resolved tool binary that self-reports the
        lock-pinned version.

    .PARAMETER Fix
        When set, rule primitives that declare a fix path apply it (e.g.
        renaming output.tf to outputs.tf, appending missing globs to
        .gitignore). Without -Fix the verb is check-only.

    .PARAMETER FixableOnly
        Evaluate only rules that declare a deterministic fix. Pre-commit uses
        this with -Fix; standalone checks and pr-check evaluate every rule.

    .PARAMETER SkipModuleVersionCheck
        Skip the PowerShell Gallery check that otherwise stops the command when a
        newer Avm.Authoring version is available. Writes a warning once.

    .OUTPUTS
        pscustomobject from the engine: Engine, Tool, ToolPath, ToolSource,
        Status, Issues.

    .EXAMPLE
        avm check convention

    .EXAMPLE
        Invoke-AvmCheckConvention -Path C:\repos\my-tf-module -Ecosystem terraform
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Position = 0)]
        [string] $Path = $PWD.Path,

        [ValidateSet('auto', 'bicep', 'terraform')]
        [string] $Ecosystem = 'auto',

        [switch] $AllowPathFallback,

        [switch] $Fix,

        [switch] $FixableOnly,

        [switch] $SkipModuleVersionCheck
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    Test-AvmModuleVersion -SkipModuleVersionCheck:$SkipModuleVersionCheck

    $context = Get-AvmModuleContextInternal -Path $Path -Ecosystem $Ecosystem

    switch ($context.Ecosystem) {
        'bicep' {
            Invoke-AvmBicepCheckConvention -Context $context -AllowPathFallback:$AllowPathFallback
        }
        'terraform' {
            Invoke-AvmTerraformCheckConvention `
                -Context $context `
                -AllowPathFallback:$AllowPathFallback `
                -Fix:$Fix `
                -FixableOnly:$FixableOnly
        }
        default {
            throw [AvmContextException]::new(
                "Cannot run convention check: unknown ecosystem '$($context.Ecosystem)'.")
        }
    }
}
