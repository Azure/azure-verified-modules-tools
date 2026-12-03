#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $script:moduleRoot = Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..' '..' 'src' 'Avm.Authoring')
    Import-Module (Join-Path $script:moduleRoot 'Avm.Authoring.psd1') -Force
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Compare-AvmJsonValue' {
    It 'matches list items by name, so a removed rule is one removal' {
        $result = InModuleScope 'Avm.Authoring' {
            $before = @{ properties = @{ securityRules = @(@{ name = 'a'; priority = 100 }, @{ name = 'b'; priority = 110 }, @{ name = 'c'; priority = 120 }) } }
            $after = @{ properties = @{ securityRules = @(@{ name = 'a'; priority = 100 }, @{ name = 'c'; priority = 120 }) } }
            @(Compare-AvmJsonValue -Before $before -After $after)
        }
        $result.Count | Should -Be 1
        $result[0].Kind | Should -Be 'removed'
        $result[0].Path | Should -Be 'properties.securityRules[name=b]'
    }

    It 'compares ARM IDs without regard to case' {
        $result = InModuleScope 'Avm.Authoring' {
            @(Compare-AvmJsonValue -Before @{ id = '/subscriptions/x/resourceGroups/RG' } -After @{ id = '/subscriptions/x/resourcegroups/rg' })
        }
        $result | Should -BeNullOrEmpty
    }

    It 'treats null, absent and empty values as equal but reports a value that disappears' {
        $result = InModuleScope 'Avm.Authoring' {
            @(Compare-AvmJsonValue -Before @{ description = ''; tags = @{}; rules = @(); note = 'x' } -After @{ description = $null })
        }
        $result.Count | Should -Be 1
        $result[0].Path | Should -Be 'note'
        $result[0].Kind | Should -Be 'removed'
    }

    It 'reports a list of plain values in another order as one reordering' {
        $result = InModuleScope 'Avm.Authoring' {
            @(Compare-AvmJsonValue -Before @{ ports = @('80', '443') } -After @{ ports = @('443', '80') })
        }
        $result.Count | Should -Be 1
        $result[0].Kind | Should -Be 'reordered'
        $result[0].Path | Should -Be 'ports'
    }
}

Describe 'Compare-AvmArmSnapshot' {
    BeforeAll {
        function script:New-SnapshotEntry {
            param([string] $Status = 'ok', $Body)
            [pscustomobject]@{ Id = '/subscriptions/s/resourceGroups/rg/providers/Microsoft.Network/networkSecurityGroups/nsg'; Type = 'Microsoft.Network/networkSecurityGroups'; Status = $Status; Body = $Body; Error = $null }
        }
    }

    It 'ignores paths that drift between the two baseline reads' {
        $before = @{ k = (New-SnapshotEntry -Body @{ properties = @{ counter = 1; flag = $true } }) }
        $repeat = @{ k = (New-SnapshotEntry -Body @{ properties = @{ counter = 2; flag = $true } }) }
        $after = @{ k = (New-SnapshotEntry -Body @{ properties = @{ counter = 7; flag = $false } }) }
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ B = $before; R = $repeat; A = $after } {
            param($B, $R, $A)
            @(Compare-AvmArmSnapshot -Baseline $B -Repeat $R -After $A)
        }
        $result[0].Outcome | Should -Be 'changed'
        @($result[0].Differences).Count | Should -Be 1
        $result[0].Differences[0].Path | Should -Be 'properties.flag'
        $result[0].Differences[0].Severity | Should -Be 'review'
    }

    It 'ignores volatile properties at any depth' {
        $before = @{ k = (New-SnapshotEntry -Body @{ etag = 'a'; properties = @{ securityRules = @(@{ name = 'r'; etag = 'a'; properties = @{ provisioningState = 'Updating' } }) } }) }
        $after = @{ k = (New-SnapshotEntry -Body @{ etag = 'b'; properties = @{ securityRules = @(@{ name = 'r'; etag = 'b'; properties = @{ provisioningState = 'Succeeded' } }) } }) }
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ B = $before; A = $after } {
            param($B, $A)
            @(Compare-AvmArmSnapshot -Baseline $B -Repeat @{} -After $A -VolatileProperty @('etag', 'properties.provisioningState'))
        }
        $result[0].Outcome | Should -Be 'unchanged'
    }

    It 'reports a resource that no longer exists' {
        $before = @{ k = (New-SnapshotEntry -Body @{ properties = @{} }) }
        $after = @{ k = (New-SnapshotEntry -Status 'missing' -Body $null) }
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ B = $before; A = $after } {
            param($B, $A)
            @(Compare-AvmArmSnapshot -Baseline $B -Repeat @{} -After $A)
        }
        $result[0].Outcome | Should -Be 'deleted'
    }

    It 'fails changes under a required path and drops ignored ones' {
        $before = @{ k = (New-SnapshotEntry -Body @{ properties = @{ securityRules = @(@{ name = 'a' }); note = 'x' } }) }
        $after = @{ k = (New-SnapshotEntry -Body @{ properties = @{ securityRules = @(); note = 'y' } }) }
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ B = $before; A = $after } {
            param($B, $A)
            $type = 'Microsoft.Network/networkSecurityGroups'
            @(Compare-AvmArmSnapshot -Baseline $B -Repeat @{} -After $A `
                    -Require @([pscustomobject]@{ Type = $type; Path = 'properties.securityRules'; Reason = 'A PUT once deleted a rule' }) `
                    -Ignore @([pscustomobject]@{ Type = $type; Path = 'properties.note'; Reason = 'The service rewrites it' }))
        }
        @($result[0].Differences).Count | Should -Be 1
        $result[0].Differences[0].Severity | Should -Be 'fail'
        $result[0].Differences[0].Reason | Should -Be 'A PUT once deleted a rule'
    }
}

Describe 'Get-AvmArmSnapshot' {
    It 'reads nested types with the parent type versions and keeps the version that first worked' {
        Mock -ModuleName Avm.Authoring Invoke-AvmArmRequest {
            if ($Url -match '/providers/Microsoft\.Network\?') {
                return [pscustomobject]@{ Status = 'ok'; Error = $null; Body = @{ resourceTypes = @(
                            @{ resourceType = 'networkSecurityGroups'; apiVersions = @('2023-01-01-preview', '2024-05-01') }) } }
            }
            if ($Url -match '/providers/Microsoft\.Insights\?') {
                return [pscustomobject]@{ Status = 'ok'; Error = $null; Body = @{ resourceTypes = @(
                            @{ resourceType = 'diagnosticSettings'; apiVersions = @('2021-05-01-preview', '2016-09-01') }) } }
            }
            if ($Url -match 'api-version=2016-09-01') {
                return [pscustomobject]@{ Status = 'error'; Error = 'OperationNotFound'; Body = $null }
            }
            return [pscustomobject]@{ Status = 'ok'; Error = $null; Body = @{ name = 'x' } }
        }
        $result = InModuleScope 'Avm.Authoring' {
            $policy = Get-AvmTerraformUpgradePolicy
            $nsg = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.Network/networkSecurityGroups/nsg'
            $ids = @("$nsg/securityRules/allow", "$nsg/providers/Microsoft.Insights/diagnosticSettings/diag")
            $cache = @{}
            $first = Get-AvmArmSnapshot -Id $ids -Cli ([pscustomobject]@{}) -ApiVersionCache $cache -Policy $policy
            $second = Get-AvmArmSnapshot -Id $ids -Cli ([pscustomobject]@{}) -ApiVersionCache $cache -Policy $policy
            [pscustomobject]@{ First = $first; Second = $second }
        }
        $rule = $result.First.Values | Where-Object Type -EQ 'Microsoft.Network/networkSecurityGroups/securityRules'
        $rule.Status | Should -Be 'ok'
        $rule.ApiVersion | Should -Be '2024-05-01'
        $diagnostics = $result.First.Values | Where-Object Type -EQ 'Microsoft.Insights/diagnosticSettings'
        $diagnostics.Status | Should -Be 'ok'
        $diagnostics.ApiVersion | Should -Be '2021-05-01-preview'
        ($result.Second.Values | Where-Object Type -EQ 'Microsoft.Insights/diagnosticSettings').ApiVersion | Should -Be '2021-05-01-preview'
        Should -Invoke Invoke-AvmArmRequest -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter { $Url -match 'api-version=2016-09-01' }
    }
}
