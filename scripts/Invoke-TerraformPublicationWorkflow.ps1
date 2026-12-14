#Requires -Version 7.4
[CmdletBinding()]
param([Parameter(Mandatory)] [ValidateSet('select', 'deliver', 'verify')] [string] $Phase)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$source = Join-Path $root '.avm-monorepo'
$authoring = Import-Module (Join-Path $root 'src/Avm.Authoring/Avm.Authoring.psd1') -Force -PassThru

function Write-OutputValue([string] $Name, [string] $Value) {
    if ($Value -match '[\r\n]') { throw [ArgumentException]::new("Invalid GitHub Actions output '$Name'.") }
    Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value "$Name=$Value"
}

function Get-AppPrivateKey {
    if ([string]::IsNullOrWhiteSpace($env:AVM_APP_PRIVATE_KEY)) {
        throw [InvalidOperationException]::new('AVM_APP_PRIVATE_KEY is empty; pass the avm environment secret to the publishing workflow.')
    }
    $key = ConvertTo-SecureString $env:AVM_APP_PRIVATE_KEY -AsPlainText
    Remove-Item Env:AVM_APP_PRIVATE_KEY
    return $key
}

$publications = Join-Path ($env:RUNNER_TEMP ?? [IO.Path]::GetTempPath()) 'terraform-publications.json'

switch ($Phase) {
    'select' {
        $work = @(& $authoring {
                param($Source, $Selection, $WindowDays)
                Get-AvmTerraformPublicationWork -SourceRoot $Source -Selection $Selection -WindowDays $WindowDays
            } $source $env:PUBLICATION_SELECTION ([int]$env:PUBLICATION_WINDOW_DAYS))
        $config = Get-Content -LiteralPath (Join-Path $root 'repository-management/repository-config/config.json') -Raw | ConvertFrom-Json -AsHashtable
        $matrix = @(foreach ($item in $work) {
                [ordered]@{
                    'module-id' = $item.ModuleId; selection = $item.Selection; 'repository-id' = $item.RepositoryId
                    'default-branch' = $item.DefaultBranch
                    'concurrency-group' = if ($config.terraformMonorepo.testEnvironmentModules.Contains($item.ModuleId)) {
                        'repository-sync-monorepo-test-identities'
                    }
                    else { "repository-sync-state-$($item.ModuleId)" }
                }
            })
        Write-OutputValue 'matrix' (ConvertTo-Json -InputObject $matrix -AsArray -Compress -Depth 3)
        Write-Host "Terraform modules with publication work: $($matrix.Count)"
    }
    'deliver' {
        $key = Get-AppPrivateKey
        $results = [Collections.Generic.List[object]]::new()
        try {
            & $authoring {
                param($Key, $Tools, $Source)
                Invoke-AvmTerraformPublicationQueue -Selection $env:PUBLICATION_SELECTION -ToolsRoot $Tools -SourceRoot $Source `
                    -ModuleId $env:PUBLICATION_MODULE_ID -RepositoryId $env:PUBLICATION_REPOSITORY_ID `
                    -DefaultBranch $env:PUBLICATION_DEFAULT_BRANCH -AppPrivateKey $Key
            } $key $root $source | ForEach-Object {
                $results.Add([ordered]@{
                        Status = $_.Status; Repository = $_.Repository; RegistryAddress = $_.RegistryAddress
                        Version = $_.Version; Tag = $_.Tag; SourceTag = $_.SourceTag
                    })
                Write-Host "Terraform publication $($_.Status): $($_.Repository) $($_.Tag)"
            }
        }
        finally {
            Set-Content -LiteralPath $publications -Value (ConvertTo-Json -InputObject @($results) -AsArray -Compress -Depth 3)
            if ($env:GITHUB_STEP_SUMMARY) {
                Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value @($results | ForEach-Object {
                        "- $($_.Status): [$($_.Tag)](https://github.com/$($_.Repository)/releases/tag/$($_.Tag)) from [$($_.SourceTag)](https://github.com/Azure/avm/tree/$($_.SourceTag))"
                    })
            }
        }
    }
    'verify' {
        if (-not (Test-Path -LiteralPath $publications)) { return }
        foreach ($publication in @(Get-Content -LiteralPath $publications -Raw | ConvertFrom-Json -AsHashtable)) {
            $warning = & $authoring {
                param($Publication, $Timeout)
                Test-AvmTerraformPublicationRegistry -RegistryAddress $Publication.RegistryAddress -Version $Publication.Version -TimeoutSec $Timeout
            } $publication $env:PUBLICATION_REGISTRY_TIMEOUT
            if ($warning) {
                Write-Host "::warning::$(([string]$warning).Replace('%', '%25').Replace("`r", '%0D').Replace("`n", '%0A'))"
            }
            else { Write-Host "Registry lists $($publication.RegistryAddress) $($publication.Version)." }
        }
    }
}