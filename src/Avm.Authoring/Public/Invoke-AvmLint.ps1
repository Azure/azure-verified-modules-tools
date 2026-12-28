function Invoke-AvmLint {
    <#
    .SYNOPSIS
        Lint all source files in the resolved module under $Path.

    .DESCRIPTION
        Routes to the engine matching the module's ecosystem:

          - bicep      -> Invoke-AvmBicepTest     (build and lint each Bicep file)
          - terraform  -> Invoke-AvmTerraformLint (AVM tflint rulesets, per scope)

        The ecosystem is determined by Get-AvmModuleContext from exact-root
        metadata, module sources, and monorepo signatures, with the -Ecosystem filter.

        Returns an envelope with structured Issue records; callers should
        treat Status='fail' as a failed lint pass.

        Terraform findings at the failure threshold are also logged as
        source-linked errors when lint completes, before subsequent composition
        steps. The default threshold includes warnings and errors. This changes
        presentation only: Issue severity and the returned result stay intact.
        Advisory AVM notices remain warnings below the threshold, and final
        dispatcher output does not repeat findings already presented by lint.

        Routed by the dispatcher: 'avm lint'.

    .PARAMETER Path
        Working directory whose enclosing module to lint. Defaults to the
        current location.

    .PARAMETER Ecosystem
        Force the ecosystem selector. Defaults to 'auto'.

    .PARAMETER AllowPathFallback
        When set, accept a PATH-resolved tool binary that self-reports the
        lock-pinned version.

    .PARAMETER ThrottleLimit
        Maximum number of independent Terraform scopes to process at once.
        Defaults to four. Bicep lint currently ignores this value.

    .PARAMETER SkipModuleVersionCheck
        Skip the PowerShell Gallery check that otherwise stops the command when a
        newer Avm.Authoring version is available. Writes a warning once.

    .OUTPUTS
        pscustomobject from the engine: Engine, Tool, ToolPath, ToolSource,
        Status, FilesProcessed, Issues.

    .EXAMPLE
        avm lint

    .EXAMPLE
        Invoke-AvmLint -Path C:\repos\my-module -Ecosystem bicep
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Position = 0)]
        [string] $Path = $PWD.Path,

        [ValidateSet('auto', 'bicep', 'terraform')]
        [string] $Ecosystem = 'auto',

        [switch] $AllowPathFallback,

        [ValidateRange(1, 32)]
        [int] $ThrottleLimit = 4,

        [switch] $SkipModuleVersionCheck
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    Test-AvmModuleVersion -SkipModuleVersionCheck:$SkipModuleVersionCheck | Out-Null

    $context = Get-AvmModuleContextInternal -Path $Path -Ecosystem $Ecosystem
    Write-AvmLog ("lint: module root = {0}; ecosystem = {1}" -f $context.Root, $context.Ecosystem) -Level Verbose | Out-Null
    Write-AvmLog ("lint: running {0} lint engine" -f $context.Ecosystem) -Level Info | Out-Null

    switch ($context.Ecosystem) {
        'bicep' {
            Invoke-AvmBicepTest -Context $context -AllowPathFallback:$AllowPathFallback
        }
        'terraform' {
            Invoke-AvmTerraformLint `
                -Context $context `
                -AllowPathFallback:$AllowPathFallback `
                -ThrottleLimit $ThrottleLimit
        }
        default {
            throw [AvmContextException]::new(
                "Cannot lint: unknown ecosystem '$($context.Ecosystem)'.")
        }
    }
}
