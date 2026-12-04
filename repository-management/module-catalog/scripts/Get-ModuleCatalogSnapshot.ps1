#Requires -Version 7.4

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string] $DocumentationRoot,
    [Parameter(Mandatory)][string] $BicepRoot,
    [string] $TerraformMonorepoRoot,
    [Parameter(Mandatory)][string] $SnapshotPath,
    [string] $ConfigurationPath = (Join-Path $PSScriptRoot '..' 'config.json')
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

$toolsRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..' '..'))
Import-Module -Name (Join-Path $toolsRoot 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force
. (Join-Path $PSScriptRoot 'ModuleCatalog.ps1')
. (Join-Path $PSScriptRoot 'ModuleCatalog.Collection.ps1')
. (Join-Path $toolsRoot 'repository-management' 'repository-sync' 'scripts' 'lib' 'RepositoryConfig.ps1')

$configuration = Read-AvmCatalogConfiguration -Path $ConfigurationPath
if (-not $env:GH_TOKEN) {
    throw [System.InvalidOperationException]::new('GH_TOKEN is required for read-only GitHub collection and owner/team validation.')
}
$token = ConvertTo-SecureString -String $env:GH_TOKEN -AsPlainText -Force
$destination = [System.IO.Path]::GetFullPath($SnapshotPath)
if (Test-Path -LiteralPath $destination) {
    throw [System.IO.IOException]::new('SnapshotPath must be a new directory.')
}
if (-not $PSCmdlet.ShouldProcess($destination, 'Collect a read-only module catalog snapshot')) {
    return
}
$parent = [System.IO.Path]::GetDirectoryName($destination)
$null = [System.IO.Directory]::CreateDirectory($parent)
$staging = Join-Path $parent ('.catalog-input-' + [guid]::NewGuid().ToString('N'))
$null = [System.IO.Directory]::CreateDirectory($staging)
try {
    $legacy = Join-Path $staging 'legacy'
    $bicep = Join-Path $staging 'sources' 'bicep'
    $terraform = Join-Path $staging 'sources' 'terraform'
    foreach ($directory in @($legacy, $bicep, $terraform)) {
        $null = [System.IO.Directory]::CreateDirectory($directory)
    }
    $roots = @{ docs = $DocumentationRoot }
    Write-AvmCatalogProgress 'Copying source catalog input files.'
    $publication = Copy-AvmCatalogInputFile -Configuration $configuration -RepositoryRoots $roots -SnapshotPath $staging -Confirm:$false

    Write-AvmCatalogProgress 'Collecting Bicep source-presence and metadata evidence.'
    $bicepSources = @(Get-AvmCatalogBicepTreeSource -Root $BicepRoot -Configuration $configuration)
    Copy-AvmCatalogBicepSource -Sources $bicepSources -Destination $bicep -Confirm:$false
    $revisions = [System.Collections.Generic.List[object]]::new()
    $git = (Get-Command -Name git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    foreach ($inputRepository in @(
            @{ Name = $configuration.repositories.docs; Path = $DocumentationRoot },
            @{ Name = $configuration.repositories.bicep; Path = $BicepRoot },
            @{ Name = $configuration.repositories.tools; Path = $toolsRoot }
        )) {
        $revision = Invoke-AvmCatalogProcess -FilePath $git -ArgumentList @('rev-parse', 'HEAD') -WorkingDirectory $inputRepository.Path
        $revisions.Add([ordered]@{ repository = $inputRepository.Name; commit = $revision.StdOut.Trim(); status = 'collected' })
    }
    $repositoryConfig = Get-Content -LiteralPath (
        Join-Path $toolsRoot 'repository-management' 'repository-config' 'config.json'
    ) -Raw | ConvertFrom-Json
    $migrations = @(
        $repositoryConfig.repositoryGroups |
            Where-Object {
                $_.PSObject.Properties['migration']
            } |
            ForEach-Object { $_.migration }
    )
    if ([string]::IsNullOrWhiteSpace($TerraformMonorepoRoot)) {
        throw [System.IO.DirectoryNotFoundException]::new(
            'Terraform catalog discovery requires the Azure/avm monorepo root.')
    }
    $index = @(
        Get-AvmTerraformMonorepoModuleIndex -RepositoryRoot $TerraformMonorepoRoot `
            -SkipModuleVersionCheck
    )
    $mappedIds = @(
        @($migrations | ForEach-Object { [string]$_.moduleId }) +
        @($index | ForEach-Object { [string]$_.ModuleId }) |
            Select-Object -Unique
    )
    $cutover = @(
        foreach ($moduleId in $mappedIds) {
            $resolved = (Resolve-RepositorySettings -repositoryConfig $repositoryConfig `
                    -repoId $moduleId `
                    -TerraformModule $index).Migration
            if ($resolved.Mode -cne 'publishing-only') { continue }
            $matching = @(
                $index | Where-Object {
                    $_.ModuleId -ceq $moduleId -or
                    $_.ModulePath -ceq $resolved.ModulePath
                }
            )
            if ($matching.Count -eq 0) { continue }
            if ($matching.Count -ne 1 -or
                $matching[0].ModuleId -cne $resolved.ModuleId -or
                $matching[0].ModulePath -cne $resolved.ModulePath -or
                $matching[0].Repository -cne $resolved.Repository -or
                $matching[0].RegistryAddress -cne $resolved.RegistryAddress) {
                throw [System.IO.InvalidDataException]::new(
                    "Migration mapping '$moduleId' conflicts with Terraform monorepo metadata.")
            }
            [pscustomobject]@{
                Migration = $resolved
                Module = $matching[0]
            }
        }
    )
    $cutoverIds = @($cutover | ForEach-Object {
            [string]$_.Migration.repository
        })
    $repositories = @(
        Get-AvmCatalogTerraformRepositories -GitHubToken $token `
            -LegacyPath $legacy -Configuration $configuration |
            Where-Object { $_ -cnotin $cutoverIds }
    )
    Write-AvmCatalogProgress ("Discovered {0} Terraform module repositories." -f $repositories.Count)
    $sources = Save-AvmCatalogTerraformSourceSet -GitHubToken $token -Confirm:$false -Target @(foreach ($repository in $repositories) {
            @{ Repository = $repository; Destination = (Join-Path $terraform $repository.Substring('Azure/'.Length)) }
        })
    foreach ($result in $sources) {
        $revisions.Add($result)
    }
    if ($cutover.Count -gt 0) {
        Copy-AvmCatalogTerraformMonorepoSource `
            -RepositoryRoot $TerraformMonorepoRoot `
            -Destination $terraform -Module @($cutover.Module) -Confirm:$false
        $monorepoCommit = Invoke-AvmCatalogProcess -FilePath $git `
            -ArgumentList @('rev-parse', 'HEAD') `
            -WorkingDirectory $TerraformMonorepoRoot
        $revisions.Add([ordered]@{
                repository = 'Azure/avm'
                commit = $monorepoCommit.StdOut.Trim()
                status = 'collected'
            })
    }
    Write-AvmCatalogProgress 'Building the local catalog inventory.'
    $inventory = Get-AvmCatalogInventory -BicepRoot $bicep -TerraformRoot $terraform -LegacyPath $legacy -Configuration $configuration
    Write-AvmCatalogProgress ("Inventory built: {0} item(s). Collecting registry and GitHub enrichment." -f $inventory.Items.Count)
    $enrichment = Get-AvmCatalogEnrichment -Inventory $inventory -GitHubToken $token
    Write-AvmCatalogProgress 'Writing the snapshot files.'
    foreach ($file in @(
            @{ Name = 'github.json'; Value = $enrichment.GitHub },
            @{ Name = 'registry.json'; Value = $enrichment.Registry },
            @{ Name = 'publication.json'; Value = $publication },
            @{ Name = 'revisions.json'; Value = $revisions.ToArray() }
        )) {
        [System.IO.File]::WriteAllText((Join-Path $staging $file.Name), (ConvertTo-AvmCatalogJson -Value $file.Value), [System.Text.UTF8Encoding]::new($false))
    }
    [System.IO.Directory]::Move($staging, $destination)
}
finally {
    $token.Dispose()
    if ([System.IO.Directory]::Exists($staging)) {
        [System.IO.Directory]::Delete($staging, $true)
    }
}
Write-Output $destination
