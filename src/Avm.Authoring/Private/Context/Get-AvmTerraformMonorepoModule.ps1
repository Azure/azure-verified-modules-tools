function Assert-AvmTerraformMonorepoIdentity {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string] $ModuleId,
        [Parameter(Mandatory)][string] $ModulePath,
        [Parameter(Mandatory)][string] $Repository,
        [Parameter(Mandatory)][string] $RegistryAddress,
        [Parameter(Mandatory)][string] $MetadataPath
    )

    $pathPattern = '^tf/(res/[a-z0-9]+(?:-[a-z0-9]+)*/[a-z0-9]+(?:-[a-z0-9]+)*|(ptn|utl)/[a-z0-9]+(?:-[a-z0-9]+)*)$'
    if (-not $ModulePath -cmatch $pathPattern) {
        throw [AvmConfigurationException]::new(
            "$MetadataPath declares a Terraform module at unsupported path '$ModulePath'.")
    }
    if ($ModuleId -cnotmatch '^avm-(res|ptn|utl)-[a-z0-9]+(?:-[a-z0-9]+)*$') {
        throw [AvmConfigurationException]::new(
            "$MetadataPath declares invalid Terraform module ID '$ModuleId'.")
    }
    $moduleKind = $ModuleId.Split('-')[1]
    $pathKind = ($ModulePath -split '/')[1]
    if ($moduleKind -cne $pathKind) {
        throw [AvmConfigurationException]::new(
            "$MetadataPath declares '$ModuleId' at '$ModulePath' with a different module kind.")
    }
    if ($Repository -cnotmatch ('^Azure/terraform-(azure|azapi|azurerm)-' + [regex]::Escape($ModuleId) + '$') -or
        $RegistryAddress -cnotmatch ('^Azure/' + [regex]::Escape($ModuleId) + '/(azure|azapi|azurerm)$')) {
        throw [AvmConfigurationException]::new(
            "$MetadataPath declares an invalid repository or Registry identity for '$ModuleId'.")
    }
    $provider = $RegistryAddress.Split('/')[-1]
    if ($Repository -cne "Azure/terraform-$provider-$ModuleId" -or
        $RegistryAddress -cne "Azure/$ModuleId/$provider") {
        throw [AvmConfigurationException]::new(
            "$MetadataPath declares inconsistent repository and Registry identities for '$ModuleId'.")
    }
    return $moduleKind
}

function ConvertTo-AvmTerraformMonorepoModule {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string] $Json,
        [Parameter(Mandatory)][System.Collections.IDictionary] $Metadata,
        [Parameter(Mandatory)][string] $MetadataPath,
        [Parameter(Mandatory)][string] $ModulePath,
        [Parameter(Mandatory)][string] $RepositoryRoot
    )

    $identityFields = @('moduleId', 'repository', 'registryAddress')
    $missingIdentityFields = @($identityFields | Where-Object { -not $Metadata.Contains($_) })
    if ($missingIdentityFields.Count -gt 0) {
        throw [AvmConfigurationException]::new(
            "$MetadataPath is missing Terraform monorepo identity fields: $($missingIdentityFields -join ', ').")
    }
    $moduleId = [string]$Metadata.moduleId
    $moduleKind = Assert-AvmTerraformMonorepoIdentity -ModuleId $moduleId -ModulePath $ModulePath `
        -Repository ([string]$Metadata.repository) -RegistryAddress ([string]$Metadata.registryAddress) `
        -MetadataPath $MetadataPath
    $pathKind = ($ModulePath -split '/')[1]
    $moduleType = @{ res = 'resource'; ptn = 'pattern'; utl = 'utility' }[$pathKind]
    $validation = Test-AvmMetadataContent -Json $Json -Ecosystem terraform -ModuleType $moduleType
    if ($validation.Issues.Count -gt 0) {
        throw [AvmConfigurationException]::new(
            "$MetadataPath is not valid Terraform module metadata. " +
            ($validation.Issues.Message -join ' '))
    }
    return [pscustomobject]@{
        ModuleId        = $moduleId
        ModulePath      = $ModulePath
        Repository      = [string]$Metadata.repository
        RegistryAddress = [string]$Metadata.registryAddress
        RepositoryRoot  = $RepositoryRoot
        MetadataPath    = $MetadataPath
        ModuleType      = $moduleKind
    }
}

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
        if (-not $paths.Add($item.ModulePath)) {
            throw [AvmConfigurationException]::new(
                "Terraform monorepo metadata contains duplicate module path '$($item.ModulePath)'.")
        }
        if (-not $moduleIds.Add([string]$item.Metadata.moduleId)) {
            throw [AvmConfigurationException]::new(
                "Terraform monorepo metadata contains duplicate module ID '$($item.Metadata.moduleId)'.")
        }
        if (-not $repositories.Add([string]$item.Metadata.repository)) {
            throw [AvmConfigurationException]::new(
                "Terraform monorepo metadata contains duplicate repository '$($item.Metadata.repository)'.")
        }
        if (-not $registryAddresses.Add([string]$item.Metadata.registryAddress)) {
            throw [AvmConfigurationException]::new(
                "Terraform monorepo metadata contains duplicate Registry address '$($item.Metadata.registryAddress)'.")
        }
        $entry = ConvertTo-AvmTerraformMonorepoModule -Json $item.Json -Metadata $item.Metadata `
            -MetadataPath $item.MetadataPath -ModulePath $item.ModulePath -RepositoryRoot $repositoryRoot
        $entries.Add($entry)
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
    $moduleRoot = if ($directory.PSIsContainer) { $directory.FullName } else { $directory.Directory.FullName }
    $metadataPath = Join-Path $moduleRoot 'metadata.json'
    $files = @(
        Get-ChildItem -LiteralPath $moduleRoot -Force |
            Where-Object { $_.Name -ieq 'metadata.json' }
    )
    if ($files.Count -eq 0) {
        return $null
    }
    if ($files.Count -ne 1 -or $files[0].PSIsContainer -or $files[0].Name -cne 'metadata.json') {
        throw [AvmConfigurationException]::new(
            "$moduleRoot must contain exactly one regular metadata.json with that casing.")
    }
    $json = Read-AvmMetadataJson -Path $metadataPath
    $metadata = ConvertFrom-AvmMetadataJson -Json $json
    $identityFields = @('moduleId', 'repository', 'registryAddress')
    $present = @($identityFields | Where-Object { $metadata.Contains($_) })
    if ($present.Count -eq 0) {
        return $null
    }
    if ($present.Count -ne $identityFields.Count) {
        throw [AvmConfigurationException]::new(
            "$metadataPath must declare moduleId, repository, and registryAddress together.")
    }
    $repositoryRoot = Get-AvmTerraformMonorepoRootFromModulePath -ModuleRoot $moduleRoot
    $relativePath = [IO.Path]::GetRelativePath(
        $repositoryRoot, $moduleRoot).Replace('\', '/')
    $moduleKind = ([string]$metadata.moduleId -split '-')[1]
    $moduleType = @{ res = 'resource'; ptn = 'pattern'; utl = 'utility' }[$moduleKind]
    $validation = Test-AvmMetadataContent -Json $json -Ecosystem terraform `
        -ModuleType $moduleType
    if ($validation.Issues.Count -gt 0) {
        throw [AvmConfigurationException]::new(
            "$metadataPath is not valid Terraform module metadata. " +
            ($validation.Issues.Message -join ' '))
    }
    return [pscustomobject]@{
        ModuleId        = [string]$metadata.moduleId
        ModulePath      = $relativePath
        Repository      = [string]$metadata.repository
        RegistryAddress = [string]$metadata.registryAddress
        RepositoryRoot  = $repositoryRoot
        MetadataPath    = $metadataPath
        ModuleType      = $moduleKind
    }
}

function Get-AvmTerraformMonorepoRootFromModulePath {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string] $ModuleRoot)

    $candidate = Split-Path -Parent $ModuleRoot
    while ($candidate) {
        if ((Split-Path -Leaf $candidate) -ceq 'tf') {
            break
        }
        $candidate = Split-Path -Parent $candidate
    }
    if (-not $candidate) {
        throw [AvmConfigurationException]::new(
            "Terraform monorepo module '$ModuleRoot' is not below an exact tf directory.")
    }
    $tfRoot = $candidate
    $repositoryRoot = Split-Path -Parent $tfRoot
    $relativePath = [IO.Path]::GetRelativePath($repositoryRoot, $ModuleRoot).Replace('\', '/')
    if (-not (Test-Path -LiteralPath $tfRoot -PathType Container) -or
        $relativePath -cnotmatch '^tf/(res/[a-z0-9-]+/[a-z0-9-]+|(ptn|utl)/[a-z0-9-]+)$') {
        throw [AvmConfigurationException]::new(
            "Terraform monorepo module '$ModuleRoot' does not use a supported tf module path.")
    }
    return $repositoryRoot
}
