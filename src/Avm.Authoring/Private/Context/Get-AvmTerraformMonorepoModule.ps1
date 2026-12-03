function Read-AvmTerraformModuleMap {
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)]
        [string] $RepositoryRoot
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $repositoryRoot = (Resolve-Path -LiteralPath $RepositoryRoot -ErrorAction Stop).ProviderPath
    $mapPath = Join-Path -Path $repositoryRoot -ChildPath 'tf' `
        -AdditionalChildPath 'module-map.json'
    $json = [System.IO.File]::ReadAllText($mapPath, [System.Text.UTF8Encoding]::new($false, $true))
    $schemaPath = Join-Path -Path $PSScriptRoot -ChildPath '..' `
        -AdditionalChildPath '..', 'Resources', 'Schemas', 'v1', 'avm-terraform-module-map.schema.json'
    $schema = Get-Content -LiteralPath $schemaPath -Raw
    if (-not (Test-Json -Json $json -Schema $schema -ErrorAction SilentlyContinue)) {
        throw [AvmConfigurationException]::new(
            "$mapPath is not a valid Terraform AVM module map.")
    }
    $map = ConvertFrom-AvmStrictJson -Json $json -Description $mapPath
    $paths = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $repositories = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $registryAddresses = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $entries = [System.Collections.Generic.List[object]]::new()
    foreach ($moduleId in $map.Keys) {
        $entry = $map[$moduleId]
        if (-not $paths.Add([string]$entry.path)) {
            throw [AvmConfigurationException]::new(
                "$mapPath contains duplicate module path '$($entry.path)'.")
        }
        if (-not $repositories.Add([string]$entry.repository)) {
            throw [AvmConfigurationException]::new(
                "$mapPath contains duplicate repository '$($entry.repository)'.")
        }
        if (-not $registryAddresses.Add([string]$entry.registryAddress)) {
            throw [AvmConfigurationException]::new(
                "$mapPath contains duplicate Registry address '$($entry.registryAddress)'.")
        }
        $moduleKind = $moduleId.Split('-')[1]
        $pathKind = ([string]$entry.path -split '/')[1]
        if ($moduleKind -cne $pathKind) {
            throw [AvmConfigurationException]::new(
                "$mapPath maps '$moduleId' to '$($entry.path)' with a different module kind.")
        }
        $provider = ([string]$entry.registryAddress).Split('/')[-1]
        if ([string]$entry.repository -cne "Azure/terraform-$provider-$moduleId" -or
            [string]$entry.registryAddress -cne "Azure/$moduleId/$provider") {
            throw [AvmConfigurationException]::new(
                "$mapPath maps '$moduleId' to inconsistent repository and Registry identities.")
        }
        $entries.Add([pscustomobject]@{
                ModuleId        = $moduleId
                ModulePath      = [string]$entry.path
                Repository      = [string]$entry.repository
                RegistryAddress = [string]$entry.registryAddress
                RepositoryRoot  = $repositoryRoot
                MapPath         = $mapPath
                ModuleType      = $moduleKind
            })
    }
    return $entries.ToArray()
}

function Get-AvmTerraformMonorepoModule {
    <#
    .SYNOPSIS
        Resolve an authoritative Terraform monorepo module mapping.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $root = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).ProviderPath
    $directory = Get-Item -LiteralPath $root -Force
    $candidate = if ($directory.PSIsContainer) { $directory.FullName } else { $directory.Directory.FullName }
    $repositoryRoot = $null
    while ($null -ne $candidate) {
        $mapProbe = Join-Path -Path $candidate -ChildPath 'tf' `
            -AdditionalChildPath 'module-map.json'
        if (Test-Path -LiteralPath $mapProbe -PathType Leaf) {
            $repositoryRoot = $candidate
            break
        }
        $parent = Split-Path -Parent $candidate
        if ([string]::IsNullOrEmpty($parent)) { break }
        $candidate = $parent
    }
    if ($null -eq $repositoryRoot) {
        return $null
    }

    $relativePath = [System.IO.Path]::GetRelativePath($repositoryRoot, $root).Replace('\', '/')
    if (-not $relativePath.StartsWith('tf/', [StringComparison]::Ordinal)) {
        return $null
    }
    $matched = @(Read-AvmTerraformModuleMap -RepositoryRoot $repositoryRoot |
            Where-Object { $_.ModulePath -ceq $relativePath })
    if ($matched.Count -ne 1) {
        $mapPath = Join-Path -Path $repositoryRoot -ChildPath 'tf' `
            -AdditionalChildPath 'module-map.json'
        throw [AvmConfigurationException]::new(
            "Terraform path '$relativePath' is not declared in '$mapPath'.")
    }
    return $matched[0]
}
