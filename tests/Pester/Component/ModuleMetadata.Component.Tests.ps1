#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $repoRoot = Join-Path $PSScriptRoot '..' '..' '..'
    $moduleRoot = Join-Path $repoRoot 'src' 'Avm.Authoring'
    Import-Module -Name (Join-Path $moduleRoot 'Avm.Authoring.psd1') -Force
    $schemaPath = Join-Path $moduleRoot 'Resources' 'Schemas' 'v1' 'avm-module-metadata.schema.json'
    $script:metadataSchemaId = (Get-Content -LiteralPath $schemaPath -Raw | ConvertFrom-Json).'$id'

    function New-MetadataFixture {
        param(
            [string] $Ecosystem = 'terraform',
            [string] $ModuleType = 'resource',
            [switch] $ChildModule
        )

        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        if ($ChildModule -and $Ecosystem -eq 'terraform') {
            $root = Join-Path $root 'modules' 'child'
        }
        $null = New-Item -ItemType Directory -Path $root -Force
        $kind = @{ resource = 'res'; pattern = 'ptn'; utility = 'utl' }[$ModuleType]
        $marker = if ($Ecosystem -eq 'bicep') { '46d3xbcp' } else { '46d3xtrf' }
        $canonical = if ($ModuleType -eq 'resource') { 'Microsoft.Storage/storageAccounts' } else { 'types/example' }
        $data = [ordered]@{
            '$schema'         = $script:metadataSchemaId
            moduleDisplayName = 'Storage Accounts'
            moduleDescription = 'Deploys a Storage Account.'
            canonicalType     = $canonical
            telemetryIdPrefix = if ($Ecosystem -eq 'terraform') { "$marker.$kind.a1b2c3d" } else { "$marker.$kind.storage-storageaccount" }
        }
        if (-not $ChildModule) {
            $data.owners = @('azure-owner')
            $data.alternativeNames = @('Storage')
            $data.comments = ''
        }

        $source = if ($Ecosystem -eq 'bicep') {
            @'
metadata name = 'Storage Accounts'
metadata description = 'Deploys a Storage Account.'

param enableTelemetry bool = true
param location string = resourceGroup().location

resource avmTelemetry 'Microsoft.Resources/deployments@2025-04-01' = if (enableTelemetry) {
  name: 'PREFIX.${replace('-..--..-', '.', '-')}.${substring(uniqueString(deployment().name, location), 0, 4)}'
  properties: {
    mode: 'Incremental'
    template: {
      '$schema': 'https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#'
      contentVersion: '1.0.0.0'
      resources: []
    }
  }
}
'@.Replace('PREFIX', $data.telemetryIdPrefix)
        }
        else {
            "locals {`n  unrelated = true`n}`n"
        }
        $sourcePath = Join-Path $root ("main." + $(if ($Ecosystem -eq 'bicep') { 'bicep' } else { 'tf' }))
        [System.IO.File]::WriteAllText($sourcePath, $source.Replace("`r`n", "`n"), [System.Text.UTF8Encoding]::new($false))
        [pscustomobject]@{
            Root         = $root
            Data         = $data
            SourcePath   = $sourcePath
            MetadataPath = Join-Path $root 'metadata.json'
            Parameters   = @{
                Path                   = $root
                Ecosystem              = $Ecosystem
                ModuleType             = $ModuleType
                ChildModule            = $ChildModule.IsPresent
                SkipModuleVersionCheck = $true
            }
        }
    }

    function Save-MetadataFixture {
        param($Fixture)
        $json = ($Fixture.Data | ConvertTo-Json -Depth 20).Replace("`r`n", "`n") + "`n"
        [System.IO.File]::WriteAllText($Fixture.MetadataPath, $json, [System.Text.UTF8Encoding]::new($false))
    }
}

AfterAll {
    Remove-Module -Name Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Component: child helper metadata' -Tag Component {
    It 'initializes and preserves a <Ecosystem> <ModuleType> helper with telemetry=<Telemetry>' -TestCases @(
        foreach ($ecosystem in @('bicep', 'terraform')) {
            foreach ($kind in @('resource', 'pattern', 'utility')) {
                foreach ($telemetry in @($false, $true)) {
                    @{ Ecosystem = $ecosystem; ModuleType = $kind; Telemetry = $telemetry }
                }
            }
        }
    ) {
        param($Ecosystem, $ModuleType, $Telemetry)
        $fixture = New-MetadataFixture -Ecosystem $Ecosystem -ModuleType $ModuleType -ChildModule
        $fixture.Data.canonicalType = 'helper'
        if ($Telemetry) {
            $limit = if ($Ecosystem -eq 'bicep') { 50 } else { 20 }
            $fixture.Data.telemetryIdPrefix = $fixture.Data.telemetryIdPrefix.PadRight($limit, '_')
        }
        else {
            $fixture.Data.Remove('telemetryIdPrefix')
        }
        if ($Ecosystem -eq 'bicep') {
            [System.IO.File]::WriteAllText((Join-Path $fixture.Root 'version.json'), '{"version":"1.0.0"}')
        }
        $parameters = $fixture.Parameters
        $sourceBefore = [System.IO.File]::ReadAllBytes($fixture.SourcePath)
        $plan = Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data -WhatIf
        $plan.PlannedFiles | Should -Be @('metadata.json')
        $plan.Changed | Should -BeFalse
        Test-Path -LiteralPath $fixture.MetadataPath | Should -BeFalse

        $result = Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data `
            -UpdateSource:($Ecosystem -eq 'bicep' -and -not $Telemetry)
        $result.Status | Should -Be 'pass'
        $result.Changed | Should -BeTrue
        $result.PlannedFiles | Should -Be @('metadata.json')
        $result.Metadata.canonicalType | Should -BeExactly 'helper'
        $result.Metadata.Contains('owners') | Should -BeFalse
        $result.Metadata.Contains('telemetryIdPrefix') | Should -Be $Telemetry
        if ($Telemetry) {
            $result.Metadata.telemetryIdPrefix | Should -BeExactly $fixture.Data.telemetryIdPrefix
        }
        (Test-AvmModuleMetadata @parameters -CheckSource:($Ecosystem -eq 'bicep')).Status | Should -Be 'pass'
        (Get-AvmModuleMetadata @parameters).Metadata.canonicalType | Should -BeExactly 'helper'
        $metadataBefore = [System.IO.File]::ReadAllBytes($fixture.MetadataPath)
        (Initialize-AvmModuleMetadata @parameters -InputObject @{}).Changed | Should -BeFalse
        [System.IO.File]::ReadAllBytes($fixture.MetadataPath) | Should -Be $metadataBefore
        [System.IO.File]::ReadAllBytes($fixture.SourcePath) | Should -Be $sourceBefore
        Test-Path -LiteralPath (Join-Path $fixture.Root 'main.metadata.tf') | Should -BeFalse
    }

    It 'rejects helper at a <Ecosystem> <ModuleType> root' -TestCases @(
        foreach ($ecosystem in @('bicep', 'terraform')) {
            foreach ($kind in @('resource', 'pattern', 'utility')) {
                @{ Ecosystem = $ecosystem; ModuleType = $kind }
            }
        }
    ) {
        param($Ecosystem, $ModuleType)
        $fixture = New-MetadataFixture -Ecosystem $Ecosystem -ModuleType $ModuleType
        $fixture.Data.canonicalType = 'helper'
        $parameters = $fixture.Parameters
        $result = Test-AvmModuleMetadata @parameters -InputObject $fixture.Data
        $result.Status | Should -Be 'fail'
        $result.Issues[0].Code | Should -Be 'AVM_METADATA_SCHEMA'
        { Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data } | Should -Throw
        Test-Path -LiteralPath $fixture.MetadataPath | Should -BeFalse
        Save-MetadataFixture -Fixture $fixture
        (Get-AvmModuleMetadata @parameters).Status | Should -Be 'fail'
        $before = [System.IO.File]::ReadAllBytes($fixture.MetadataPath)
        { Initialize-AvmModuleMetadata @parameters -InputObject @{} } | Should -Throw
        [System.IO.File]::ReadAllBytes($fixture.MetadataPath) | Should -Be $before
    }

    It 'keeps the child shape strict for <Ecosystem> <ModuleType> helpers' -TestCases @(
        foreach ($ecosystem in @('bicep', 'terraform')) {
            foreach ($kind in @('resource', 'pattern', 'utility')) {
                @{ Ecosystem = $ecosystem; ModuleType = $kind }
            }
        }
    ) {
        param($Ecosystem, $ModuleType)
        $fixture = New-MetadataFixture -Ecosystem $Ecosystem -ModuleType $ModuleType -ChildModule
        $fixture.Data.canonicalType = 'helper'
        $fixture.Data.Remove('telemetryIdPrefix')
        $parameters = $fixture.Parameters
        foreach ($field in @('$schema', 'moduleDisplayName', 'moduleDescription', 'canonicalType')) {
            $value = $fixture.Data[$field]
            $fixture.Data.Remove($field)
            (Test-AvmModuleMetadata @parameters -InputObject $fixture.Data).Status | Should -Be 'fail'
            $fixture.Data[$field] = ''
            (Test-AvmModuleMetadata @parameters -InputObject $fixture.Data).Status | Should -Be 'fail'
            $fixture.Data[$field] = $value
        }
        foreach ($canonical in @('Helper', 'HELPER', ' helper', 'helper ')) {
            $fixture.Data.canonicalType = $canonical
            (Test-AvmModuleMetadata @parameters -InputObject $fixture.Data).Status | Should -Be 'fail'
        }
        $fixture.Data.canonicalType = 'helper'
        foreach ($field in @('owners', 'moduleType', 'parentModule')) {
            $fixture.Data[$field] = 'helper'
            (Test-AvmModuleMetadata @parameters -InputObject $fixture.Data).Status | Should -Be 'fail'
            $fixture.Data.Remove($field)
        }
        (Test-AvmModuleMetadata @parameters -InputObject $fixture.Data).Status | Should -Be 'pass'
    }

    It 'validates every supplied telemetry prefix for <Ecosystem> <ModuleType> helpers' -TestCases @(
        foreach ($ecosystem in @('bicep', 'terraform')) {
            foreach ($kind in @('resource', 'pattern', 'utility')) {
                @{ Ecosystem = $ecosystem; ModuleType = $kind }
            }
        }
    ) {
        param($Ecosystem, $ModuleType)
        $fixture = New-MetadataFixture -Ecosystem $Ecosystem -ModuleType $ModuleType -ChildModule
        $fixture.Data.canonicalType = 'helper'
        $prefix = $fixture.Data.telemetryIdPrefix
        $otherMarker = if ($Ecosystem -eq 'bicep') { '46d3xtrf' } else { '46d3xbcp' }
        $otherKind = if ($ModuleType -eq 'resource') { 'ptn' } else { 'res' }
        $limit = if ($Ecosystem -eq 'bicep') { 50 } else { 59 }
        $parameters = $fixture.Parameters
        foreach ($invalid in @(
                $null, '', 'malformed', '46d3xbcp.resourcegraph-query',
                ($prefix -replace '^46d3x(?:bcp|trf)', $otherMarker),
                ($prefix -replace '\.(res|ptn|utl)\.', ".$otherKind."),
                "$prefix/child", "$prefix.UPPER", $prefix.PadRight($limit + 1, 'a')
            )) {
            $fixture.Data.telemetryIdPrefix = $invalid
            $result = Test-AvmModuleMetadata @parameters -InputObject $fixture.Data
            $result.Status | Should -Be 'fail'
            $result.Issues.Count | Should -BeGreaterThan 0
            { Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data } | Should -Throw
            Test-Path -LiteralPath $fixture.MetadataPath | Should -BeFalse
        }
    }

    It 'does not reserve other pattern or utility taxonomy names: <Canonical>' -TestCases @(
        @{ Canonical = 'helpers' }
        @{ Canonical = 'helper-tools' }
        @{ Canonical = 'helper/setup' }
    ) {
        param($Canonical)
        foreach ($kind in @('pattern', 'utility')) {
            $fixture = New-MetadataFixture -ModuleType $kind
            $fixture.Data.canonicalType = $Canonical
            $parameters = $fixture.Parameters
            (Test-AvmModuleMetadata @parameters -InputObject $fixture.Data).Status | Should -Be 'pass'
        }
    }
}

Describe 'Component: metadata property order' -Tag Component {
    It 'writes new <Kind> metadata in schema order whatever the input order' -TestCases @(
        @{ Kind = 'root'; Child = $false; Expected = @('$schema', 'moduleDisplayName', 'moduleDescription', 'canonicalType', 'owners', 'telemetryIdPrefix', 'alternativeNames', 'comments') }
        @{ Kind = 'child'; Child = $true; Expected = @('$schema', 'moduleDisplayName', 'moduleDescription', 'canonicalType', 'telemetryIdPrefix') }
    ) {
        param($Kind, $Child, $Expected)
        $fixture = New-MetadataFixture -ChildModule:$Child
        $keys = @($fixture.Data.Keys | Where-Object { $_ -ne '$schema' })
        $reversed = [ordered]@{}
        foreach ($key in $keys[($keys.Count - 1)..0]) {
            $reversed[$key] = $fixture.Data[$key]
        }
        $parameters = $fixture.Parameters

        $null = Initialize-AvmModuleMetadata @parameters -InputObject $reversed

        @((Get-Content -LiteralPath $fixture.MetadataPath -Raw | ConvertFrom-Json -AsHashtable).Keys) | Should -Be $Expected
    }
}
Describe 'Component: Oracle metadata compatibility' -Tag Component {
    It 'initializes and preserves <Canonical> for <Ecosystem>, child=<Child>' -TestCases @(
        foreach ($ecosystem in @('bicep', 'terraform')) {
            foreach ($child in @($false, $true)) {
                foreach ($canonical in @(
                        'Oracle.Database/cloudExadataInfrastructures',
                        'Oracle.Database/cloudVmClusters',
                        'Oracle.Database/autonomousDatabases'
                    )) {
                    @{ Ecosystem = $ecosystem; Child = $child; Canonical = $canonical }
                }
            }
        }
    ) {
        param($Ecosystem, $Child, $Canonical)
        $fixture = New-MetadataFixture -Ecosystem $Ecosystem -ChildModule:$Child
        $fixture.Data.canonicalType = $Canonical
        $parameters = $fixture.Parameters
        $sourceBefore = [System.IO.File]::ReadAllBytes($fixture.SourcePath)
        $plan = Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data -WhatIf
        $plan.PlannedFiles | Should -Be @('metadata.json')
        $plan.Changed | Should -BeFalse
        Test-Path -LiteralPath $fixture.MetadataPath | Should -BeFalse

        $result = Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data
        $result.Status | Should -Be 'pass'
        $result.Metadata.canonicalType | Should -BeExactly $Canonical
        $result.Metadata.Contains('owners') | Should -Be (-not $Child)
        $result.Metadata.telemetryIdPrefix | Should -BeExactly $fixture.Data.telemetryIdPrefix
        (Test-AvmModuleMetadata @parameters -CheckSource:($Ecosystem -eq 'bicep')).Status | Should -Be 'pass'
        (Get-AvmModuleMetadata @parameters).Metadata.canonicalType | Should -BeExactly $Canonical

        $metadataBefore = [System.IO.File]::ReadAllBytes($fixture.MetadataPath)
        $fixture.Data.canonicalType = 'Microsoft.Storage/storageAccounts'
        if (-not $Child) { $fixture.Data.owners = @() }
        (Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data).Changed | Should -BeFalse
        [System.IO.File]::ReadAllBytes($fixture.MetadataPath) | Should -Be $metadataBefore
        [System.IO.File]::ReadAllBytes($fixture.SourcePath) | Should -Be $sourceBefore
        Test-Path -LiteralPath (Join-Path $fixture.Root 'main.metadata.tf') | Should -BeFalse
    }

    It 'keeps root ownership and telemetry strict: <Case>' -TestCases @(
        @{ Case = 'missing owners'; Property = 'owners'; Remove = $true; Code = 'AVM_METADATA_SCHEMA' }
        @{ Case = 'nested owners'; Property = 'owners'; Value = @{ individuals = @() }; Code = 'AVM_METADATA_SCHEMA' }
        @{ Case = 'duplicate owner casing'; Property = 'owners'; Value = @('owner', 'OWNER'); Code = 'AVM_METADATA_OWNER' }
        @{ Case = 'missing telemetry'; Property = 'telemetryIdPrefix'; Remove = $true; Code = 'AVM_METADATA_SCHEMA' }
        @{ Case = 'pattern telemetry'; Property = 'telemetryIdPrefix'; Value = '46d3xtrf.ptn.abcdef0'; Code = 'AVM_METADATA_TELEMETRY' }
        @{ Case = 'Bicep telemetry'; Property = 'telemetryIdPrefix'; Value = '46d3xbcp.res.oracle'; Code = 'AVM_METADATA_TELEMETRY' }
        @{ Case = 'legacy Resource Graph telemetry'; Property = 'telemetryIdPrefix'; Value = '46d3xbcp.resourcegraph-query'; Code = 'AVM_METADATA_SCHEMA' }
        @{ Case = 'authored tier'; Property = 'tier'; Value = 'core'; Code = 'AVM_METADATA_SCHEMA' }
        @{ Case = 'authored schemaVersion'; Property = 'schemaVersion'; Value = 1; Code = 'AVM_METADATA_SCHEMA' }
        @{ Case = 'authored status'; Property = 'status'; Value = 'Available'; Code = 'AVM_METADATA_SCHEMA' }
    ) {
        param($Property, $Value, $Remove, $Code)
        $fixture = New-MetadataFixture
        $fixture.Data.canonicalType = 'Oracle.Database/cloudVmClusters'
        if ($Remove) { $fixture.Data.Remove($Property) }
        else { $fixture.Data[$Property] = $Value }
        $parameters = $fixture.Parameters
        $result = Test-AvmModuleMetadata @parameters -InputObject $fixture.Data
        $result.Status | Should -Be 'fail'
        $result.Issues[0].Code | Should -Be $Code
        { Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data } | Should -Throw
        Test-Path -LiteralPath $fixture.MetadataPath | Should -BeFalse
    }

    It 'preserves telemetry requirements for <Ecosystem>, child=<Child>, published=<Published>, instrumented=<Instrumented>' -TestCases @(
        @{ Ecosystem = 'bicep'; Child = $false; Published = $false; Instrumented = $false; Status = 'fail' }
        @{ Ecosystem = 'bicep'; Child = $true; Published = $false; Instrumented = $false; Status = 'pass' }
        @{ Ecosystem = 'bicep'; Child = $true; Published = $true; Instrumented = $false; Status = 'fail' }
        @{ Ecosystem = 'bicep'; Child = $true; Published = $false; Instrumented = $true; Status = 'fail' }
        @{ Ecosystem = 'terraform'; Child = $false; Published = $false; Instrumented = $false; Status = 'fail' }
        @{ Ecosystem = 'terraform'; Child = $true; Published = $false; Instrumented = $false; Status = 'fail' }
    ) {
        param($Ecosystem, $Child, $Published, $Instrumented, $Status)
        $fixture = New-MetadataFixture -Ecosystem $Ecosystem -ChildModule:$Child
        $fixture.Data.canonicalType = 'Oracle.Database/cloudVmClusters'
        $fixture.Data.Remove('telemetryIdPrefix')
        if ($Ecosystem -eq 'bicep' -and -not $Instrumented) {
            [System.IO.File]::WriteAllText($fixture.SourcePath, "metadata name = 'Storage Accounts'`nmetadata description = 'Deploys a Storage Account.'`n")
        }
        if ($Published) {
            [System.IO.File]::WriteAllText((Join-Path $fixture.Root 'version.json'), '{"version":"1.0.0"}')
        }
        $parameters = $fixture.Parameters
        (Test-AvmModuleMetadata @parameters -InputObject $fixture.Data).Status | Should -Be $Status
        if ($Status -eq 'pass') {
            $result = Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data
            $result.Metadata.Contains('owners') | Should -BeFalse
            $result.Metadata.Contains('telemetryIdPrefix') | Should -BeFalse
        }
        elseif ($Ecosystem -eq 'bicep') {
            Mock Get-AvmCatalogTelemetryPrefix { @() } -ModuleName Avm.Authoring
            $plan = Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data -WhatIf
            $plan.Metadata.telemetryIdPrefix | Should -MatchExactly '^46d3xbcp\.res\.[0-9a-f]{7}$'
            (Test-AvmModuleMetadata @parameters -InputObject $plan.Metadata).Status | Should -Be 'pass'
            Test-Path -LiteralPath $fixture.MetadataPath | Should -BeFalse
        }
        else {
            { Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data -WhatIf } | Should -Throw
        }
    }

    It 'does not treat an Oracle ARM type as a <ModuleType> taxonomy' -TestCases @(
        @{ ModuleType = 'pattern' }
        @{ ModuleType = 'utility' }
    ) {
        param($ModuleType)
        $fixture = New-MetadataFixture
        $fixture.Data.canonicalType = 'Oracle.Database/autonomousDatabases'
        $parameters = $fixture.Parameters
        $parameters.ModuleType = $ModuleType
        $result = Test-AvmModuleMetadata @parameters -InputObject $fixture.Data
        $result.Status | Should -Be 'fail'
        $result.Issues.Code | Should -Contain 'AVM_METADATA_KIND'
    }

    It 'rejects malformed ARM canonical types for roots and reduced children: <Canonical>' -TestCases @(
        @{ Canonical = 'Oracle.Database' }
        @{ Canonical = 'oracle.Database/cloudVmClusters' }
        @{ Canonical = 'Oracle.database/cloudVmClusters' }
        @{ Canonical = 'Oracle.Other/cloudVmClusters' }
        @{ Canonical = 'Oracle.Database.Extra/cloudVmClusters' }
        @{ Canonical = 'Contoso.Database/cloudVmClusters' }
        @{ Canonical = 'Microsoft.Oracle.Database/cloudVmClusters' }
        @{ Canonical = 'Oracle.Database//cloudVmClusters' }
        @{ Canonical = 'Oracle.Database/cloudVmClusters/' }
        @{ Canonical = 'Oracle.Database/cloudVmClusters/../autonomousDatabases' }
        @{ Canonical = 'Oracle.Database/cloudVmClusters/Microsoft.Insights/diagnosticSettings' }
        @{ Canonical = 'Microsoft.Storage/storageAccounts/Microsoft.Insights/diagnosticSettings' }
    ) {
        param($Canonical)
        foreach ($child in @($false, $true)) {
            $fixture = New-MetadataFixture -ChildModule:$child
            $fixture.Data.canonicalType = $Canonical
            $parameters = $fixture.Parameters
            $result = Test-AvmModuleMetadata @parameters -InputObject $fixture.Data
            $result.Status | Should -Be 'fail'
            $result.Issues[0].Code | Should -Be 'AVM_METADATA_SCHEMA'
            { Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data } | Should -Throw
            Test-Path -LiteralPath $fixture.MetadataPath | Should -BeFalse
        }
    }
}

Describe 'Component: shared module metadata schema' -Tag Component {
    It 'accepts both ecosystems and root/child shapes: <Ecosystem>, child=<Child>' -TestCases @(
        @{ Ecosystem = 'bicep'; Child = $false }
        @{ Ecosystem = 'bicep'; Child = $true }
        @{ Ecosystem = 'terraform'; Child = $false }
        @{ Ecosystem = 'terraform'; Child = $true }
    ) {
        param($Ecosystem, $Child)
        $fixture = New-MetadataFixture -Ecosystem $Ecosystem -ChildModule:$Child
        Save-MetadataFixture -Fixture $fixture
        $parameters = $fixture.Parameters
        $result = Test-AvmModuleMetadata @parameters
        $result.Status | Should -BeExactly 'pass'
        $result.Metadata.canonicalType | Should -BeExactly 'Microsoft.Storage/storageAccounts'
        $result.Issues.Count | Should -Be 0
        $result.Metadata.Contains('schemaVersion') | Should -BeFalse
        $result.Metadata.Contains('tier') | Should -BeFalse
        $result.Metadata.Contains('owners') | Should -Be (-not $Child)
    }

    It 'accepts Terraform monorepo identity only at a Terraform root' {
        $fixture = New-MetadataFixture -Ecosystem terraform
        $fixture.Data.moduleId = 'avm-res-example'
        $fixture.Data.repository = 'Azure/terraform-azurerm-avm-res-example'

        $parameters = $fixture.Parameters
        (Test-AvmModuleMetadata @parameters -InputObject $fixture.Data).Status |
            Should -Be 'pass'
        $fixture.Data.registryAddress = 'Azure/avm-res-example/azurerm'
        (Test-AvmModuleMetadata @parameters -InputObject $fixture.Data).Status |
            Should -Be 'fail'
        { Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data } |
            Should -Throw
        $fixture.Data.Remove('registryAddress')

        $parameters.Ecosystem = 'bicep'
        $parameters.ModuleType = 'resource'
        $fixture.Data['$schema'] = 'https://raw.githubusercontent.com/Azure/azure-verified-modules-tools/main/src/Avm.Authoring/Resources/Schemas/v1/avm-module-metadata.schema.json'
        $fixture.Data.telemetryIdPrefix = '46d3xbcp.res.a1b2c3d'
        (Test-AvmModuleMetadata @parameters -InputObject $fixture.Data).Status |
            Should -Be 'fail'

        $child = New-MetadataFixture -Ecosystem terraform -ChildModule
        $child.Data.moduleId = 'avm-res-example'
        $child.Data.repository = 'Azure/terraform-azurerm-avm-res-example'
        $childParameters = $child.Parameters
        (Test-AvmModuleMetadata @childParameters -InputObject $child.Data).Status |
            Should -Be 'fail'
    }

    It 'validates metadata without network access: <Ecosystem>, child=<Child>' -TestCases @(
        @{ Ecosystem = 'bicep'; Child = $false }
        @{ Ecosystem = 'bicep'; Child = $true }
        @{ Ecosystem = 'terraform'; Child = $false }
        @{ Ecosystem = 'terraform'; Child = $true }
    ) {
        param($Ecosystem, $Child)
        $fixture = New-MetadataFixture -Ecosystem $Ecosystem -ChildModule:$Child
        Save-MetadataFixture -Fixture $fixture
        $offlineScript = @'
$ErrorActionPreference = 'Stop'
$socket = [System.Net.Sockets.Socket]::new(
    [System.Net.Sockets.AddressFamily]::InterNetwork,
    [System.Net.Sockets.SocketType]::Stream,
    [System.Net.Sockets.ProtocolType]::Tcp)
try {
    # Reserve a non-listening loopback port so schema downloads cannot succeed.
    $socket.Bind([System.Net.IPEndPoint]::new([System.Net.IPAddress]::Loopback, 0))
    [System.Net.Http.HttpClient]::DefaultProxy = [System.Net.WebProxy]::new("http://$($socket.LocalEndPoint)")
    Import-Module -Name $env:AVM_METADATA_TEST_MODULE -Force
    $parameters = $env:AVM_METADATA_TEST_PARAMETERS | ConvertFrom-Json -AsHashtable
    $valid = Test-AvmModuleMetadata @parameters
    $metadata = Get-Content -LiteralPath (Join-Path $parameters.Path 'metadata.json') -Raw |
        ConvertFrom-Json -AsHashtable
    $null = $metadata.Remove('canonicalType')
    $invalid = Test-AvmModuleMetadata @parameters -InputObject $metadata
    @{ Valid = $valid; Invalid = $invalid } | ConvertTo-Json -Depth 20 -Compress
}
finally {
    $socket.Dispose()
}
'@
        $process = InModuleScope Avm.Authoring -Parameters @{
            Script             = $offlineScript
            ModulePath         = Join-Path $moduleRoot 'Avm.Authoring.psd1'
            MetadataParameters = $fixture.Parameters | ConvertTo-Json -Compress
        } {
            param($Script, $ModulePath, $MetadataParameters)
            Invoke-AvmProcess -FilePath (Get-Process -Id $PID).Path `
                -ArgumentList @('-NoLogo', '-NoProfile', '-NonInteractive', '-Command', $Script) `
                -EnvVars @{
                    AVM_OFFLINE                  = '1'
                    AVM_METADATA_TEST_MODULE     = $ModulePath
                    AVM_METADATA_TEST_PARAMETERS = $MetadataParameters
                } -TimeoutSec 120 -IgnoreExitCode
        }
        $process.ExitCode | Should -Be 0 -Because $process.StdErr
        $results = $process.StdOut | ConvertFrom-Json -AsHashtable
        $results.Valid.Status | Should -BeExactly 'pass' -Because $process.StdOut
        $results.Valid.Issues | Should -HaveCount 0
        $results.Invalid.Status | Should -BeExactly 'fail'
        $results.Invalid.Issues.Code | Should -Contain 'AVM_METADATA_SCHEMA'
    }

    It 'accepts team-only ownership without storing personal names' {
        $fixture = New-MetadataFixture
        $fixture.Data.owners = @('@Azure/avm-core-modules', '@Other-org/team-name')
        Save-MetadataFixture -Fixture $fixture
        $parameters = $fixture.Parameters
        (Test-AvmModuleMetadata @parameters).Status | Should -Be 'pass'
    }

    It 'initializes single-segment <ModuleType> metadata for <Ecosystem>, child=<Child>' -TestCases @(
        foreach ($ecosystem in @('bicep', 'terraform')) {
            foreach ($kind in @('pattern', 'utility')) {
                foreach ($child in @($false, $true)) {
                    @{ Ecosystem = $ecosystem; ModuleType = $kind; Child = $child }
                }
            }
        }
    ) {
        param($Ecosystem, $ModuleType, $Child)
        $fixture = New-MetadataFixture -Ecosystem $Ecosystem -ModuleType $ModuleType -ChildModule:$Child
        $fixture.Data.canonicalType = if ($ModuleType -eq 'pattern') { 'alz' } else { 'naming' }
        if ($ModuleType -eq 'utility') {
            $fixture.Data.Remove('telemetryIdPrefix')
            if ($Ecosystem -eq 'bicep') {
                [System.IO.File]::WriteAllText($fixture.SourcePath, "metadata name = 'Storage Accounts'`nmetadata description = 'Deploys a Storage Account.'`n")
            }
        }
        $parameters = $fixture.Parameters
        $before = [System.IO.File]::ReadAllBytes($fixture.SourcePath)
        $result = Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data
        $result.PlannedFiles | Should -Be @('metadata.json')
        $result.Metadata.canonicalType | Should -BeExactly $fixture.Data.canonicalType
        $result.Metadata.Contains('owners') | Should -Be (-not $Child)
        $result.Metadata.Contains('telemetryIdPrefix') | Should -Be ($ModuleType -eq 'pattern')
        (Test-AvmModuleMetadata @parameters -CheckSource:($Ecosystem -eq 'bicep')).Status | Should -Be 'pass'
        (Get-AvmModuleMetadata @parameters).Metadata.canonicalType | Should -BeExactly $fixture.Data.canonicalType
        (Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data).Changed | Should -BeFalse
        [System.IO.File]::ReadAllBytes($fixture.SourcePath) | Should -Be $before
        Test-Path -LiteralPath (Join-Path $fixture.Root 'main.metadata.tf') | Should -BeFalse
    }

    It 'rejects empty or unsafe non-resource canonical types: <Case>' -TestCases @(
        @{ Case = 'empty'; Canonical = '' }
        @{ Case = 'whitespace'; Canonical = ' ' }
        @{ Case = 'uppercase'; Canonical = 'Naming' }
        @{ Case = 'underscore'; Canonical = 'naming_helper' }
        @{ Case = 'traversal'; Canonical = '../naming' }
        @{ Case = 'child traversal'; Canonical = 'naming/..' }
        @{ Case = 'absolute path'; Canonical = '/naming' }
        @{ Case = 'trailing slash'; Canonical = 'naming/' }
        @{ Case = 'empty segment'; Canonical = 'naming//child' }
        @{ Case = 'backslash'; Canonical = 'naming\child' }
    ) {
        param($Canonical)
        foreach ($kind in @('pattern', 'utility')) {
            $fixture = New-MetadataFixture -ModuleType $kind
            $fixture.Data.canonicalType = $Canonical
            $parameters = $fixture.Parameters
            $result = Test-AvmModuleMetadata @parameters -InputObject $fixture.Data
            $result.Status | Should -Be 'fail'
            $result.Issues[0].Code | Should -Be 'AVM_METADATA_SCHEMA'
            { Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data } | Should -Throw
            Test-Path -LiteralPath $fixture.MetadataPath | Should -BeFalse
        }
    }

    It 'preserves many individual and team owners without an ownership limit' {
        $fixture = New-MetadataFixture
        $fixture.Data.owners = @('first-owner', '@Azure/team-one', 'second-owner', 'third-owner', '@Azure/team-two', 'fourth-owner')
        $parameters = $fixture.Parameters
        $null = Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data
        $result = Test-AvmModuleMetadata @parameters
        $result.Status | Should -Be 'pass'
        $result.Metadata.owners |
            Should -Be @('first-owner', '@Azure/team-one', 'second-owner', 'third-owner', '@Azure/team-two', 'fourth-owner')
    }

    It 'preserves optional historical identifiers for <Ecosystem> child=<Child>' -TestCases @(
        foreach ($ecosystem in @('bicep', 'terraform')) {
            foreach ($child in @($false, $true)) {
                @{ Ecosystem = $ecosystem; Child = $child }
            }
        }
    ) {
        param($Ecosystem, $Child)
        $fixture = New-MetadataFixture -Ecosystem $Ecosystem -ChildModule:$Child
        $marker = if ($Ecosystem -eq 'bicep') { '46d3xbcp' } else { '46d3xtrf' }
        $previous = @("$marker.res.previous-one", "$marker.res.previous-two")
        $fixture.Data.alternativeTelemetryIdPrefixes = $previous
        $parameters = $fixture.Parameters

        $result = Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data

        $result.Metadata.alternativeTelemetryIdPrefixes | Should -Be $previous
        $onDisk = Get-Content -LiteralPath $fixture.MetadataPath -Raw | ConvertFrom-Json -AsHashtable
        $onDisk.alternativeTelemetryIdPrefixes | Should -Be $previous
        $onDisk.Contains('schemaVersion') | Should -BeFalse
        (Test-AvmModuleMetadata @parameters).Status | Should -Be 'pass'
    }

    It 'accepts descriptive Terraform history without relaxing the current seven-hex prefix' {
        $fixture = New-MetadataFixture
        $parameters = $fixture.Parameters
        $currentPrefix = $fixture.Data.telemetryIdPrefix
        $fixture.Data.alternativeTelemetryIdPrefixes = @(
            '46d3xtrf.res.previous_module-name',
            ('46d3xtrf.res.' + ('a' * 46))
        )

        (Test-AvmModuleMetadata @parameters -InputObject $fixture.Data).Status | Should -Be 'pass'

        $fixture.Data.telemetryIdPrefix = '46d3xtrf.res.previous_module-name'
        $invalidCurrent = Test-AvmModuleMetadata @parameters -InputObject $fixture.Data
        $invalidCurrent.Status | Should -Be 'fail'
        $invalidCurrent.Issues.Code | Should -Contain 'AVM_METADATA_SCHEMA'

        $fixture.Data.telemetryIdPrefix = $currentPrefix
        $fixture.Data.alternativeTelemetryIdPrefixes = @(('46d3xtrf.res.' + ('a' * 47)))
        $invalidHistory = Test-AvmModuleMetadata @parameters -InputObject $fixture.Data
        $invalidHistory.Status | Should -Be 'fail'
        $invalidHistory.Issues.Code | Should -Contain 'AVM_METADATA_SCHEMA'
    }

    It 'rejects invalid historical telemetry values without rejecting absent or empty arrays' {
        $fixture = New-MetadataFixture -Ecosystem bicep
        $parameters = $fixture.Parameters
        (Test-AvmModuleMetadata @parameters -InputObject $fixture.Data).Status | Should -Be 'pass'
        $fixture.Data.alternativeTelemetryIdPrefixes = @()
        (Test-AvmModuleMetadata @parameters -InputObject $fixture.Data).Status | Should -Be 'pass'

        foreach ($case in @(
                @{ Name = 'scalar'; Value = '46d3xbcp.res.previous'; Code = 'AVM_METADATA_SCHEMA' }
                @{ Name = 'null'; Value = $null; Code = 'AVM_METADATA_SCHEMA' }
                @{ Name = 'duplicate'; Value = @('46d3xbcp.res.previous', '46d3xbcp.res.previous'); Code = 'AVM_METADATA_SCHEMA' }
                @{ Name = 'empty'; Value = @(''); Code = 'AVM_METADATA_SCHEMA' }
                @{ Name = 'wrong ecosystem'; Value = @('46d3xtrf.res.previous'); Code = 'AVM_METADATA_TELEMETRY' }
                @{ Name = 'wrong kind'; Value = @('46d3xbcp.ptn.previous'); Code = 'AVM_METADATA_TELEMETRY' }
                @{ Name = 'overlong'; Value = @(('46d3xbcp.res.' + ('a' * 38))); Code = 'AVM_METADATA_SCHEMA' }
                @{ Name = 'current prefix'; Value = @($fixture.Data.telemetryIdPrefix); Code = 'AVM_METADATA_TELEMETRY' }
            )) {
            $fixture.Data.alternativeTelemetryIdPrefixes = $case.Value
            $result = Test-AvmModuleMetadata @parameters -InputObject $fixture.Data
            $result.Status | Should -Be 'fail' -Because $case.Name
            $result.Issues.Code | Should -Contain $case.Code
        }
    }

    It 'retains the exact historical Resource Graph prefix only for the Resource Graph module' {
        $fixture = New-MetadataFixture -Ecosystem bicep
        $fixture.Data.telemetryIdPrefix = '46d3xbcp.res.123abcd'
        $fixture.Data.canonicalType = 'Microsoft.ResourceGraph/queries'
        $fixture.Data.alternativeTelemetryIdPrefixes = @('46d3xbcp.resourcegraph-query')
        $parameters = $fixture.Parameters
        (Test-AvmModuleMetadata @parameters -InputObject $fixture.Data).Status | Should -Be 'pass'

        $fixture.Data.canonicalType = 'Microsoft.Storage/storageAccounts'
        $result = Test-AvmModuleMetadata @parameters -InputObject $fixture.Data
        $result.Status | Should -Be 'fail'
        $result.Issues.Code | Should -Contain 'AVM_METADATA_TELEMETRY'
    }

    It 'rejects invalid authored fields: <Case>' -TestCases @(
        @{ Case = 'removed tier'; Property = 'tier'; Value = 'core' }
        @{ Case = 'removed maintained tier'; Property = 'tier'; Value = 'maintained' }
        @{ Case = 'removed schemaVersion'; Property = 'schemaVersion'; Value = 1 }
        @{ Case = 'future schemaVersion'; Property = 'schemaVersion'; Value = 2 }
        @{ Case = 'missing reference'; Property = '$schema'; Remove = $true }
        @{ Case = 'foreign reference'; Property = '$schema'; Value = 'https://example.invalid/schema.json' }
        @{ Case = 'derived module type'; Property = 'moduleType'; Value = 'resource' }
        @{ Case = 'derived parent'; Property = 'parentModule'; Value = 'parent' }
        @{ Case = 'derived status'; Property = 'status'; Value = 'deprecated' }
        @{ Case = 'derived deprecation'; Property = 'deprecated'; Value = $true }
        @{ Case = 'empty description'; Property = 'moduleDescription'; Value = '' }
        @{ Case = 'whitespace name'; Property = 'moduleDisplayName'; Value = ' ' }
        @{ Case = 'wrong canonical kind'; Property = 'canonicalType'; Value = 'types/example' }
        @{ Case = 'single non-resource canonical'; Property = 'canonicalType'; Value = 'naming' }
        @{ Case = 'invalid canonical'; Property = 'canonicalType'; Value = 'Microsoft.Storage' }
        @{ Case = 'wrong ecosystem'; Property = 'telemetryIdPrefix'; Value = '46d3xbcp.res.storage-storageaccount' }
        @{ Case = 'wrong telemetry kind'; Property = 'telemetryIdPrefix'; Value = '46d3xtrf.ptn.abcdef0' }
        @{ Case = 'missing telemetry'; Property = 'telemetryIdPrefix'; Remove = $true }
        @{ Case = 'missing owners'; Property = 'owners'; Remove = $true }
        @{ Case = 'legacy nested owners'; Property = 'owners'; Value = @{ individuals = @(@{ githubHandle = 'owner' }); team = '@Azure/team' } }
        @{ Case = 'owner object'; Property = 'owners'; Value = @(@{ githubHandle = 'owner' }) }
        @{ Case = 'owner PII'; Property = 'owners'; Value = @(@{ githubHandle = 'owner'; displayName = 'Personal Name' }) }
        @{ Case = 'scalar owners'; Property = 'owners'; Value = 'owner' }
        @{ Case = 'null owners'; Property = 'owners'; Value = $null }
        @{ Case = 'duplicate individual'; Property = 'owners'; Value = @('owner', 'owner') }
        @{ Case = 'duplicate team'; Property = 'owners'; Value = @('@Azure/team', '@Azure/team') }
        @{ Case = 'duplicate handle casing'; Property = 'owners'; Value = @('owner', 'Owner') }
        @{ Case = 'duplicate team casing'; Property = 'owners'; Value = @('@Azure/team', '@azure/team') }
        @{ Case = 'invalid team'; Property = 'owners'; Value = @('Azure/team') }
        @{ Case = 'duplicate alternative'; Property = 'alternativeNames'; Value = @('Storage', 'Storage') }
    ) {
        param($Property, $Value, $Remove)
        $fixture = New-MetadataFixture
        if ($Remove) {
            $fixture.Data.Remove($Property)
        }
        else {
            $fixture.Data[$Property] = $Value
        }
        Save-MetadataFixture -Fixture $fixture
        $parameters = $fixture.Parameters
        $result = Test-AvmModuleMetadata @parameters
        $result.Status | Should -Be 'fail'
        $result.Issues.Count | Should -BeGreaterThan 0
    }

    It 'rejects invalid owner tokens: <Case>' -TestCases @(
        @{ Case = 'empty token'; Token = '' }
        @{ Case = 'whitespace'; Token = ' ' }
        @{ Case = 'personal name'; Token = 'Owner Name' }
        @{ Case = 'prefixed individual'; Token = '@owner' }
        @{ Case = 'individual underscore'; Token = 'owner_name' }
        @{ Case = 'individual leading hyphen'; Token = '-owner' }
        @{ Case = 'individual trailing hyphen'; Token = 'owner-' }
        @{ Case = 'individual consecutive hyphens'; Token = 'owner--name' }
        @{ Case = 'individual trailing newline'; Token = "owner`n" }
        @{ Case = 'overlong individual'; Token = ('a' * 40) }
        @{ Case = 'unqualified team'; Token = 'Azure/team' }
        @{ Case = 'missing organization'; Token = '@/team' }
        @{ Case = 'missing team'; Token = '@Azure/' }
        @{ Case = 'extra team segment'; Token = '@Azure/team/extra' }
        @{ Case = 'invalid organization'; Token = '@Azure_org/team' }
        @{ Case = 'organization leading hyphen'; Token = '@-Azure/team' }
        @{ Case = 'organization trailing hyphen'; Token = '@Azure-/team' }
        @{ Case = 'organization consecutive hyphens'; Token = '@Azure--org/team' }
        @{ Case = 'team uppercase slug'; Token = '@Azure/Team' }
        @{ Case = 'team underscore'; Token = '@Azure/team_name' }
        @{ Case = 'team leading hyphen'; Token = '@Azure/-team' }
        @{ Case = 'team trailing hyphen'; Token = '@Azure/team-' }
        @{ Case = 'team consecutive hyphens'; Token = '@Azure/team--name' }
        @{ Case = 'team trailing newline'; Token = "@Azure/team`n" }
        @{ Case = 'null token'; Token = $null }
        @{ Case = 'numeric token'; Token = 123 }
        @{ Case = 'nested array'; Token = @('owner') }
    ) {
        param($Token)
        $fixture = New-MetadataFixture
        $fixture.Data.owners = , $Token
        Save-MetadataFixture -Fixture $fixture
        $parameters = $fixture.Parameters
        $result = Test-AvmModuleMetadata @parameters
        $result.Status | Should -Be 'fail'
        $result.Issues[0].Code | Should -Be 'AVM_METADATA_SCHEMA'
    }

    It 'accepts the existing individual handle length boundaries and qualified team syntax' {
        $fixture = New-MetadataFixture
        $fixture.Data.owners = @('a', ('b' * 39), 'Owner-One', '@Example-org/a-team', '@3Org/1-team')
        Save-MetadataFixture -Fixture $fixture
        $parameters = $fixture.Parameters
        $result = Test-AvmModuleMetadata @parameters
        $result.Status | Should -Be 'pass'
        $result.Metadata.owners | Should -Be $fixture.Data.owners
    }

    It 'accepts one-letter and underscore ARM child type segments: <CanonicalType>' -TestCases @(
        @{ CanonicalType = 'Microsoft.Storage/storageAccounts/a' }
        @{ CanonicalType = 'Microsoft.Example/a_b/c' }
    ) {
        param($CanonicalType)
        $fixture = New-MetadataFixture -ChildModule
        $fixture.Data.canonicalType = $CanonicalType
        Save-MetadataFixture -Fixture $fixture
        $parameters = $fixture.Parameters
        (Test-AvmModuleMetadata @parameters).Status | Should -Be 'pass'
    }

    It 'enforces each transport limit at the exact boundary: <Ecosystem> length <Length>' -TestCases @(
        @{ Ecosystem = 'bicep'; Length = 50; Status = 'pass' }
        @{ Ecosystem = 'bicep'; Length = 51; Status = 'fail' }
        @{ Ecosystem = 'terraform'; Length = 20; Status = 'pass' }
        @{ Ecosystem = 'terraform'; Length = 21; Status = 'fail' }
    ) {
        param($Ecosystem, $Length, $Status)
        $fixture = New-MetadataFixture -Ecosystem $Ecosystem
        $fixture.Data.telemetryIdPrefix = $fixture.Data.telemetryIdPrefix.PadRight($Length, 'a')
        Save-MetadataFixture -Fixture $fixture
        $parameters = $fixture.Parameters
        (Test-AvmModuleMetadata @parameters).Status | Should -Be $Status
    }

    It 'rejects a noncanonical Terraform identity suffix: <Prefix>' -TestCases @(
        @{ Prefix = '46d3xtrf.res.abcdeF0' }
        @{ Prefix = '46d3xtrf.res.abcdefg' }
        @{ Prefix = '46d3xtrf.res.abcdef' }
        @{ Prefix = '46d3xtrf.res.abcdef00' }
    ) {
        param($Prefix)
        $fixture = New-MetadataFixture -Ecosystem terraform
        $fixture.Data.telemetryIdPrefix = $Prefix
        Save-MetadataFixture -Fixture $fixture
        $parameters = $fixture.Parameters
        (Test-AvmModuleMetadata @parameters).Status | Should -Be 'fail'
    }

    It 'requires telemetry for patterns but permits a utility without telemetry' {
        foreach ($kind in @('pattern', 'utility')) {
            $fixture = New-MetadataFixture -ModuleType $kind
            $fixture.Data.Remove('telemetryIdPrefix')
            Save-MetadataFixture -Fixture $fixture
            $parameters = $fixture.Parameters
            $expected = if ($kind -eq 'utility') { 'pass' } else { 'fail' }
            (Test-AvmModuleMetadata @parameters).Status | Should -Be $expected
        }
    }

    It 'preserves single-segment pattern telemetry requirements for <Ecosystem>, child=<Child>, published=<Published>' -TestCases @(
        @{ Ecosystem = 'terraform'; Child = $false; Published = $false; Status = 'fail' }
        @{ Ecosystem = 'terraform'; Child = $true; Published = $false; Status = 'fail' }
        @{ Ecosystem = 'bicep'; Child = $false; Published = $false; Status = 'fail' }
        @{ Ecosystem = 'bicep'; Child = $true; Published = $false; Status = 'pass' }
        @{ Ecosystem = 'bicep'; Child = $true; Published = $true; Status = 'fail' }
    ) {
        param($Ecosystem, $Child, $Published, $Status)
        $fixture = New-MetadataFixture -Ecosystem $Ecosystem -ModuleType pattern -ChildModule:$Child
        $fixture.Data.canonicalType = 'alz'
        $fixture.Data.Remove('telemetryIdPrefix')
        if ($Ecosystem -eq 'bicep') {
            [System.IO.File]::WriteAllText($fixture.SourcePath, "metadata name = 'Storage Accounts'`nmetadata description = 'Deploys a Storage Account.'`n")
        }
        if ($Published) {
            [System.IO.File]::WriteAllText((Join-Path $fixture.Root 'version.json'), '{"version":"1.0.0"}')
        }
        $parameters = $fixture.Parameters
        $result = Test-AvmModuleMetadata @parameters -InputObject $fixture.Data
        $result.Status | Should -Be $Status
        if ($Status -eq 'fail') {
            $result.Issues[0].Code | Should -Be 'AVM_METADATA_TELEMETRY'
        }
    }

    It 'allows empty owners without inventing a team or person' {
        $fixture = New-MetadataFixture
        $fixture.Data.owners = @()
        $parameters = $fixture.Parameters
        $null = Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data
        $result = Test-AvmModuleMetadata @parameters
        $result.Status | Should -Be 'pass'
        ($result.Metadata.owners -is [array]) | Should -BeTrue
        $result.Metadata.owners | Should -HaveCount 0
    }

    It 'omits telemetry only for Bicep children that are unpublished and uninstrumented' {
        $fixture = New-MetadataFixture -Ecosystem bicep -ChildModule
        $fixture.Data.Remove('telemetryIdPrefix')
        [System.IO.File]::WriteAllText($fixture.SourcePath, "metadata name = 'Storage Accounts'`nmetadata description = 'Deploys a Storage Account.'`n")
        Save-MetadataFixture -Fixture $fixture
        $parameters = $fixture.Parameters
        (Test-AvmModuleMetadata @parameters -CheckSource).Status | Should -Be 'pass'
        [System.IO.File]::WriteAllText((Join-Path $fixture.Root 'version.json'), '{"version":"1.0.0"}')
        (Test-AvmModuleMetadata @parameters).Status | Should -Be 'fail'
    }

    It 'accepts existing underscore telemetry identifiers without changing their value' {
        $fixture = New-MetadataFixture -Ecosystem bicep
        $fixture.Data.telemetryIdPrefix = '46d3xbcp.res.authz-policyassignment_mgscope'
        Save-MetadataFixture -Fixture $fixture
        $parameters = $fixture.Parameters
        $result = Test-AvmModuleMetadata @parameters
        $result.Status | Should -Be 'pass'
        $result.Metadata.telemetryIdPrefix | Should -BeExactly $fixture.Data.telemetryIdPrefix
    }

    It 'limits the exact legacy Resource Graph prefix to its existing Bicep resource identity' {
        $fixture = New-MetadataFixture -Ecosystem bicep
        $fixture.Data.telemetryIdPrefix = '46d3xbcp.resourcegraph-query'
        $fixture.Data.canonicalType = 'Microsoft.ResourceGraph/queries'
        Save-MetadataFixture -Fixture $fixture
        $parameters = $fixture.Parameters
        (Test-AvmModuleMetadata @parameters).Status | Should -Be 'pass'
        $fixture.Data.canonicalType = 'Microsoft.Storage/storageAccounts'
        Save-MetadataFixture -Fixture $fixture
        (Test-AvmModuleMetadata @parameters).Status | Should -Be 'fail'
    }

    It 'does not confuse the reduced child shape with a root' {
        $fixture = New-MetadataFixture -ChildModule
        Save-MetadataFixture -Fixture $fixture
        $parameters = $fixture.Parameters
        $parameters.ChildModule = $false
        (Test-AvmModuleMetadata @parameters).Status | Should -Be 'fail'
    }

    It 'rejects root-only or removed properties on a child: <Property>' -TestCases @(
        @{ Property = 'owners'; Value = @() }
        @{ Property = 'tier'; Value = 'core' }
        @{ Property = 'schemaVersion'; Value = 1 }
        @{ Property = 'alternativeNames'; Value = @('Storage') }
        @{ Property = 'comments'; Value = '' }
    ) {
        param($Property, $Value)
        $fixture = New-MetadataFixture -ChildModule
        $fixture.Data[$Property] = $Value
        Save-MetadataFixture -Fixture $fixture
        $parameters = $fixture.Parameters
        $result = Test-AvmModuleMetadata @parameters
        $result.Status | Should -Be 'fail'
        $result.Issues[0].Code | Should -Be 'AVM_METADATA_SCHEMA'
    }

    It 'requires the versioned schema reference on a child' {
        $fixture = New-MetadataFixture -ChildModule
        $fixture.Data.Remove('$schema')
        Save-MetadataFixture -Fixture $fixture
        $parameters = $fixture.Parameters
        $result = Test-AvmModuleMetadata @parameters
        $result.Status | Should -Be 'fail'
        $result.Issues[0].Code | Should -Be 'AVM_METADATA_SCHEMA'
    }

    It 'reports missing or malformed metadata rather than passing or falling back' {
        $fixture = New-MetadataFixture
        $parameters = $fixture.Parameters
        (Test-AvmModuleMetadata @parameters).Issues[0].Code | Should -Be 'AVM_METADATA_MISSING'
        [System.IO.File]::WriteAllText($fixture.MetadataPath, '{"owners":[],}')
        (Test-AvmModuleMetadata @parameters).Issues[0].Code | Should -Be 'AVM_METADATA_JSON'
    }

    It 'rejects a BOM or invalid UTF-8 rather than validating a silently decoded replacement' {
        $fixture = New-MetadataFixture
        $parameters = $fixture.Parameters
        $json = $fixture.Data | ConvertTo-Json -Depth 20
        $bytes = [byte[]]@(239, 187, 191) + [System.Text.Encoding]::UTF8.GetBytes($json)
        [System.IO.File]::WriteAllBytes($fixture.MetadataPath, $bytes)
        (Test-AvmModuleMetadata @parameters).Status | Should -Be 'fail'
        [System.IO.File]::WriteAllBytes($fixture.MetadataPath, [byte[]]@(123, 34, 255, 34, 58, 49, 125))
        (Test-AvmModuleMetadata @parameters).Status | Should -Be 'fail'
    }

    It 'allows independent Bicep names and descriptions while validating source literals' {
        $fixture = New-MetadataFixture -Ecosystem bicep
        Save-MetadataFixture -Fixture $fixture
        $parameters = $fixture.Parameters
        $before = (Get-FileHash -LiteralPath $fixture.SourcePath).Hash
        (Test-AvmModuleMetadata @parameters -CheckSource).Status | Should -Be 'pass'
        $fixture.Data.moduleDisplayName = 'Catalog display name'
        Save-MetadataFixture -Fixture $fixture
        (Test-AvmModuleMetadata @parameters -CheckSource).Status | Should -Be 'pass'
        $fixture.Data.moduleDescription = 'A different description.'
        Save-MetadataFixture -Fixture $fixture
        $result = Test-AvmModuleMetadata @parameters -CheckSource
        $result.Status | Should -Be 'pass'
        $result.Issues | Should -HaveCount 0
        $result.Metadata.moduleDescription | Should -BeExactly 'A different description.'
        (Get-FileHash -LiteralPath $fixture.SourcePath).Hash | Should -Be $before
    }

    It 'still requires the authored Bicep <Case> literal when JSON descriptions differ' -TestCases @(
        @{ Case = 'name'; Source = "metadata description = 'Authored details.'`n"; Expected = 'metadata name' }
        @{ Case = 'description'; Source = "metadata name = 'Authored name'`n"; Expected = 'metadata description' }
        @{ Case = 'literal description'; Source = "metadata name = 'Authored name'`nmetadata description = concat('a', 'b')`n"; Expected = 'metadata description' }
    ) {
        param($Source, $Expected)
        $fixture = New-MetadataFixture -Ecosystem bicep
        $fixture.Data.moduleDescription = 'Catalog summary.'
        Save-MetadataFixture -Fixture $fixture
        [System.IO.File]::WriteAllText($fixture.SourcePath, $Source)
        $parameters = $fixture.Parameters

        $result = Test-AvmModuleMetadata @parameters -CheckSource
        $result.Status | Should -Be 'fail'
        $result.Issues[0].Code | Should -Be 'AVM_METADATA_SOURCE'
        $result.Issues[0].Message | Should -Match ([regex]::Escape($Expected))
    }

    It 'still requires telemetry metadata for an instrumented Bicep utility with an independent description' {
        $fixture = New-MetadataFixture -Ecosystem bicep -ModuleType utility
        $fixture.Data.Remove('telemetryIdPrefix')
        $fixture.Data.moduleDescription = 'Catalog summary.'
        Save-MetadataFixture -Fixture $fixture
        $parameters = $fixture.Parameters

        $result = Test-AvmModuleMetadata @parameters -CheckSource
        $result.Status | Should -Be 'fail'
        $result.Issues[0].Code | Should -Be 'AVM_METADATA_TELEMETRY'
    }

    It 'permits telemetry-free metadata-only Bicep children until they have a version' {
        $fixture = New-MetadataFixture -Ecosystem bicep -ChildModule
        $fixture.Data.Remove('telemetryIdPrefix')
        Save-MetadataFixture -Fixture $fixture
        Remove-Item -LiteralPath $fixture.SourcePath
        $parameters = $fixture.Parameters

        (Test-AvmModuleMetadata @parameters -CheckSource).Status | Should -Be 'pass'
        [System.IO.File]::WriteAllText((Join-Path $fixture.Root 'version.json'), '{"version":"1.0.0"}')
        $versioned = Test-AvmModuleMetadata @parameters -CheckSource
        $versioned.Status | Should -Be 'fail'
        $versioned.Issues[0].Code | Should -Be 'AVM_METADATA_TELEMETRY'
        $fixture.Data.telemetryIdPrefix = '46d3xbcp.res.storage-storageaccount'
        Save-MetadataFixture -Fixture $fixture
        $withPrefix = Test-AvmModuleMetadata @parameters -CheckSource
        $withPrefix.Status | Should -Be 'fail'
        $withPrefix.Issues[0].Code | Should -Be 'AVM_METADATA_SOURCE'
    }

    It 'rejects wrong-cased Bicep source rather than treating it as metadata-only' {
        $fixture = New-MetadataFixture -Ecosystem bicep
        Save-MetadataFixture -Fixture $fixture
        Remove-Item -LiteralPath $fixture.SourcePath
        [System.IO.File]::WriteAllText((Join-Path $fixture.Root 'Main.bicep'), "metadata name = 'Authored'`nmetadata description = 'Details.'`n")
        $parameters = $fixture.Parameters

        $result = Test-AvmModuleMetadata @parameters -CheckSource
        $result.Status | Should -Be 'fail'
        $result.Issues[0].Code | Should -Be 'AVM_METADATA_SOURCE'
        $result.Issues[0].Message | Should -Match 'exact casing'
    }
}

Describe 'Component: permanent metadata reader' -Tag Component {
    It 'reads existing <Ecosystem> metadata without changing source or metadata files' -TestCases @(
        @{ Ecosystem = 'bicep' }
        @{ Ecosystem = 'terraform' }
    ) {
        param($Ecosystem)
        $fixture = New-MetadataFixture -Ecosystem $Ecosystem
        Save-MetadataFixture -Fixture $fixture
        $parameters = $fixture.Parameters
        $before = [System.IO.File]::ReadAllBytes($fixture.MetadataPath)
        $sourceBefore = [System.IO.File]::ReadAllBytes($fixture.SourcePath)
        $result = Get-AvmModuleMetadata @parameters
        $result.Status | Should -Be 'pass'
        $result.Metadata.canonicalType | Should -BeExactly 'Microsoft.Storage/storageAccounts'
        [System.IO.File]::ReadAllBytes($fixture.MetadataPath) | Should -Be $before
        [System.IO.File]::ReadAllBytes($fixture.SourcePath) | Should -Be $sourceBefore
    }

    It 'reports a missing file without deriving values from source or indexes' {
        $fixture = New-MetadataFixture -Ecosystem bicep
        [System.IO.File]::WriteAllText((Join-Path $fixture.Root 'repository-metadata.csv'), 'invalid,ignored,index')
        $parameters = $fixture.Parameters
        $result = Get-AvmModuleMetadata @parameters
        $result.Status | Should -Be 'fail'
        $result.Issues[0].Code | Should -Be 'AVM_METADATA_MISSING'
        $result.Metadata | Should -BeNullOrEmpty
        Test-Path -LiteralPath $fixture.MetadataPath | Should -BeFalse
    }

    It 'has no migration parameters or packaged conversion helpers' {
        $command = Get-Command Get-AvmModuleMetadata -Module Avm.Authoring
        foreach ($parameterName in @('ModuleId', 'LegacyRecord', 'Override', 'OwnerGitHubHandle', 'InputObject')) {
            $command.Parameters.ContainsKey($parameterName) | Should -BeFalse
        }
        InModuleScope Avm.Authoring {
            foreach ($name in @('ConvertTo-AvmModuleMetadata', 'Get-AvmLegacyMetadataValue', 'Get-AvmMetadataSource', 'Get-AvmMetadataBackfillCandidate')) {
                Get-Command -Name $name -Module Avm.Authoring -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
            }
        }
    }

    It 'validates supplied values without reading or overwriting an existing file: <Case>' -TestCases @(
        @{ Case = 'invalid owner token'; Property = 'owners'; Value = @('@invalid-user') }
        @{ Case = 'nested owners'; Property = 'owners'; Value = @{ individuals = @(@{ githubHandle = 'owner' }) } }
        @{ Case = 'removed tier'; Property = 'tier'; Value = 'core' }
        @{ Case = 'removed schemaVersion'; Property = 'schemaVersion'; Value = 1 }
    ) {
        param($Property, $Value)
        $fixture = New-MetadataFixture
        [System.IO.File]::WriteAllText($fixture.MetadataPath, 'invalid existing JSON')
        $parameters = $fixture.Parameters
        $result = Test-AvmModuleMetadata @parameters -InputObject $fixture.Data
        $result.Status | Should -Be 'pass'
        [System.IO.File]::ReadAllText($fixture.MetadataPath) | Should -BeExactly 'invalid existing JSON'
        $fixture.Data[$Property] = $Value
        $invalid = Test-AvmModuleMetadata @parameters -InputObject $fixture.Data
        $invalid.Status | Should -Be 'fail'
        $invalid.Issues[0].Code | Should -Be 'AVM_METADATA_SCHEMA'
        [System.IO.File]::ReadAllText($fixture.MetadataPath) | Should -BeExactly 'invalid existing JSON'
    }

    It 'works from an isolated module copy with no repository-management migration directory' {
        $standalone = Join-Path $TestDrive 'standalone-package'
        $null = New-Item -ItemType Directory -Path $standalone
        Copy-Item -LiteralPath $moduleRoot -Destination $standalone -Recurse
        $manifest = Join-Path $standalone 'Avm.Authoring' 'Avm.Authoring.psd1'
        $fixture = New-MetadataFixture
        $parameters = $fixture.Parameters
        try {
            Remove-Module Avm.Authoring -Force
            Import-Module $manifest -Force
            (Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data).Changed | Should -BeTrue
            (Get-AvmModuleMetadata @parameters).Status | Should -Be 'pass'
            (Test-AvmModuleMetadata @parameters).Status | Should -Be 'pass'
            Test-Path -LiteralPath (Join-Path $standalone 'repository-management') | Should -BeFalse
        }
        finally {
            Remove-Module Avm.Authoring -Force
            Import-Module (Join-Path $moduleRoot 'Avm.Authoring.psd1') -Force
        }
    }
}

Describe 'Component: non-overwriting metadata initialization' -Tag Component {
    It 'honors the disable sentinel for both direct metadata commands' {
        $fixture = New-MetadataFixture
        $directory = Join-Path $fixture.Root '.avm'
        $null = New-Item -ItemType Directory -Path $directory
        [System.IO.File]::WriteAllText((Join-Path $directory '.disable'), '')
        $parameters = $fixture.Parameters
        { Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data } | Should -Throw '*disabled*'
        { Test-AvmModuleMetadata @parameters } | Should -Throw '*disabled*'
        Test-Path -LiteralPath $fixture.MetadataPath | Should -BeFalse
    }

    It 'rejects a directory colliding with the metadata file even under WhatIf' {
        $fixture = New-MetadataFixture
        $null = New-Item -ItemType Directory -Path $fixture.MetadataPath
        $parameters = $fixture.Parameters
        { Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data -WhatIf } | Should -Throw '*must be a file*'
    }

    It 'rejects incorrect metadata casing consistently on every filesystem' {
        $fixture = New-MetadataFixture
        $incorrectPath = Join-Path $fixture.Root 'Metadata.json'
        [System.IO.File]::WriteAllText($incorrectPath, '{}')
        $parameters = $fixture.Parameters
        (Test-AvmModuleMetadata @parameters).Issues[0].Code | Should -Be 'AVM_METADATA_CASE'
        { Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data -WhatIf } | Should -Throw '*exact casing*'
        [System.IO.File]::ReadAllText($incorrectPath) | Should -BeExactly '{}'
    }

    It 'writes strict UTF-8 without BOM, LF, and a trailing newline' {
        $fixture = New-MetadataFixture
        $parameters = $fixture.Parameters
        $result = Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data
        $result.Changed | Should -BeTrue
        $bytes = [System.IO.File]::ReadAllBytes($fixture.MetadataPath)
        $bytes[0] | Should -Be 123
        $bytes | Should -Not -Contain 13
        $bytes[-1] | Should -Be 10
        (Test-AvmModuleMetadata @parameters).Status | Should -Be 'pass'
    }

    It 'validates and plans <Ecosystem> under WhatIf without changing files' -TestCases @(
        @{ Ecosystem = 'terraform'; UpdateSource = $false; PlannedFiles = @('metadata.json') }
        @{ Ecosystem = 'bicep'; UpdateSource = $true; PlannedFiles = @('metadata.json', 'main.bicep') }
    ) {
        param($Ecosystem, $UpdateSource, $PlannedFiles)
        $fixture = New-MetadataFixture -Ecosystem $Ecosystem
        $parameters = $fixture.Parameters
        $before = [System.IO.File]::ReadAllBytes($fixture.SourcePath)
        $result = Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data -UpdateSource:$UpdateSource -WhatIf
        $result.Changed | Should -BeFalse
        $result.PlannedFiles | Should -Be $PlannedFiles
        Test-Path -LiteralPath $fixture.MetadataPath | Should -BeFalse
        [System.IO.File]::ReadAllBytes($fixture.SourcePath) | Should -Be $before
        @(Get-ChildItem -LiteralPath $fixture.Root -Force -File).Count | Should -Be 1
    }

    It 'preserves existing owner-authored metadata even when proposed values change' {
        $fixture = New-MetadataFixture
        Save-MetadataFixture -Fixture $fixture
        $before = [System.IO.File]::ReadAllText($fixture.MetadataPath)
        $fixture.Data.owners = @('@invalid-user')
        $parameters = $fixture.Parameters
        $result = Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data
        $result.Changed | Should -BeFalse
        $result.Metadata.owners | Should -Be @('azure-owner')
        [System.IO.File]::ReadAllText($fixture.MetadataPath) | Should -BeExactly $before
    }

    It 'does not rewrite <Ecosystem> source during metadata-only initialization and edits' -TestCases @(
        @{ Ecosystem = 'bicep' }
        @{ Ecosystem = 'terraform' }
    ) {
        param($Ecosystem)
        $fixture = New-MetadataFixture -Ecosystem $Ecosystem
        $parameters = $fixture.Parameters
        $before = [System.IO.File]::ReadAllBytes($fixture.SourcePath)
        $result = Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data
        $result.PlannedFiles | Should -Be @('metadata.json')
        [System.IO.File]::ReadAllBytes($fixture.SourcePath) | Should -Be $before
        $fixture.Data.owners = @('new-owner', '@Azure/new-team')
        $fixture.Data.canonicalType = 'Microsoft.Storage/storageAccounts/a'
        Save-MetadataFixture -Fixture $fixture
        (Get-AvmModuleMetadata @parameters).Status | Should -Be 'pass'
        (Test-AvmModuleMetadata @parameters).Status | Should -Be 'pass'
        (Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data).Changed | Should -BeFalse
        [System.IO.File]::ReadAllBytes($fixture.SourcePath) | Should -Be $before
        Test-Path -LiteralPath (Join-Path $fixture.Root 'main.metadata.tf') | Should -BeFalse
        @(Get-ChildItem -LiteralPath $fixture.Root -Force -File) | Should -HaveCount 2
    }

    It 'rejects invalid metadata values before writing anything: <Case>' -TestCases @(
        @{ Case = 'missing owners'; Property = 'owners'; Remove = $true }
        @{ Case = 'nested owners'; Property = 'owners'; Value = @{ individuals = @() } }
        @{ Case = 'owner object'; Property = 'owners'; Value = @(@{ githubHandle = 'owner' }) }
        @{ Case = 'removed tier'; Property = 'tier'; Value = 'core' }
        @{ Case = 'removed schemaVersion'; Property = 'schemaVersion'; Value = 1 }
    ) {
        param($Property, $Value, $Remove)
        $fixture = New-MetadataFixture
        if ($Remove) {
            $fixture.Data.Remove($Property)
        }
        else {
            $fixture.Data[$Property] = $Value
        }
        $parameters = $fixture.Parameters
        $before = [System.IO.File]::ReadAllBytes($fixture.SourcePath)
        { Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data } | Should -Throw
        Test-Path -LiteralPath $fixture.MetadataPath | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $fixture.Root 'main.metadata.tf') | Should -BeFalse
        [System.IO.File]::ReadAllBytes($fixture.SourcePath) | Should -Be $before
    }

    It 'does not replace invalid existing metadata with generated values' {
        $fixture = New-MetadataFixture
        [System.IO.File]::WriteAllText($fixture.MetadataPath, '{}')
        $parameters = $fixture.Parameters
        { Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data } | Should -Throw
        [System.IO.File]::ReadAllText($fixture.MetadataPath) | Should -BeExactly '{}'
    }

    It 'wires only the scoped Bicep telemetry value and is idempotent' {
        $fixture = New-MetadataFixture -Ecosystem bicep
        $fixture.Data.moduleDisplayName = 'Catalog display name'
        $fixture.Data.moduleDescription = 'Catalog summary distinct from authored source.'
        $parameters = $fixture.Parameters
        $result = Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data -UpdateSource
        $result.Changed | Should -BeTrue
        $source = [System.IO.File]::ReadAllText($fixture.SourcePath)
        $source | Should -Match ([regex]::Escape(
                "var telemetryIdPrefix = loadJsonContent('metadata.json', 'telemetryIdPrefix')"))
        $source | Should -Match ([regex]::Escape('${telemetryIdPrefix}.'))
        $source | Should -Not -Match 'avmTelemetryIdPrefix'
        $source | Should -Not -Match ([regex]::Escape("loadJsonContent('metadata.json')"))
        $source | Should -Match ([regex]::Escape("metadata name = 'Storage Accounts'"))
        $source | Should -Match ([regex]::Escape("metadata description = 'Deploys a Storage Account.'"))
        (Test-AvmModuleMetadata @parameters -CheckSource).Status | Should -Be 'pass'
        (Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data -UpdateSource).Changed | Should -BeFalse
        [System.IO.File]::ReadAllText($fixture.SourcePath) | Should -BeExactly $source
    }

    It 'preserves an existing <Form> telemetry reader and independent source description' -TestCases @(
        @{
            Form = 'registry'
            Declaration = "var telemetryIdPrefix = loadJsonContent('metadata.json', 'telemetryIdPrefix')"
            Reference = '${telemetryIdPrefix}'
        }
        @{
            Form = 'legacy'
            Declaration = "var avmTelemetryIdPrefix = loadJsonContent('metadata.json', '$.telemetryIdPrefix')"
            Reference = '${avmTelemetryIdPrefix}'
        }
    ) {
        param($Declaration, $Reference)
        $fixture = New-MetadataFixture -Ecosystem bicep
        $fixture.Data.moduleDescription = 'Catalog description separate from source.'
        Save-MetadataFixture -Fixture $fixture
        $source = [System.IO.File]::ReadAllText($fixture.SourcePath)
        $source = $source.Replace('param enableTelemetry bool = true', "$Declaration`nparam enableTelemetry bool = true")
        $source = $source.Replace($fixture.Data.telemetryIdPrefix, $Reference)
        [System.IO.File]::WriteAllText($fixture.SourcePath, $source)
        $before = [System.IO.File]::ReadAllBytes($fixture.SourcePath)
        $metadataBefore = [System.IO.File]::ReadAllBytes($fixture.MetadataPath)
        $parameters = $fixture.Parameters

        $result = Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data -UpdateSource

        $result.Status | Should -Be 'pass'
        $result.Changed | Should -BeFalse
        $result.PlannedFiles | Should -HaveCount 0
        [System.IO.File]::ReadAllBytes($fixture.SourcePath) | Should -Be $before
        [System.IO.File]::ReadAllBytes($fixture.MetadataPath) | Should -Be $metadataBefore
        (Test-AvmModuleMetadata @parameters -CheckSource).Status | Should -Be 'pass'
    }

    It 'rejects a conflicting existing <Form> variable before writing metadata' -TestCases @(
        @{ Form = 'registry'; VariableName = 'telemetryIdPrefix' }
        @{ Form = 'legacy'; VariableName = 'avmTelemetryIdPrefix' }
    ) {
        param($VariableName)
        $fixture = New-MetadataFixture -Ecosystem bicep
        $source = "var $VariableName = 'authored-other-value'`n" +
        [System.IO.File]::ReadAllText($fixture.SourcePath)
        [System.IO.File]::WriteAllText($fixture.SourcePath, $source)
        $before = [System.IO.File]::ReadAllBytes($fixture.SourcePath)
        $parameters = $fixture.Parameters

        { Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data -UpdateSource } |
            Should -Throw "*already defines $VariableName differently*"
        Test-Path -LiteralPath $fixture.MetadataPath | Should -BeFalse
        [System.IO.File]::ReadAllBytes($fixture.SourcePath) | Should -Be $before
    }

    It 'owner and canonical type changes never rewrite Bicep source after initialization' {
        $fixture = New-MetadataFixture -Ecosystem bicep
        $parameters = $fixture.Parameters
        $null = Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data -UpdateSource
        $before = (Get-FileHash -LiteralPath $fixture.SourcePath).Hash
        $fixture.Data.canonicalType = 'Microsoft.Storage/storageAccounts/blobServices'
        $fixture.Data.owners = @('new-owner', '@Azure/new-team')
        Save-MetadataFixture -Fixture $fixture
        (Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data -UpdateSource).Changed | Should -BeFalse
        (Get-FileHash -LiteralPath $fixture.SourcePath).Hash | Should -Be $before
    }

    It 'fails a conflicting explicit Bicep prefix before creating metadata' {
        $fixture = New-MetadataFixture -Ecosystem bicep
        $fixture.Data.telemetryIdPrefix = '46d3xbcp.res.different-prefix'
        $parameters = $fixture.Parameters
        $before = (Get-FileHash -LiteralPath $fixture.SourcePath).Hash
        { Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data -UpdateSource } |
            Should -Throw '*conflicts with existing main.bicep prefix*'
        Test-Path -LiteralPath $fixture.MetadataPath | Should -BeFalse
        (Get-FileHash -LiteralPath $fixture.SourcePath).Hash | Should -Be $before
    }

    It 'preserves an authored Bicep prefix when metadata omits it and source wiring is requested' {
        $fixture = New-MetadataFixture -Ecosystem bicep
        $expectedPrefix = $fixture.Data.telemetryIdPrefix
        $fixture.Data.Remove('telemetryIdPrefix')
        $parameters = $fixture.Parameters
        Mock Get-AvmCatalogTelemetryPrefix { @() } -ModuleName Avm.Authoring

        $result = Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data -UpdateSource

        $result.Metadata.telemetryIdPrefix | Should -BeExactly $expectedPrefix
        [System.IO.File]::ReadAllText($fixture.SourcePath) |
            Should -Match ([regex]::Escape("loadJsonContent('metadata.json', 'telemetryIdPrefix')"))
        (Test-AvmModuleMetadata @parameters -CheckSource).Status | Should -Be 'pass'
    }

    It 'rejects an authored prefix already used by another published module' {
        $fixture = New-MetadataFixture -Ecosystem bicep
        $duplicate = $fixture.Data.telemetryIdPrefix
        $fixture.Data.Remove('telemetryIdPrefix')
        $parameters = $fixture.Parameters
        $before = [System.IO.File]::ReadAllBytes($fixture.SourcePath)
        Mock Get-AvmCatalogTelemetryPrefix { @($duplicate) } -ModuleName Avm.Authoring

        { Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data -UpdateSource } |
            Should -Throw '*already used by another module*'
        Test-Path -LiteralPath $fixture.MetadataPath | Should -BeFalse
        [System.IO.File]::ReadAllBytes($fixture.SourcePath) | Should -Be $before
    }

    It 'preserves comments while wiring the real Bicep deployment rather than a commented copy' {
        $fixture = New-MetadataFixture -Ecosystem bicep
        $parameters = $fixture.Parameters
        $source = [System.IO.File]::ReadAllText($fixture.SourcePath)
        $source = $source.Replace("  name:", "  // deployment name`n  name:")
        $comment = @'
/*
resource avmTelemetry 'Microsoft.Resources/deployments@2025-04-01' = if (enableTelemetry) {
  name: '46d3xbcp.res.storage-storageaccount.old-example'
}
*/
'@
        [System.IO.File]::WriteAllText($fixture.SourcePath, $comment + "`n" + $source)
        $null = Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data -UpdateSource
        $updated = [System.IO.File]::ReadAllText($fixture.SourcePath)
        $updated | Should -Match ([regex]::Escape($comment))
        $updated | Should -Match ([regex]::Escape("// deployment name`n  name: '" + '${telemetryIdPrefix}'))
    }

    It 'reuses an authored telemetry prefix for an instrumented utility' {
        $fixture = New-MetadataFixture -Ecosystem bicep -ModuleType utility
        $expectedPrefix = $fixture.Data.telemetryIdPrefix
        $fixture.Data.Remove('telemetryIdPrefix')
        $parameters = $fixture.Parameters
        Mock Get-AvmCatalogTelemetryPrefix { @() } -ModuleName Avm.Authoring
        (Test-AvmModuleMetadata @parameters -InputObject $fixture.Data).Status | Should -Be 'fail'

        $result = Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data -UpdateSource

        $result.Metadata.telemetryIdPrefix | Should -BeExactly $expectedPrefix
        (Test-AvmModuleMetadata @parameters -CheckSource).Status | Should -Be 'pass'
    }

    It 'initializes Terraform roots and children without generating source readers' {
        foreach ($child in @($false, $true)) {
            $fixture = New-MetadataFixture -ChildModule:$child
            $parameters = $fixture.Parameters
            $result = Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data
            $result.Changed | Should -BeTrue
            $result.PlannedFiles | Should -Be @('metadata.json')
            Test-Path -LiteralPath (Join-Path $fixture.Root 'main.metadata.tf') | Should -BeFalse
            $result.Metadata.Contains('tier') | Should -BeFalse
            $result.Metadata.Contains('schemaVersion') | Should -BeFalse
            if ($child) {
                $result.Metadata.Contains('owners') | Should -BeFalse
            }
            (Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data).Changed | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $fixture.Root 'metadata.tf.json') | Should -BeFalse
            (Get-Content -LiteralPath $fixture.SourcePath -Raw) | Should -Match 'unrelated = true'
        }
    }

    It 'does not add a Terraform telemetry local to a utility without telemetry' {
        $fixture = New-MetadataFixture -ModuleType utility
        $fixture.Data.Remove('telemetryIdPrefix')
        $parameters = $fixture.Parameters
        $result = Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data
        $result.PlannedFiles | Should -Be @('metadata.json')
        Test-Path -LiteralPath (Join-Path $fixture.Root 'main.metadata.tf') | Should -BeFalse
    }

    It 'rejects Terraform UpdateSource before writes for child=<Child> and WhatIf=<Preview>' -TestCases @(
        @{ Child = $false; Preview = $false }
        @{ Child = $false; Preview = $true }
        @{ Child = $true; Preview = $false }
        @{ Child = $true; Preview = $true }
    ) {
        param($Child, $Preview)
        $fixture = New-MetadataFixture -ChildModule:$Child
        $parameters = $fixture.Parameters
        $before = [System.IO.File]::ReadAllBytes($fixture.SourcePath)
        { Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data -UpdateSource -WhatIf:$Preview } |
            Should -Throw '*Terraform -UpdateSource is not supported*'
        Test-Path -LiteralPath $fixture.MetadataPath | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $fixture.Root 'main.metadata.tf') | Should -BeFalse
        [System.IO.File]::ReadAllBytes($fixture.SourcePath) | Should -Be $before
    }

    It 'never overwrites an authored Terraform metadata reader' {
        $fixture = New-MetadataFixture
        $sourcePath = Join-Path $fixture.Root 'main.metadata.tf'
        [System.IO.File]::WriteAllText($sourcePath, 'locals { authored = true }')
        $parameters = $fixture.Parameters
        (Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data).Changed | Should -BeTrue
        $before = [System.IO.File]::ReadAllBytes($fixture.MetadataPath)
        { Initialize-AvmModuleMetadata @parameters -InputObject $fixture.Data -UpdateSource } |
            Should -Throw '*Terraform -UpdateSource is not supported*'
        [System.IO.File]::ReadAllText($sourcePath) | Should -BeExactly 'locals { authored = true }'
        [System.IO.File]::ReadAllBytes($fixture.MetadataPath) | Should -Be $before
    }

    It 'registers both metadata commands and exports only their public surface' {
        (Get-Command Test-AvmModuleMetadata -Module Avm.Authoring).Parameters.ContainsKey('SkipModuleVersionCheck') | Should -BeTrue
        (Get-Command Initialize-AvmModuleMetadata -Module Avm.Authoring).Parameters.ContainsKey('WhatIf') | Should -BeTrue
        Get-Command ConvertFrom-AvmMetadataJson -Module Avm.Authoring -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        $registry = InModuleScope Avm.Authoring { Get-AvmVerbRegistry }
        ($registry | Where-Object { ($_.Path -join ' ') -eq 'metadata validate' }).Cmdlet | Should -Be 'Test-AvmModuleMetadata'
        ($registry | Where-Object { ($_.Path -join ' ') -eq 'metadata initialize' }).Cmdlet | Should -Be 'Initialize-AvmModuleMetadata'
    }
}
