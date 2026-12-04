function Resolve-AvmTerraformPublicationModuleIds {
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)] [object] $RepositoryConfig,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $TerraformModule,
        [AllowEmptyString()] [string] $Requested = 'All'
    )

    $ids = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($group in @($RepositoryConfig.repositoryGroups)) {
        if ($group.PSObject.Properties['migration']) {
            $null = $ids.Add([string]$group.migration.moduleId)
        }
    }
    foreach ($module in @($TerraformModule)) {
        $null = $ids.Add([string]$module.ModuleId)
    }
    if ([string]::IsNullOrWhiteSpace($Requested) -or $Requested -ieq 'All') {
        return @($ids | Sort-Object)
    }
    $selected = @(
        $Requested -split ',' | ForEach-Object { $_.Trim() } |
            Where-Object { $_ } | Select-Object -Unique
    )
    $unknown = @($selected | Where-Object { -not $ids.Contains($_) })
    if ($unknown.Count -gt 0) {
        throw [InvalidOperationException]::new(
            "The requested modules have no trusted metadata or migration mapping: $($unknown -join ', ').")
    }
    return @($ids | Where-Object { $_ -cin $selected } | Sort-Object)
}

function Assert-AvmTerraformSourcePublicationTag {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $SourceTag,
        [Parameter(Mandatory)] [string] $SourceType,
        [AllowEmptyCollection()] [string[]] $TargetTags = @()
    )

    if (@($TargetTags).Count -eq 0 -and $SourceType -cne 'tag') {
        throw [InvalidOperationException]::new(
            "New source release tag '$SourceTag' must be an annotated provenance tag.")
    }
}

function Assert-AvmTerraformPublicationPolicyFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $SourcePath,
        [Parameter(Mandatory)] [string] $TargetRoot,
        [Parameter(Mandatory)] [string] $TargetPath,
        [string] $ExportRoot
    )

    $sourceBytes = [IO.File]::ReadAllBytes($SourcePath)
    foreach ($root in @($TargetRoot) + @(
            if (-not [string]::IsNullOrWhiteSpace($ExportRoot)) { $ExportRoot }
        )) {
        $target = Join-Path $root $TargetPath
        if (-not (Test-Path -LiteralPath $target -PathType Leaf)) { continue }
        $targetBytes = [IO.File]::ReadAllBytes($target)
        if ($sourceBytes.Length -ne $targetBytes.Length -or
            -not [Linq.Enumerable]::SequenceEqual($sourceBytes, $targetBytes)) {
            throw [InvalidOperationException]::new(
                "Publishing file '$TargetPath' differs from the reviewed content.")
        }
    }
}

function Assert-AvmTerraformPublicationExport {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Root)

    $terraform = (Get-Command -Name terraform -CommandType Application -ErrorAction Stop |
            Select-Object -First 1).Source
    $module = Get-Module Avm.Authoring -ErrorAction Stop | Select-Object -First 1
    $null = & $module {
        param($FilePath, $WorkingDirectory)
        Invoke-AvmProcess -FilePath $FilePath -WorkingDirectory $WorkingDirectory `
            -ArgumentList @('init', '-upgrade', '-backend=false', '-input=false')
    } $terraform $Root
    $null = & $module {
        param($FilePath, $WorkingDirectory)
        Invoke-AvmProcess -FilePath $FilePath -WorkingDirectory $WorkingDirectory `
            -ArgumentList @('validate', '-no-color')
    } $terraform $Root
}

function Get-AvmTerraformPublicationTree {
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)]
        [string] $Root
    )

    $resolvedRoot = (Resolve-Path -LiteralPath $Root -ErrorAction Stop).ProviderPath
    return @(
        Get-ChildItem -LiteralPath $resolvedRoot -Recurse -File -Force |
            Where-Object {
                $relative = [IO.Path]::GetRelativePath(
                    $resolvedRoot, $_.FullName).Replace('\', '/')
                ($relative -split '/')[0] -cne '.git'
            } |
            Sort-Object FullName |
            ForEach-Object {
                [pscustomobject]@{
                    Path = [IO.Path]::GetRelativePath(
                        $resolvedRoot, $_.FullName).Replace('\', '/')
                    Sha256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
                }
            }
    )
}

function Test-AvmTerraformPublicationTree {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Expected,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Actual
    )

    $expectedJson = ConvertTo-Json -InputObject $Expected -Depth 10 -Compress
    $actualJson = ConvertTo-Json -InputObject $Actual -Depth 10 -Compress
    return $expectedJson -ceq $actualJson
}

function Test-AvmTerraformHistoricalPublication {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowEmptyCollection()]
        [string[]] $ScannedTags = @(),

        [AllowEmptyCollection()]
        [string[]] $ObservedTags = @()
    )

    $scanned = @($ScannedTags | Where-Object { $_ } | Sort-Object -Unique)
    if ($scanned.Count -eq 0) { return $false }
    $observed = @($ObservedTags | Where-Object { $_ } | Sort-Object -Unique)
    $missing = @($scanned | Where-Object { $_ -cnotin $observed })
    if ($missing.Count -gt 0) {
        throw [InvalidOperationException]::new(
            "Historical destination tag(s) disappeared after scanning: $($missing -join ', ').")
    }
    return $true
}

function Get-AvmTerraformPublicationState {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        [AllowEmptyString()]
        [string] $Tag,

        [Parameter(Mandatory)]
        [bool] $TreeMatches,

        [Parameter(Mandatory)]
        [bool] $ReleaseExists,

        [Parameter(Mandatory)]
        [bool] $DefaultBranchRequired,

        [Parameter(Mandatory)]
        [bool] $DefaultBranchMatches,

        [Parameter(Mandatory)]
        [bool] $RegistryVersionExists,

        [Parameter(Mandatory)]
        [bool] $RegistryInstallVerified
    )

    if ([string]::IsNullOrWhiteSpace($Tag)) {
        return [pscustomobject]@{
            State = 'pending'
            Reasons = @('destination tag is absent')
        }
    }
    if (-not $TreeMatches) {
        return [pscustomobject]@{
            State = 'conflicting'
            Reasons = @('destination tag tree differs from the projected module')
        }
    }
    $reasons = [System.Collections.Generic.List[string]]::new()
    if (-not $ReleaseExists) {
        $reasons.Add('GitHub Release is incomplete')
    }
    if ($DefaultBranchRequired -and -not $DefaultBranchMatches) {
        $reasons.Add('default branch does not match the latest published projection')
    }
    if (-not $RegistryVersionExists) {
        $reasons.Add('Terraform Registry exact version is unavailable')
    }
    if ($RegistryVersionExists -and -not $RegistryInstallVerified) {
        $reasons.Add('Terraform Registry install verification is incomplete')
    }
    return [pscustomobject]@{
        State = if ($reasons.Count -gt 0) { 'resumable' } else { 'historical' }
        Reasons = $reasons.ToArray()
    }
}
