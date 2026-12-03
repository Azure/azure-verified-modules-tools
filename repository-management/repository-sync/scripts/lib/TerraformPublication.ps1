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
