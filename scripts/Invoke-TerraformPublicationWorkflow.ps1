#Requires -Version 7.4
[CmdletBinding()]
param([Parameter(Mandatory)] [ValidateSet('select', 'deliver', 'verify', 'promote')] [string] $Phase)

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

switch ($Phase) {
    'select' {
        $selection = & $authoring {
            param($Selection, $Source)
            $path = Get-AvmTerraformPublicationModulePath -Selection $Selection
            $head = (Invoke-AvmReleaseGit -Root $Source -Arguments @('rev-parse', 'HEAD')).StdOut.Trim()
            $module = Get-AvmTerraformPublicationIdentity -Root $Source -Commit $head -ModulePath $path
            $repository = Invoke-AvmTerraformPublicationApi -Endpoint "repos/$($module.Repository)"
            if ($repository['full_name'] -cne $module.Repository -or [string]$repository['id'] -cnotmatch '\A[1-9][0-9]*\z' -or
                $repository['archived'] -ne $false -or $repository['disabled'] -ne $false -or $repository['private'] -ne $false) {
                throw [InvalidOperationException]::new('The Terraform publishing repository could not be verified.')
            }
            [pscustomobject]@{ ModuleId = $module.ModuleId; RepositoryId = $repository['id']; DefaultBranch = $repository['default_branch'] }
        } $env:PUBLICATION_SELECTION $source
        $config = Get-Content -LiteralPath (Join-Path $root 'repository-management/repository-config/config.json') -Raw | ConvertFrom-Json -AsHashtable
        $concurrency = if ($config.terraformMonorepo.testEnvironmentModules.Contains($selection.ModuleId)) {
            'repository-sync-monorepo-test-identities'
        }
        else { "repository-sync-state-$($selection.ModuleId)" }
        Write-OutputValue 'module-id' $selection.ModuleId
        Write-OutputValue 'repository-id' $selection.RepositoryId
        Write-OutputValue 'default-branch' $selection.DefaultBranch
        Write-OutputValue 'concurrency-group' $concurrency
    }
    'deliver' {
        if ($env:PUBLICATION_RULESETS_VERIFIED -cne 'true') {
            throw [InvalidOperationException]::new('Verify the publication ruleset bypass lists before authorizing delivery.')
        }
        $key = Get-AppPrivateKey
        $result = & $authoring {
            param($Key, $Tools, $Source)
            Publish-AvmTerraformModule -Selection $env:PUBLICATION_SELECTION -ToolsRoot $Tools -SourceRoot $Source `
                -ModuleId $env:PUBLICATION_MODULE_ID -RepositoryId $env:PUBLICATION_REPOSITORY_ID -DefaultBranch $env:PUBLICATION_DEFAULT_BRANCH `
                -AppPrivateKey $Key -RulesetsVerified -SkipModuleVersionCheck
        } $key $root $source
        Write-OutputValue 'status' $result.Status
        Write-OutputValue 'publication' (ConvertTo-Json -InputObject $result -Depth 4 -Compress)
        Write-Host "Terraform publication: $($result.Status)"
    }
    { $_ -in 'verify', 'promote' } {
        $publication = ConvertFrom-Json -InputObject $env:PUBLICATION_RESULT -AsHashtable
        $key = $null
        if ($Phase -eq 'promote') {
            $key = Get-AppPrivateKey
        }
        & $authoring {
            param($Publication, $Timeout, $Key)
            Invoke-AvmTerraformPublicationCompletion -Publication $Publication -RegistryTimeoutSec $Timeout -AppPrivateKey $Key
        } $publication $env:PUBLICATION_REGISTRY_TIMEOUT $key
        Write-Host "Terraform publication $Phase succeeded for $($publication.Repository) $($publication.Tag)."
    }
}
