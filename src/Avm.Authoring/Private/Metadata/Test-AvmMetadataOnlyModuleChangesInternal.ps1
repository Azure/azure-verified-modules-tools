function Test-AvmMetadataOnlyJsonInternal {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [string] $BaseJson,
        [Parameter(Mandatory)] [string] $HeadJson,
        [Parameter(Mandatory)] [ValidateSet('bicep', 'terraform')] [string] $Ecosystem
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $base = ConvertFrom-Json -InputObject $BaseJson -AsHashtable
    $head = ConvertFrom-Json -InputObject $HeadJson -AsHashtable
    $fields = @('telemetryIdPrefix', 'moduleDisplayName', 'moduleDescription')
    if ($Ecosystem -eq 'terraform') {
        $fields += @('moduleId', 'repository')
    }
    foreach ($field in $fields) {
        $baseHasField = $base.Contains($field)
        $headHasField = $head.Contains($field)
        if ($baseHasField -ne $headHasField) { return $false }
        if ($baseHasField -and
            (ConvertTo-Json -InputObject $base[$field] -Depth 100 -Compress) -cne
            (ConvertTo-Json -InputObject $head[$field] -Depth 100 -Compress)) {
            return $false
        }
    }
    return $true
}

function Read-AvmMetadataAtCommitInternal {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $Commit,
        [Parameter(Mandatory)] [string] $Path
    )

    $result = Invoke-AvmReleaseGit -Root $Root `
        -Arguments @('show', "${Commit}:$Path") -AllowFailure
    if ($result.ExitCode -ne 0) { return $null }
    return $result.StdOut
}

function Test-AvmMetadataOnlyModuleChangesInternal {
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [ValidatePattern('^[0-9a-f]{40}$')] [string] $BaseCommit,
        [Parameter(Mandatory)] [ValidatePattern('^[0-9a-f]{40}$')] [string] $HeadCommit,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $ChangedFiles,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $ModulePaths,
        [Parameter(Mandatory)] [ValidateSet('bicep', 'terraform')] [string] $Ecosystem,
        [switch] $SkipScopeValidation
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    foreach ($modulePath in $ModulePaths) {
        $prefix = "$modulePath/"
        $files = @($ChangedFiles | Where-Object {
                $_.StartsWith($prefix, [StringComparison]::Ordinal)
            })
        if ($files.Count -eq 0 -or @($files | Where-Object {
                    -not $_.EndsWith('/metadata.json', [StringComparison]::Ordinal)
                }).Count -gt 0) {
            continue
        }

        $scopes = @()
        if (-not $SkipScopeValidation) {
            $context = Get-AvmModuleContextInternal `
                -Path (Join-Path $Root $modulePath) -Ecosystem $Ecosystem
            $scopes = @(Get-AvmMetadataScope -Context $context)
        }
        $metadataOnly = $true
        foreach ($file in $files) {
            if ($SkipScopeValidation -and @($file -split '/' | Where-Object {
                        $_.StartsWith('.') -or $_ -ceq 'node_modules'
                    }).Count -gt 0) {
                $metadataOnly = $false
                break
            }
            if (-not $SkipScopeValidation) {
                $fullPath = [IO.Path]::GetFullPath((Join-Path $Root $file))
                if (@($scopes | Where-Object {
                            [IO.Path]::GetFullPath($_.Path) -ceq
                            [IO.Path]::GetDirectoryName($fullPath)
                        }).Count -ne 1) {
                    $metadataOnly = $false
                    break
                }
            }

            $baseJson = Read-AvmMetadataAtCommitInternal `
                -Root $Root -Commit $BaseCommit -Path $file
            if ($null -eq $baseJson) {
                $metadataOnly = $false
                break
            }
            $headJson = Read-AvmMetadataAtCommitInternal `
                -Root $Root -Commit $HeadCommit -Path $file
            if ($null -eq $headJson) {
                throw [System.IO.InvalidDataException]::new(
                    "Changed metadata file '$file' is missing at the head commit.")
            }
            if (-not (Test-AvmMetadataOnlyJsonInternal `
                        -BaseJson $baseJson -HeadJson $headJson -Ecosystem $Ecosystem)) {
                $metadataOnly = $false
                break
            }
        }
        if ($metadataOnly) { $modulePath }
    }
}
