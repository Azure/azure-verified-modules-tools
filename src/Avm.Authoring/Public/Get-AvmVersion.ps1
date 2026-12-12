function Get-AvmVersion {
    <#
    .SYNOPSIS
        Reports the running Avm.Authoring module version and host runtime.

    .DESCRIPTION
        Emits a single pscustomobject covering the module identity, the running
        PowerShell version and edition, the detected OS, and the process
        architecture. Warns when a newer module version is available without
        preventing version reporting.

    .PARAMETER SkipModuleVersionCheck
        Skip the PowerShell Gallery lookup that warns when a newer Avm.Authoring
        version is available. Writes a warning once.

    .EXAMPLE
        PS> Get-AvmVersion
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [switch] $SkipModuleVersionCheck
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $module = Get-Module -Name 'Avm.Authoring' |
        Sort-Object Version -Descending |
        Select-Object -First 1
    if (-not $module) {
        $module = Get-Module -Name 'Avm.Authoring' -ListAvailable |
            Sort-Object Version -Descending |
            Select-Object -First 1
    }

    $hasHarnessRunId = -not [string]::IsNullOrWhiteSpace($env:AVM_TEST_RUN_ID)
    $autoSkipSourceVersionLookup = (
        -not $hasHarnessRunId -and
        -not $SkipModuleVersionCheck -and
        $null -ne $module -and
        $module.Version -eq [version]'0.0.0'
    )
    if ($autoSkipSourceVersionLookup) {
        Write-AvmLog 'module version check: skipping repository lookup for source-loaded Avm.Authoring (0.0.0).' -Level Verbose | Out-Null
    }

    $versionCheckArguments = @{
        SkipModuleVersionCheck = ($SkipModuleVersionCheck -or $autoSkipSourceVersionLookup)
        WarnOnly               = $true
    }
    if ($autoSkipSourceVersionLookup) {
        $versionCheckArguments.SuppressSkipWarning = $true
    }
    Test-AvmModuleVersion @versionCheckArguments

    $privateData = Get-AvmPropertyValue -InputObject $module -Name 'PrivateData'
    $psData = Get-AvmPropertyValue -InputObject $privateData -Name 'PSData'
    $prerelease = [string](Get-AvmPropertyValue -InputObject $psData -Name 'Prerelease')
    if ([string]::IsNullOrWhiteSpace($prerelease)) {
        $prerelease = $null
    }

    $os = if ($IsWindows) { 'windows' } elseif ($IsLinux) { 'linux' } elseif ($IsMacOS) { 'macos' } else { 'unknown' }
    $moduleVersion = Get-AvmPropertyValue -InputObject $module -Name 'Version'

    [pscustomobject][ordered]@{
        Module       = 'Avm.Authoring'
        Version      = if ($null -ne $moduleVersion) { $moduleVersion.ToString() } else { 'unknown' }
        Prerelease   = $prerelease
        PSVersion    = $PSVersionTable.PSVersion.ToString()
        PSEdition    = [string]$PSVersionTable.PSEdition
        OS           = $os
        Architecture = [System.Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString().ToLowerInvariant()
    }
}
