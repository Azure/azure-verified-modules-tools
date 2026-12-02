function Get-AvmTerraformMonorepoIndex {
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)]
        [string] $RepositoryRoot
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $repositoryRoot = (Resolve-Path -LiteralPath $RepositoryRoot -ErrorAction Stop).ProviderPath
    $tfRoot = Join-Path -Path $repositoryRoot -ChildPath 'tf'
    $pathPattern = '^tf/(res/[a-z0-9]+(?:-[a-z0-9]+)*/[a-z0-9]+(?:-[a-z0-9]+)*|(ptn|utl)/[a-z0-9]+(?:-[a-z0-9]+)*)$'
    $identityFields = @('moduleId', 'repository', 'registryAddress')
    $moduleMetadata = @(
        Get-ChildItem -LiteralPath $tfRoot -Filter 'metadata.json' -File -Recurse -Force |
            Where-Object { $_.Name -ceq 'metadata.json' }
    )
    $discovered = [System.Collections.Generic.List[object]]::new()
    foreach ($metadataFile in $moduleMetadata) {
        $modulePath = [System.IO.Path]::GetRelativePath($repositoryRoot, $metadataFile.DirectoryName).Replace('\', '/')
        try {
            $json = Read-AvmMetadataJson -Path $metadataFile.FullName
            $metadata = ConvertFrom-AvmMetadataJson -Json $json
        }
        catch [System.ArgumentException] {
            throw [AvmConfigurationException]::new(
                "$($metadataFile.FullName) is not valid Terraform module metadata.", $_.Exception)
        }
        $presentIdentityFields = @($identityFields | Where-Object { $metadata.Contains($_) })
        if ($presentIdentityFields.Count -eq 0) {
            if ($modulePath -cmatch $pathPattern) {
                throw [AvmConfigurationException]::new(
                    "$($metadataFile.FullName) is a Terraform monorepo module root and must declare moduleId, repository, and registryAddress.")
            }
            continue
        }
        $missingIdentityFields = @($identityFields | Where-Object { -not $metadata.Contains($_) })
        if ($missingIdentityFields.Count -gt 0) {
            throw [AvmConfigurationException]::new(
                "$($metadataFile.FullName) is missing Terraform monorepo identity fields: $($missingIdentityFields -join ', ').")
        }
        $discovered.Add([pscustomobject]@{
                Json         = $json
                Metadata     = $metadata
                MetadataPath = $metadataFile.FullName
                ModulePath   = $modulePath
            })
    }

    $moduleIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $paths = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $repositories = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $registryAddresses = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $entries = [System.Collections.Generic.List[object]]::new()
    $ordered = @($discovered | Sort-Object { $_.ModulePath.Length }, ModulePath)
    for ($index = 0; $index -lt $ordered.Count; $index++) {
        $current = $ordered[$index]
        if ($index -eq 0) { continue }
        foreach ($ancestor in $ordered[0..($index - 1)]) {
            if ($current.ModulePath.StartsWith($ancestor.ModulePath + '/', [StringComparison]::Ordinal)) {
                throw [AvmConfigurationException]::new(
                    "Terraform module roots '$($ancestor.ModulePath)' and '$($current.ModulePath)' overlap.")
            }
        }
    }
    foreach ($item in $ordered) {
        $moduleId = [string]$item.Metadata.moduleId
        if (-not $item.ModulePath -cmatch $pathPattern) {
            throw [AvmConfigurationException]::new(
                "$($item.MetadataPath) declares a Terraform module at unsupported path '$($item.ModulePath)'.")
        }
        $moduleKind = $moduleId.Split('-')[1]
        $pathKind = ($item.ModulePath -split '/')[1]
        $moduleType = @{ res = 'resource'; ptn = 'pattern'; utl = 'utility' }[$pathKind]
        $validation = Test-AvmMetadataContent -Json $item.Json -Ecosystem terraform -ModuleType $moduleType
        if ($validation.Issues.Count -gt 0) {
            throw [AvmConfigurationException]::new(
                "$($item.MetadataPath) is not valid Terraform module metadata. " +
                ($validation.Issues.Message -join ' '))
        }
        if (-not $paths.Add($item.ModulePath)) {
            throw [AvmConfigurationException]::new(
                "Terraform monorepo metadata contains duplicate module path '$($item.ModulePath)'.")
        }
        if (-not $moduleIds.Add($moduleId)) {
            throw [AvmConfigurationException]::new(
                "Terraform monorepo metadata contains duplicate module ID '$moduleId'.")
        }
        if (-not $repositories.Add([string]$item.Metadata.repository)) {
            throw [AvmConfigurationException]::new(
                "Terraform monorepo metadata contains duplicate repository '$($item.Metadata.repository)'.")
        }
        if (-not $registryAddresses.Add([string]$item.Metadata.registryAddress)) {
            throw [AvmConfigurationException]::new(
                "Terraform monorepo metadata contains duplicate Registry address '$($item.Metadata.registryAddress)'.")
        }
        if ($moduleKind -cne $pathKind) {
            throw [AvmConfigurationException]::new(
                "$($item.MetadataPath) declares '$moduleId' at '$($item.ModulePath)' with a different module kind.")
        }
        $provider = ([string]$item.Metadata.registryAddress).Split('/')[-1]
        if ([string]$item.Metadata.repository -cne "Azure/terraform-$provider-$moduleId" -or
            [string]$item.Metadata.registryAddress -cne "Azure/$moduleId/$provider") {
            throw [AvmConfigurationException]::new(
                "$($item.MetadataPath) declares inconsistent repository and Registry identities for '$moduleId'.")
        }
        $entries.Add([pscustomobject]@{
                ModuleId        = $moduleId
                ModulePath      = $item.ModulePath
                Repository      = [string]$item.Metadata.repository
                RegistryAddress = [string]$item.Metadata.registryAddress
                RepositoryRoot  = $repositoryRoot
                MetadataPath    = $item.MetadataPath
                ModuleType      = $moduleKind
            })
    }
    return $entries.ToArray()
}

function Get-AvmTerraformMonorepoModule {
    <#
    .SYNOPSIS
        Resolve an authoritative Terraform monorepo module from metadata.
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
        $tfProbe = Join-Path -Path $candidate -ChildPath 'tf'
        $tfMetadata = @()
        if (Test-Path -LiteralPath $tfProbe -PathType Container) {
            $tfMetadata = @(
                Get-ChildItem -LiteralPath $tfProbe -Filter 'metadata.json' -File -Recurse -Force
            )
        }
        if ($tfMetadata.Count -gt 0) {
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
    $matched = @(Get-AvmTerraformMonorepoIndex -RepositoryRoot $repositoryRoot |
            Where-Object { $_.ModulePath -ceq $relativePath })
    if ($matched.Count -ne 1) {
        throw [AvmConfigurationException]::new(
            "Terraform path '$relativePath' is not declared by module metadata in '$repositoryRoot/tf'.")
    }
    return $matched[0]
}
