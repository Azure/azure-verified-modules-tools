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

    It 'returns inputs MaPoTF evaluated to plain values as Terraform text' {
        $result = InModuleScope 'Avm.Authoring' {
            Get-AvmTerraformModuleCall -Inspection ([ordered]@{
                    this = [ordered]@{
                        source  = '"../../"'
                        enabled = $true
                        lock    = $null
                        names   = @('a', 'b')
                        rules   = 'local.rules'
                        size    = [long]3
                        tags    = [ordered]@{ environment = 'test' }
                    }
                })
        }
        $result.Inputs['enabled'] | Should -BeExactly 'true'
        $result.Inputs['lock'] | Should -BeExactly 'null'
        $result.Inputs['names'] | Should -BeExactly '["a", "b"]'
        $result.Inputs['rules'] | Should -BeExactly 'local.rules'
        $result.Inputs['size'] | Should -BeExactly '3'
        $result.Inputs['tags'] | Should -BeExactly "{`n  environment = `"test`"`n}"
    }
}

Describe 'Get-AvmTerraformUpgradeInjection' {
    It 'adds a lock and role assignments by lower-case name, subscription-scoped ID and tenant-level ID' {
        $result = InModuleScope 'Avm.Authoring' {
            $variables = @{ lock = @{}; role_assignments = @{} }
            Get-AvmTerraformUpgradeInjection -RootCall @([pscustomobject]@{ Name = 'nsg'; Inputs = [ordered]@{ name = '"nsg"' } }) `
                -ReleaseVariable $variables -CandidateVariable $variables -Policy (Get-AvmTerraformUpgradePolicy) `
                -Configuration ([pscustomobject]@{ InjectLock = $true; InjectRoleAssignments = $true }) -Environment @{ ARM_SUBSCRIPTION_ID = '10000000-0000-4000-8000-000000000001' }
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

    It 'takes the subscription from the process when the sign-in does not name it, as with OIDC' {
        $previous = [Environment]::GetEnvironmentVariable('ARM_SUBSCRIPTION_ID')
        try {
            $env:ARM_SUBSCRIPTION_ID = '20000000-0000-4000-8000-000000000002'
            $injection = InModuleScope 'Avm.Authoring' {
                Get-AvmTerraformUpgradeInjection -RootCall @([pscustomobject]@{ Name = 'test'; Inputs = @{} }) -ReleaseVariable @{ role_assignments = @{} } `
                    -CandidateVariable @{ role_assignments = @{} } -Configuration ([pscustomobject]@{ InjectLock = $true; InjectRoleAssignments = $true }) `
                    -Policy (Get-AvmTerraformUpgradePolicy) -Environment @{ TF_IN_AUTOMATION = '1' }
            }
            $injection.Content | Should -Match '"/subscriptions/20000000-0000-4000-8000-000000000002/providers/Microsoft\.Authorization/roleDefinitions/'
        }
        finally {
            [Environment]::SetEnvironmentVariable('ARM_SUBSCRIPTION_ID', ($null -eq $previous ? [NullString]::Value : $previous), 'Process')
        }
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
                -Configuration ([pscustomobject]@{ InjectLock = $true; InjectRoleAssignments = $Roles }) -Environment @{ ARM_SUBSCRIPTION_ID = '10000000-0000-4000-8000-000000000001' }
        }
        [bool]($result.Content -match 'lock = \{') | Should -Be $Lock
        [bool]($result.Content -match 'role_assignments = \{') | Should -BeFalse
        $result.RoleCalls | Should -BeNullOrEmpty
        $result.PrincipalVariable | Should -BeNullOrEmpty
    }
}

Describe 'Resolve-AvmTerraformUpgradeBaseline' {
    BeforeAll {
        $script:git = (Get-Command -Name git -CommandType Application | Select-Object -First 1).Source
        $script:origin = Join-Path $TestDrive 'origin'
        $script:identity = @('-c', 'user.name=avm', '-c', 'user.email=avm@example.com', '-c', 'commit.gpgsign=false', '-c', 'tag.gpgsign=false')
        function script:Add-Release {
            param([string] $Content, [string[]] $Annotated = @(), [string[]] $Lightweight = @())
            foreach ($module in 'one', 'two') {
                $directory = Join-Path $script:origin 'tf' 'res' 'x' $module
                $null = New-Item -ItemType Directory -Path $directory -Force
                Set-Content -LiteralPath (Join-Path $directory 'main.tf') -Value "# $module $Content"
            }
            & $script:git -C $script:origin add -A
            & $script:git -C $script:origin @script:identity commit -q -m $Content
            foreach ($tag in $Annotated) { & $script:git -C $script:origin @script:identity tag -a $tag -m $tag }
            foreach ($tag in $Lightweight) { & $script:git -C $script:origin tag $tag }
        }
        function script:New-ShallowClone {
            $clone = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            & $script:git clone -q --depth 1 --no-tags ([uri]::new($script:origin)).AbsoluteUri $clone
            $clone
        }
        $null = New-Item -ItemType Directory -Path $script:origin
        & $script:git -C $script:origin init -q -b main
        Add-Release -Content 'first' -Annotated 'tf/res/x/one/0.9.0', 'v0.9.0'
        Add-Release -Content 'second' -Annotated 'tf/res/x/one/0.10.0', 'v0.10.0' -Lightweight 'tf/res/x/two/1.0.0', 'tf/res/x/one/1.0.0-rc.1', 'latest'
        Add-Release -Content 'unreleased'
    }

    It 'finds the newest release on origin from a shallow clone and fetches only that tag: <Case>' -ForEach @(
        @{ Case = 'standalone repository'; Prefix = ''; Directory = '.'; Expected = 'v0.10.0'; File = 'tf/res/x/one/main.tf' }
        @{ Case = 'monorepo module'; Prefix = 'tf/res/x/one/'; Directory = 'tf/res/x/one'; Expected = 'tf/res/x/one/0.10.0'; File = 'main.tf' }
    ) {
        $clone = New-ShallowClone
        $export = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ Git = $script:git; Root = (Join-Path $clone $Directory); Prefix = $Prefix; Export = $export } {
            param($Git, $Root, $Prefix, $Export)
            $tag = Resolve-AvmTerraformUpgradeBaseline -Root $Root -GitPath $Git -TagPrefix $Prefix
            Export-AvmTerraformUpgradeTree -Root $Root -GitPath $Git -Revision $tag -Destination $Export
            $tag
        }
        $result | Should -BeExactly $Expected
        @(& $script:git -C $clone tag --list) | Should -Be @($Expected)
        & $script:git -C $clone rev-parse --is-shallow-repository | Should -BeExactly 'true'
        Get-Content -LiteralPath (Join-Path $export $File) | Should -BeExactly '# one second'
    }

    It 'prefers a newer release on origin to an older tag in the clone' {
        $clone = New-ShallowClone
        & $script:git -C $clone fetch -q --depth 1 origin 'refs/tags/tf/res/x/one/0.9.0:refs/tags/tf/res/x/one/0.9.0'
        InModuleScope 'Avm.Authoring' -Parameters @{ Git = $script:git; Root = $clone } {
            param($Git, $Root)
            Resolve-AvmTerraformUpgradeBaseline -Root $Root -GitPath $Git -TagPrefix 'tf/res/x/one/' | Should -BeExactly 'tf/res/x/one/0.10.0'
        }
    }

    It 'warns and uses the clone''s own releases when origin cannot be read' {
        $clone = New-ShallowClone
        & $script:git -C $clone fetch -q --depth 1 origin 'refs/tags/tf/res/x/one/0.9.0:refs/tags/tf/res/x/one/0.9.0'
        & $script:git -C $clone remote set-url origin (Join-Path $TestDrive 'missing')
        Mock -ModuleName Avm.Authoring Write-AvmLog {}
        InModuleScope 'Avm.Authoring' -Parameters @{ Git = $script:git; Root = $clone } {
            param($Git, $Root)
            Resolve-AvmTerraformUpgradeBaseline -Root $Root -GitPath $Git -TagPrefix 'tf/res/x/one/' | Should -BeExactly 'tf/res/x/one/0.9.0'
        }
        Should -Invoke Write-AvmLog -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter { $Level -eq 'Warning' -and $Message -like '*may be out of date*' }
    }

    It 'never upgrades a release commit from itself, even when it is the only release in the clone' {
        $clone = New-ShallowClone
        & $script:git -C $clone fetch -q --depth 1 origin 'refs/tags/tf/res/x/one/0.10.0:refs/tags/tf/res/x/one/0.10.0'
        & $script:git -C $clone checkout -q 'tf/res/x/one/0.10.0'
        InModuleScope 'Avm.Authoring' -Parameters @{ Git = $script:git; Root = $clone } {
            param($Git, $Root)
            Resolve-AvmTerraformUpgradeBaseline -Root $Root -GitPath $Git -TagPrefix 'tf/res/x/one/' | Should -BeExactly 'tf/res/x/one/0.9.0'
        }
    }

    It 'has no baseline for a module that was never released' {
        InModuleScope 'Avm.Authoring' -Parameters @{ Git = $script:git; Root = (New-ShallowClone) } {
            param($Git, $Root)
            Resolve-AvmTerraformUpgradeBaseline -Root $Root -GitPath $Git -TagPrefix 'tf/res/x/new/' | Should -BeNullOrEmpty
        }
    }

    It 'uses a requested release and rejects one that does not exist' {
        $clone = New-ShallowClone
        InModuleScope 'Avm.Authoring' -Parameters @{ Git = $script:git; Root = $clone } {
            param($Git, $Root)
            Resolve-AvmTerraformUpgradeBaseline -Root $Root -GitPath $Git -TagPrefix 'tf/res/x/one/' -Requested 'v0.9.0' | Should -BeExactly 'tf/res/x/one/0.9.0'
            Resolve-AvmTerraformUpgradeBaseline -Root $Root -GitPath $Git -Requested 'v0.9.0' | Should -BeExactly 'v0.9.0'
            { Resolve-AvmTerraformUpgradeBaseline -Root $Root -GitPath $Git -TagPrefix 'tf/res/x/one/' -Requested '0.2.0' } |
                Should -Throw "*Baseline release tag 'tf/res/x/one/0.2.0' does not exist locally or on origin*"
        }
    }

    It 'fails instead of reporting no release when origin cannot be read' {
        $clone = New-ShallowClone
        & $script:git -C $clone remote set-url origin (Join-Path $TestDrive 'missing')
        InModuleScope 'Avm.Authoring' -Parameters @{ Git = $script:git; Root = $clone } {
            param($Git, $Root)
            { Resolve-AvmTerraformUpgradeBaseline -Root $Root -GitPath $Git -TagPrefix 'tf/res/x/one/' } | Should -Throw '*Cannot list release tags*'
        }
    }
}

Describe 'Get-AvmTerraformUpgradeFollowUp' {
    It 'accepts drift the release already has, also on an instance added later, and fails anything else: <Case>' -ForEach @(
        @{ Case = 'known address'; Address = 'module.m.azapi_resource.role["a.b"]'; Kind = 'replace'; Paths = @('body.x'); Unexpected = $false }
        @{ Case = 'new instance, same drift'; Address = 'module.m.azapi_resource.role["new[0]"]'; Kind = 'update'; Paths = @('body.properties.principalType'); Unexpected = $false }
        @{ Case = 'new instance, more than that drift'; Address = 'module.m.azapi_resource.role["new"]'; Kind = 'update'; Paths = @('body.properties.principalType', 'body.properties.principalId'); Unexpected = $true }
        @{ Case = 'new instance, replaced'; Address = 'module.m.azapi_resource.role["new"]'; Kind = 'replace'; Paths = @('body.properties.principalType'); Unexpected = $true }
        @{ Case = 'another resource'; Address = 'module.m.azapi_resource.other["a.b"]'; Kind = 'update'; Paths = @('body.properties.principalType'); Unexpected = $true }
    ) {
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ Change = [pscustomobject]@{ Address = $Address; Kind = $Kind; Telemetry = $false; ChangedPaths = [string[]]$Paths } } {
            param($Change)
            $findings = [System.Collections.Generic.List[object]]::new()
            $text = Get-AvmTerraformUpgradeFollowUp -Plan ([pscustomobject]@{ ExitCode = 2; Error = $null; Summary = [pscustomobject]@{ Changes = @($Change) } }) `
                -Rule 'day2-plan-changes' -Findings $findings -Noise @(
                [pscustomobject]@{ Address = 'module.m.azapi_resource.role["a.b"]'; Kind = 'update'; ChangedPaths = [string[]]@('body.properties.principalType', 'output (known after apply)') })
            [pscustomobject]@{ Text = $text; Findings = $findings.Count }
        }
        $result.Findings | Should -Be ([int]$Unexpected)
        $result.Text | Should -BeExactly $(if ($Unexpected) { '1 unexpected change(s)' } else { 'No new changes' })
    }
}

Describe 'Upgrade test workspace inside the module' {
    BeforeEach {
        $script:insideModule = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:insideWorkspace = Join-Path $script:insideModule '.upgrade'
        foreach ($file in 'main.tf', 'modules/a/main.tf', 'modules/a/.terraform/x.tf', 'examples/default/main.tf', '.upgrade/t1/examples/default/main.tf', '.upgrade/release/main.tf') {
            $path = Join-Path $script:insideModule $file
            $null = New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force
            Set-Content -LiteralPath $path -Value 'terraform {}'
        }
    }

    It 'copies the module into the workspace without the workspace' {
        $target = Join-Path $script:insideWorkspace 't1'
        InModuleScope 'Avm.Authoring' -Parameters @{ Module = $script:insideModule; Workspace = $script:insideWorkspace; Target = $target } {
            param($Module, $Workspace, $Target)
            Copy-AvmTerraformUpgradeTree -Source $Module -Destination $Target -ExcludePath @((Join-Path $Module 'examples'), $Workspace)
        }
        $copied = Get-ChildItem -LiteralPath $target -Recurse -File -Force | ForEach-Object { [IO.Path]::GetRelativePath($target, $_.FullName).Replace('\', '/') }
        @($copied | Sort-Object) | Should -Be @('examples/default/main.tf', 'main.tf', 'modules/a/main.tf')
    }

    It 'finishes even when the workspace is not recognized as the one inside the module' {
        $target = Join-Path $script:insideWorkspace 't1'
        InModuleScope 'Avm.Authoring' -Parameters @{ Module = $script:insideModule; Target = $target } {
            param($Module, $Target)
            Copy-AvmTerraformUpgradeTree -Source $Module -Destination $Target
        }
        Test-Path -LiteralPath (Join-Path $target 'main.tf') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $target '.upgrade' 't1' '.upgrade') | Should -BeFalse
    }

    It 'does not count the workspace as a local change' {
        $git = (Get-Command -Name git -CommandType Application | Select-Object -First 1).Source
        & $git -C $script:insideModule init -q
        & $git -C $script:insideModule add -- main.tf modules examples
        & $git -C $script:insideModule -c user.name=avm -c user.email=avm@example.com -c commit.gpgsign=false commit -q -m 'module'
        InModuleScope 'Avm.Authoring' -Parameters @{ Git = $git; Module = $script:insideModule; Workspace = $script:insideWorkspace } {
            param($Git, $Module, $Workspace)
            Get-AvmTerraformUpgradeCandidateLabel -Root $Module -GitPath $Git -Workspace $Workspace | Should -Not -Match 'local changes'
            Set-Content -LiteralPath (Join-Path $Module 'main.tf') -Value '# edited'
            Get-AvmTerraformUpgradeCandidateLabel -Root $Module -GitPath $Git -Workspace $Workspace | Should -Match 'local changes'
        }
    }
}

Describe 'Remove-AvmUpgradeLock' {
    It 'removes every lock in the groups and counts them' {
        Mock -ModuleName Avm.Authoring Invoke-AvmArmRequest {
            $locks = if ($Url -like '*/rg-a/providers/Microsoft.Authorization/locks?*') { @(@{ id = '/subscriptions/s/resourceGroups/rg-a/providers/x/locks/one' }, @{ id = '/subscriptions/s/resourceGroups/rg-a/providers/x/locks/two' }) } else { @() }
            [pscustomobject]@{ Status = 'ok'; Body = @{ value = $locks }; Error = $null }
        }
        $removed = InModuleScope 'Avm.Authoring' {
            Remove-AvmUpgradeLock -ResourceGroupId '/subscriptions/s/resourceGroups/rg-a', '/subscriptions/s/resourceGroups/rg-b' `
                -Cli ([pscustomobject]@{}) -Policy (Get-AvmTerraformUpgradePolicy) -Confirm:$false
        }
        $removed | Should -Be 2
        foreach ($name in 'one', 'two') {
            Should -Invoke Invoke-AvmArmRequest -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter { $Method -eq 'delete' -and $Url -like "https://*/rg-a/providers/x/locks/${name}?api-version=*" }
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
