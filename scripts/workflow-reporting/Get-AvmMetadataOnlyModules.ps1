function Test-AvmWorkflowMetadataOnlyModules {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $ChangedFiles,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $ModulePaths,
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [ValidateSet('bicep', 'terraform')] [string] $Ecosystem,
        [Parameter(Mandatory)] [System.Management.Automation.PSModuleInfo] $Authoring,
        [Parameter(Mandatory)] [string] $BaseCommit,
        [Parameter(Mandatory)] [string] $HeadCommit
    )

    $selected = @(& $Authoring {
            param($Parameters)
            Test-AvmMetadataOnlyModule @Parameters
        } @{
            Root = $Root
            BaseCommit = $BaseCommit
            HeadCommit = $HeadCommit
            ChangedFiles = $ChangedFiles
            ModulePaths = $ModulePaths
            Ecosystem = $Ecosystem
            SkipModuleVersionCheck = $true
        })
    foreach ($path in $selected) {
        $result = & $Authoring {
            param($ModulePath, $Ecosystem)
            Test-AvmModuleMetadataTree -Path $ModulePath -Ecosystem $Ecosystem `
                -SkipModuleVersionCheck
        } (Join-Path $Root $path) $Ecosystem
        if ($result.Status -cne 'pass') {
            $issues = @($result.Issues | ForEach-Object {
                    "$($_.File): $($_.Message)"
                })
            $details = if ($issues.Count -gt 0) {
                $issues -join '; '
            }
            else {
                "the metadata check returned '$($result.Status)'"
            }
            throw "Metadata validation failed for '$path': $details"
        }
        Write-Host "Metadata validation passed for '$path'."
        $path
    }
}
