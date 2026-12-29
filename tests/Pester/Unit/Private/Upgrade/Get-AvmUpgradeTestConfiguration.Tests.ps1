#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $script:moduleRoot = Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..' '..' 'src' 'Avm.Authoring')
    Import-Module (Join-Path $script:moduleRoot 'Avm.Authoring.psd1') -Force

    function script:New-ModuleRoot {
        param([string] $Json)
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path (Join-Path $root '.avm') -Force
        [System.IO.File]::WriteAllText((Join-Path $root '.avm' 'upgrade-test.json'), $Json)
        return $root
    }
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Get-AvmUpgradeTestConfiguration' {
    It 'applies every setting and matches allow patterns against whole addresses' {
        $root = New-ModuleRoot -Json @'
{
  "skip": { "reason": "The release cannot deploy in a test subscription." },
  "baseline": "v0.2.0",
  "examples": ["complete"],
  "excludeExamples": ["private"],
  "inject": { "lock": false, "roleAssignments": false },
  "day2": false,
  "allow": [
    { "address": "azapi_resource.this", "actions": ["delete", "create"], "reason": "The resource type changes in this release." },
    { "addressPattern": "azapi_resource\\.rule\\[\"[a-z]+\"\\]", "actions": ["create"], "reason": "Rules move from inline blocks to child resources." }
  ],
  "ignore": [{ "type": "Microsoft.Network/networkSecurityGroups", "path": "properties.flushConnection", "reason": "Azure fills in a default on update." }],
  "require": [{ "type": "Microsoft.Network/networkSecurityGroups", "path": "properties.securityRules", "reason": "Rules must survive the upgrade." }]
}
'@
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ Root = $root } {
            param($Root)
            $configuration = Get-AvmUpgradeTestConfiguration -Root $Root
            [pscustomobject]@{
                Configuration = $configuration
                Matched       = Find-AvmUpgradeAllowRule -Address 'azapi_resource.rule["ssh"]' -Action 'create' -Allow $configuration.Allow
                Nested        = Find-AvmUpgradeAllowRule -Address 'module.x.azapi_resource.rule["ssh"]' -Action 'create' -Allow $configuration.Allow
                OtherAction   = Find-AvmUpgradeAllowRule -Address 'azapi_resource.rule["ssh"]' -Action 'delete' -Allow $configuration.Allow
            }
        }
        $configuration = $result.Configuration
        $configuration.Skip | Should -BeExactly 'The release cannot deploy in a test subscription.'
        $configuration.Baseline | Should -BeExactly 'v0.2.0'
        $configuration.Examples | Should -Be @('complete')
        $configuration.ExcludeExamples | Should -Be @('private')
        $configuration.InjectLock | Should -BeFalse
        $configuration.InjectRoleAssignments | Should -BeFalse
        $configuration.Day2 | Should -BeFalse
        $configuration.Allow[0].Actions | Should -Be @('delete', 'create')
        $configuration.Ignore[0].Path | Should -BeExactly 'properties.flushConnection'
        $configuration.Require[0].Type | Should -BeExactly 'Microsoft.Network/networkSecurityGroups'
        $result.Matched.Reason | Should -BeExactly 'Rules move from inline blocks to child resources.'
        $result.Nested | Should -BeNullOrEmpty
        $result.OtherAction | Should -BeNullOrEmpty
    }

    It 'rejects a configuration it cannot trust: <Case>' -ForEach @(
        @{ Case = 'unknown setting'; Json = '{ "examples": ["default"], "exampels": ["typo"] }'; Message = '*Invalid upgrade test configuration*' }
        @{ Case = 'exception without a real reason'; Json = '{ "allow": [{ "address": "azapi_resource.this", "actions": ["delete"], "reason": "ok" }] }'; Message = '*Invalid upgrade test configuration*' }
        @{ Case = 'pattern that does not compile'; Json = '{ "allow": [{ "addressPattern": "azapi_resource.(", "actions": ["create"], "reason": "A pattern that does not compile." }] }'; Message = '*is not a valid regular expression*' }
    ) {
        $root = New-ModuleRoot -Json $Json
        { InModuleScope 'Avm.Authoring' -Parameters @{ Root = $root } { param($Root) Get-AvmUpgradeTestConfiguration -Root $Root } } |
            Should -Throw $Message
    }
}
