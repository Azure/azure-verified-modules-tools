#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $script:moduleRoot = Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..' '..' 'src' 'Avm.Authoring')
    Import-Module (Join-Path $script:moduleRoot 'Avm.Authoring.psd1') -Force
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Select-AvmTerraformUpgradeExample' {
    BeforeAll {
        function script:New-Candidate {
            param([string] $Name, [string[]] $Keys = @(), [string] $Scenario = 'other')
            [pscustomobject]@{ Name = $Name; Keys = $Keys; Scenario = $Scenario }
        }
    }

    It 'picks the fewest examples that cover every feature' {
        $candidates = @(
            (New-Candidate -Name 'default' -Scenario 'defaults'),
            (New-Candidate -Name 'interfaces' -Keys @('input:lock', 'input:role_assignments', 'input:security_rules')),
            (New-Candidate -Name 'rules' -Keys @('input:security_rules')),
            (New-Candidate -Name 'submodule' -Keys @('submodule:rule_collection_groups'))
        )
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $candidates } {
            param($C)
            Select-AvmTerraformUpgradeExample -Candidate $C
        }
        $result.Mode | Should -Be 'automatic'
        $result.Selected | Should -Be @('interfaces', 'submodule')
    }

    It 'falls back to the defaults scenario when no example exercises a feature' {
        $candidates = @((New-Candidate -Name 'basic'), (New-Candidate -Name 'default' -Scenario 'defaults'))
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $candidates } {
            param($C)
            Select-AvmTerraformUpgradeExample -Candidate $C
        }
        $result.Mode | Should -Be 'fallback'
        $result.Selected | Should -Be @('default')
    }

    It 'uses a configured list and rejects names the release lacks' {
        $candidates = @((New-Candidate -Name 'a' -Keys @('input:lock')), (New-Candidate -Name 'b'))
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $candidates } {
            param($C)
            Select-AvmTerraformUpgradeExample -Candidate $C -Include @('b')
        }
        $result.Selected | Should -Be @('b')
        {
            InModuleScope 'Avm.Authoring' -Parameters @{ C = $candidates } {
                param($C)
                Select-AvmTerraformUpgradeExample -Candidate $C -Include @('missing')
            }
        } | Should -Throw '*does not have as a runnable example*'
    }
}

Describe 'ConvertTo-AvmTerraformUpgradePlanSummary and Get-AvmTerraformUpgradePlanFinding' {
    BeforeAll {
        $script:plan = @{
            resource_changes = @(
                @{ address = 'module.m.azapi_resource.this'; previous_address = 'module.m.azurerm_network_security_group.this'; mode = 'managed'; type = 'azapi_resource'
                    change = @{ actions = @('update'); before = @{ id = '/subscriptions/s/x'; body = @{ properties = @{ a = 1 } }; retry = @{ error_message_regex = @('PrincipalNotFound') } }
                        after = @{ id = '/subscriptions/s/x'; body = @{ properties = @{ a = 2 } }; retry = @{ error_message_regex = @('PrincipalNotFound') } }; after_unknown = @{} } }
                @{ address = 'module.m.azapi_resource.lock[0]'; mode = 'managed'; type = 'azapi_resource'
                    change = @{ actions = @('delete', 'create'); before = @{ id = '/subscriptions/s/lock' }; after = @{}; replace_paths = @(, @('name')) } }
                @{ address = 'module.m.azapi_resource.zone_group'; mode = 'managed'; type = 'azapi_resource'
                    change = @{ actions = @('no-op'); importing = @{ id = '/subscriptions/s/zg' }; before = @{}; after = @{} } }
                @{ address = 'module.m.azurerm_role_assignment.legacy'; mode = 'managed'; type = 'azurerm_role_assignment'
                    change = @{ actions = @('forget'); before = @{ id = '/subscriptions/s/ra' }; after = $null } }
                @{ address = 'module.m.azapi_resource.telemetry[0]'; mode = 'managed'; type = 'azapi_resource'
                    change = @{ actions = @('create'); before = $null; after = @{} } }
                @{ address = 'module.m.random_uuid.name'; mode = 'managed'; type = 'random_uuid'
                    change = @{ actions = @('create'); before = $null; after = @{} } }
                @{ address = 'module.m.azapi_update_resource.patch'; mode = 'managed'; type = 'azapi_update_resource'
                    change = @{ actions = @('create'); before = $null; after = @{} } }
                @{ address = 'module.m.data.azapi_client_config.current'; mode = 'data'; type = 'azapi_client_config'
                    change = @{ actions = @('read'); before = $null; after = @{} } }
            )
        }
    }

    It 'classifies moves, imports, forgets and replacements' {
        $summary = InModuleScope 'Avm.Authoring' -Parameters @{ P = $script:plan } {
            param($P)
            ConvertTo-AvmTerraformUpgradePlanSummary -Plan $P -Policy (Get-AvmTerraformUpgradePolicy)
        }
        $summary.Counts.move | Should -Be 1
        $summary.Counts.import | Should -Be 1
        $summary.Counts.forget | Should -Be 1
        $summary.Counts.destroy | Should -Be 1
        $update = $summary.Changes | Where-Object Address -EQ 'module.m.azapi_resource.this'
        $update.ChangedPaths | Should -Be @('body.properties.a')
        $update.RetryPatterns | Should -Be @('PrincipalNotFound')
        ($summary.Changes | Where-Object Address -EQ 'module.m.azapi_resource.telemetry[0]').Telemetry | Should -BeTrue
        @($summary.Changes | Where-Object Address -Like '*data.*').Count | Should -Be 0
    }

    It 'fails a replaced Azure resource unless the module allows it' {
        $results = InModuleScope 'Avm.Authoring' -Parameters @{ P = $script:plan } {
            param($P)
            $summary = ConvertTo-AvmTerraformUpgradePlanSummary -Plan $P -Policy (Get-AvmTerraformUpgradePolicy)
            $allow = @([pscustomobject]@{ Address = 'module.m.azapi_resource.lock[0]'; AddressPattern = $null; Actions = @('delete'); Reason = 'Lock names change by design.' })
            [pscustomobject]@{
                Default = @(Get-AvmTerraformUpgradePlanFinding -Summary $summary)
                Allowed = @(Get-AvmTerraformUpgradePlanFinding -Summary $summary -Allow $allow)
            }
        }
        $failures = @($results.Default | Where-Object Severity -EQ 'fail')
        $failures.Count | Should -Be 1
        $failures[0].Rule | Should -Be 'upgrade-destroys-resource'
        $failures[0].Message | Should -BeLike '*replace triggered by name*'
        @($results.Default | Where-Object Address -EQ 'module.m.azapi_update_resource.patch').Count | Should -Be 0
        @($results.Allowed | Where-Object Severity -EQ 'fail').Count | Should -Be 0
        ($results.Allowed | Where-Object Rule -EQ 'upgrade-destroys-resource').Severity | Should -Be 'info'
    }

    It 'notes when the release already replaces the resource on every plan' {
        $finding = InModuleScope 'Avm.Authoring' -Parameters @{ P = $script:plan } {
            param($P)
            $summary = ConvertTo-AvmTerraformUpgradePlanSummary -Plan $P -Policy (Get-AvmTerraformUpgradePolicy)
            @(Get-AvmTerraformUpgradePlanFinding -Summary $summary -PreexistingAddress @('module.m.azapi_resource.lock[0]')) |
                Where-Object Severity -EQ 'fail'
        }
        $finding.Message | Should -BeLike '*predates this change*'
    }
}

Describe 'Get-AvmTerraformUpgradeCallSite' {
    It 'rewrites resource_group_name to parent_id and sets the migration flag for one apply' {
        $result = InModuleScope 'Avm.Authoring' {
            $call = [pscustomobject]@{ Name = 'asg'; Kind = 'root'; Inputs = [ordered]@{ resource_group_name = 'azurerm_resource_group.this.name'; name = 'x' } }
            $variables = @{ parent_id = @{}; avm_managed_migration_enabled = @{} }
            Get-AvmTerraformUpgradeCallSite -RootCall @($call) -CandidateVariable $variables -Policy (Get-AvmTerraformUpgradePolicy)
        }
        $result.Unsupported.Count | Should -Be 0
        $result.Content | Should -Match 'parent_id = azurerm_resource_group\.this\.id'
        $result.Content | Should -Match 'paths\s+= \["resource_group_name"\]'
        $result.Content | Should -Match 'avm_managed_migration_enabled = true'
        $result.FlagRemoval | Should -Match 'paths\s+= \["avm_managed_migration_enabled"\]'
    }

    It 'reports a resource group name it cannot map to an ID' {
        $result = InModuleScope 'Avm.Authoring' {
            $call = [pscustomobject]@{ Name = 'asg'; Kind = 'root'; Inputs = [ordered]@{ resource_group_name = 'var.resource_group_name' } }
            Get-AvmTerraformUpgradeCallSite -RootCall @($call) -CandidateVariable @{ parent_id = @{} } -Policy (Get-AvmTerraformUpgradePolicy)
        }
        $result.Unsupported.Count | Should -Be 1
        $result.Unsupported[0] | Should -BeLike '*var.resource_group_name*'
    }
}

Describe 'Get-AvmTerraformModuleCall' {
    It 'keeps calls to the module root and its submodules, with their inputs but not meta-arguments' {
        $result = InModuleScope 'Avm.Authoring' {
            Get-AvmTerraformModuleCall -Inspection ([ordered]@{
                    naming = [ordered]@{ source = '"Azure/naming/azurerm"'; version = '"0.4.0"' }
                    this   = [ordered]@{
                        source     = '"../.."'
                        for_each   = 'local.sites'
                        depends_on = '[azapi_resource.rg]'
                        name       = 'each.key'
                        tags       = 'local.tags'
                        mptf       = [ordered]@{ range = [ordered]@{ file_name = 'main.tf' } }
                    }
                    child  = [ordered]@{ source = '"..\..\modules\child"'; parent_id = 'module.this["a"].resource_id' }
                    note   = 'not a module block'
                })
        }
        $result.Name | Should -Be @('child', 'this')
        $result[0].Kind | Should -BeExactly 'submodule'
        $result[0].Submodule | Should -BeExactly 'child'
        $result[0].Source | Should -BeExactly '../../modules/child'
        $result[1].Kind | Should -BeExactly 'root'
        $result[1].Iterated | Should -BeTrue
        $result[1].File | Should -BeExactly 'main.tf'
        @($result[1].Inputs.Keys) | Should -Be @('name', 'tags')
    }
}

Describe 'Get-AvmTerraformUpgradeInjection' {
    It 'adds a lock and role assignments by lower-case name, subscription-scoped ID and tenant-level ID' {
        $result = InModuleScope 'Avm.Authoring' {
            $variables = @{ lock = @{}; role_assignments = @{} }
            Get-AvmTerraformUpgradeInjection -RootCall @([pscustomobject]@{ Name = 'nsg'; Inputs = [ordered]@{ name = '"nsg"' } }) `
                -ReleaseVariable $variables -CandidateVariable $variables -Policy (Get-AvmTerraformUpgradePolicy) `
                -Configuration ([pscustomobject]@{ InjectLock = $true; InjectRoleAssignments = $true }) -SubscriptionId '10000000-0000-4000-8000-000000000001'
        }
        $result.Content | Should -Match 'target_block_address = "module\.nsg"'
        $result.Content | Should -Match 'lock = \{\s+kind = "CanNotDelete"'
        $result.Content | Should -Match 'role_definition_id_or_name = "reader"'
        $result.Content | Should -Match 'role_definition_id_or_name = "/subscriptions/10000000-0000-4000-8000-000000000001/providers/Microsoft\.Authorization/roleDefinitions/43d0d8ad-'
        $result.Content | Should -Match 'role_definition_id_or_name = "/providers/Microsoft\.Authorization/roleDefinitions/73c42c96-'
        ([regex]::Matches($result.Content, 'principal_id\s+= var\.avm_upgrade_test_principal_id')).Count | Should -Be 3
        $result.RoleCalls | Should -Be @('nsg')
        $result.PrincipalVariable | Should -BeExactly 'avm_upgrade_test_principal_id'
    }

    It 'injects only what both versions take, the example leaves unset and the module allows: <Case>' -ForEach @(
        @{ Case = 'the example sets both'; Inputs = @{ lock = 'var.lock'; role_assignments = 'var.role_assignments' }; Release = @('lock', 'role_assignments'); Roles = $true; Lock = $false }
        @{ Case = 'the release has no role assignments'; Inputs = @{}; Release = @('lock'); Roles = $true; Lock = $true }
        @{ Case = 'the module turns role assignments off'; Inputs = @{}; Release = @('lock', 'role_assignments'); Roles = $false; Lock = $true }
    ) {
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ Inputs = $Inputs; Release = $Release; Roles = $Roles } {
            param($Inputs, $Release, $Roles)
            $releaseVariables = @{}
            foreach ($name in $Release) { $releaseVariables[$name] = @{} }
            Get-AvmTerraformUpgradeInjection -RootCall @([pscustomobject]@{ Name = 'nsg'; Inputs = $Inputs }) `
                -ReleaseVariable $releaseVariables -CandidateVariable @{ lock = @{}; role_assignments = @{} } -Policy (Get-AvmTerraformUpgradePolicy) `
                -Configuration ([pscustomobject]@{ InjectLock = $true; InjectRoleAssignments = $Roles }) -SubscriptionId '10000000-0000-4000-8000-000000000001'
        }
        [bool]($result.Content -match 'lock = \{') | Should -Be $Lock
        [bool]($result.Content -match 'role_assignments = \{') | Should -BeFalse
        $result.RoleCalls | Should -BeNullOrEmpty
        $result.PrincipalVariable | Should -BeNullOrEmpty
    }
}

Describe 'Resolve-AvmTerraformUpgradeBaseline' {
    It 'starts from the highest release by version that is not the checked-out commit: <Case>' -ForEach @(
        @{ Case = 'unreleased commit'; Head = 'c00'; Expected = 'v0.10.0' }
        @{ Case = 'commit of the newest release'; Head = 'c10'; Expected = 'v0.9.0' }
    ) {
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ Head = $Head } {
            param($Head)
            Mock Invoke-AvmTerraformUpgradeGit {
                [pscustomobject]@{ ExitCode = 0; StdOut = "v0.9.0|c09|`nv0.10.0|t10|c10`nv1.0.0-rc.1|c11|`nlatest|c12|`n"; StdErr = '' }
            } -ParameterFilter { $Argument[0] -ceq 'for-each-ref' }
            Mock Invoke-AvmTerraformUpgradeGit { [pscustomobject]@{ ExitCode = 0; StdOut = "$Head`n"; StdErr = '' } } -ParameterFilter { $Argument[0] -ceq 'rev-parse' }
            Resolve-AvmTerraformUpgradeBaseline -Root 'module' -GitPath 'git'
        }
        $result | Should -BeExactly $Expected
    }

    It 'fetches tags when none are local, and has no baseline for a module that was never released' {
        $result = InModuleScope 'Avm.Authoring' {
            Mock Invoke-AvmTerraformUpgradeGit { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            [pscustomobject]@{ Baseline = Resolve-AvmTerraformUpgradeBaseline -Root 'module' -GitPath 'git' }
        }
        $result.Baseline | Should -BeNullOrEmpty
        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmTerraformUpgradeGit -Exactly 1 -ParameterFilter { $Network -and $Argument[0] -ceq 'fetch' -and $Argument -ccontains '--tags' }
        }
    }

    It 'looks for a requested release on origin and rejects one that does not exist' {
        {
            InModuleScope 'Avm.Authoring' {
                Mock Invoke-AvmTerraformUpgradeGit { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = '' } }
                Resolve-AvmTerraformUpgradeBaseline -Root 'module' -GitPath 'git' -Requested 'v0.2.0'
            }
        } | Should -Throw "*Baseline release tag 'v0.2.0' does not exist locally or on origin*"
        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmTerraformUpgradeGit -Exactly 1 -ParameterFilter { $Network -and $Argument -ccontains 'refs/tags/v0.2.0:refs/tags/v0.2.0' }
        }
    }
}

Describe 'Export-AvmUpgradeReport' {
    It 'redacts subscription IDs in the Markdown report and keeps them in the JSON report' {
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ Directory = $TestDrive } {
            param($Directory)
            $id = '/subscriptions/10000000-0000-4000-8000-000000000001/resourceGroups/rg/providers/Microsoft.Network/networkSecurityGroups/nsg'
            $case = [pscustomobject]@{
                Example = 'default'; Status = 'fail'; Baseline = 'v1.0.0'; Candidate = 'abc1234'; Setup = 'Release configuration unchanged.'
                Steps = @(); Updates = @(); Moves = @(); Imports = @(); Forgotten = @(); Created = @()
                Findings = @(
                    New-AvmUpgradeFinding -Rule 'azure-resource-deleted' -Severity 'fail' -Message "Deleted $id." -ResourceId $id
                    New-AvmUpgradeFinding -Rule 'test-error' -Severity 'inconclusive' -Message (
                        "The subscription '10000000-0000-4000-8000-000000000002' could not be found for principal 10000000-0000-4000-8000-000000000003.")
                )
            }
            $path = Export-AvmUpgradeReport -Case $case -Directory $Directory -Redaction (Get-AvmTerraformUpgradePolicy)['reportRedactions']
            [pscustomobject]@{
                Markdown = [System.IO.File]::ReadAllText($path)
                Json     = [System.IO.File]::ReadAllText((Join-Path $Directory 'upgrade-report.json'))
            }
        }
        $result.Markdown | Should -Match '/subscriptions/\{subscriptionId\}/resourceGroups/rg/'
        $result.Markdown | Should -Match "The subscription '\{subscriptionId\}' could not be found"
        $result.Markdown | Should -Not -Match '10000000-0000-4000-8000-00000000000[12]'
        $result.Markdown | Should -Match 'principal 10000000-0000-4000-8000-000000000003'
        $result.Json | Should -Match '10000000-0000-4000-8000-000000000001'
        $result.Json | Should -Match '10000000-0000-4000-8000-000000000002'
    }
}
