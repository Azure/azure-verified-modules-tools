function Get-AvmMetadataOnlyModules {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $ChangedFiles,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $ModulePaths
    )

    foreach ($modulePath in $ModulePaths) {
        $prefix = "$modulePath/"
        $files = @($ChangedFiles | Where-Object { $_.StartsWith($prefix, [StringComparison]::Ordinal) })
        if ($files.Count -gt 0 -and @($files | Where-Object {
                    -not $_.EndsWith('/metadata.json', [StringComparison]::Ordinal)
                }).Count -eq 0) {
            $modulePath
        }
    }
}

function Test-AvmWorkflowMetadataOnlyModules {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $ChangedFiles,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $ModulePaths,
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [ValidateSet('bicep', 'terraform')] [string] $Ecosystem,
        [Parameter(Mandatory)] [System.Management.Automation.PSModuleInfo] $Authoring
    )

    $selected = @(Get-AvmMetadataOnlyModules -ChangedFiles $ChangedFiles -ModulePaths $ModulePaths)
    foreach ($path in $selected) {
        $files = @($ChangedFiles | Where-Object { $_.StartsWith("$path/", [StringComparison]::Ordinal) })
        $result = & $Authoring {
            param($ModulePath, $Ecosystem, $Root, $Files)
            $context = Get-AvmModuleContextInternal -Path $ModulePath -Ecosystem $Ecosystem
            $scopes = @(Get-AvmMetadataScope -Context $context)
            foreach ($file in $Files) {
                $directory = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath((Join-Path $Root $file)))
                if (@($scopes | Where-Object { $_.Path -ceq $directory }).Count -ne 1) {
                    return $null
                }
                if (-not (Test-Path -LiteralPath (Join-Path $Root $file) -PathType Leaf)) {
                    throw "Changed metadata file '$file' is missing."
                }
            }
            Test-AvmMetadataModules -Context $context
        } (Join-Path $Root $path) $Ecosystem $Root $files
        if ($null -eq $result) { continue }
        if ($result.Status -cne 'pass') {
            $details = @($result.Issues | ForEach-Object { "$($_.File): $($_.Message)" }) -join '; '
            throw "Metadata validation failed for '$path': $details"
        }
        Write-Host "Metadata validation passed for '$path'."
        $path
    }
}
