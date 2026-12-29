#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $script:moduleRoot = Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..' '..' 'src' 'Avm.Authoring')
    Import-Module (Join-Path $script:moduleRoot 'Avm.Authoring.psd1') -Force
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Select-AvmTerraformUpgradeAlternate' {
    BeforeAll {
        $script:candidates = @(
            [pscustomobject]@{ Name = 'complete'; Keys = [string[]]@('input:lock', 'input:role_assignments', 'input:rules'); Scenario = 'other' }
            [pscustomobject]@{ Name = 'default'; Keys = [string[]]@(); Scenario = 'defaults' }
            [pscustomobject]@{ Name = 'interfaces'; Keys = [string[]]@('input:lock', 'input:role_assignments'); Scenario = 'other' }
            [pscustomobject]@{ Name = 'rules'; Keys = [string[]]@('input:rules'); Scenario = 'other' }
            [pscustomobject]@{ Name = 'tried'; Keys = [string[]]@('input:lock', 'input:role_assignments', 'input:rules'); Scenario = 'other' }
        )
    }

    It 'picks the untried example sharing most features, and none that shares no feature' {
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $script:candidates } {
            param($C)
            [pscustomobject]@{
                Best = (Select-AvmTerraformUpgradeAlternate -Candidate $C -Failed $C[0] -Exclude @('tried')).Name
                None = Select-AvmTerraformUpgradeAlternate -Candidate $C -Failed $C[0] -Exclude @('tried', 'interfaces', 'rules')
            }
        }
        $result.Best | Should -Be 'interfaces'
        $result.None | Should -BeNullOrEmpty
    }

    It 'prefers the defaults scenario when the failed example exercised nothing' {
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $script:candidates } {
            param($C)
            $failed = [pscustomobject]@{ Name = 'basic'; Keys = [string[]]@(); Scenario = 'other' }
            (Select-AvmTerraformUpgradeAlternate -Candidate $C -Failed $failed).Name
        }
        $result | Should -Be 'default'
    }
}

Describe 'Get-AvmTerraformUpgradeDay2' {
    BeforeAll {
        $script:exampleDir = Join-Path $TestDrive 'example'
        $null = New-Item -ItemType Directory -Path $script:exampleDir -Force
        [System.IO.File]::WriteAllText((Join-Path $script:exampleDir 'main.tf'),
            "terraform {`n  required_providers {`n    azurerm = {`n      source = `"hashicorp/azurerm`"`n    }`n  }`n}`n")
        $script:injection = [pscustomobject]@{
            RoleCalls         = [string[]]@('asg')
            PrincipalVariable = 'avm_upgrade_test_principal_id'
            RoleAssignments   = @([pscustomobject]@{ Key = 'avm_upgrade_test_role_name'; Role = 'reader' })
        }
    }

    It 'adds a role assignment for a new identity in the resource group and tags the call, leaving existing assignments alone' {
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ D = $script:exampleDir; I = $script:injection } {
            param($D, $I)
            $call = [pscustomobject]@{ Name = 'asg'; Kind = 'root'; Inputs = [ordered]@{
                    resource_group_name = 'azurerm_resource_group.this.name'
                    location            = 'azurerm_resource_group.this.location'
                    tags                = '{ env = "test" }'
                }
            }
            Get-AvmTerraformUpgradeDay2 -RootCall @($call) -Injection $I -CandidateVariable @{ role_assignments = @{}; tags = @{} } -ExampleDirectory $D `
                -Configuration ([pscustomobject]@{ Day2 = $true }) -Policy (Get-AvmTerraformUpgradePolicy)
        }
        $result.Content | Should -Match 'merge_object_attributes = true\s+asraw \{\s+role_assignments = \{\s+avm_upgrade_test_day2_new_principal = \{'
        $result.Content | Should -Match 'principal_id\s+= azapi_resource\.avm_upgrade_test_day2_identity\.output\.properties\.principalId'
        $result.Content | Should -Not -Match 'avm_upgrade_test_role_name|description'
        $result.Content | Should -Match 'parent_id = regex\("\(\?i\)\^/subscriptions/\[\^/\]\+/resourceGroups/\[\^/\]\+", azurerm_resource_group\.this\.id\)'
        $result.Content | Should -Match 'isolationScope = "Regional"'
        $result.Content | Should -Match 'target_block_address\s+= "terraform"'
        $result.Content | Should -Match 'merge_object_attributes = true\s+asraw \{\s+tags = \{ avm_upgrade_test = "day2" \}'
        $result.Skipped | Should -BeNullOrEmpty
    }

    It 'adds the new role assignment to a map the example writes itself and merges the tag into tags it passes by reference' {
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ D = $script:exampleDir } {
            param($D)
            $injection = [pscustomobject]@{ RoleCalls = [string[]]@(); PrincipalVariable = $null; RoleAssignments = @() }
            $call = [pscustomobject]@{ Name = 'nsg'; Kind = 'root'; Inputs = [ordered]@{
                    parent_id        = 'azurerm_resource_group.this.id'
                    location         = 'azurerm_resource_group.this.location'
                    role_assignments = '{ reader = { role_definition_id_or_name = "Reader", principal_id = data.azurerm_client_config.current.object_id } }'
                    tags             = 'local.tags'
                }
            }
            Get-AvmTerraformUpgradeDay2 -RootCall @($call) -Injection $injection -CandidateVariable @{ role_assignments = @{}; tags = @{} } -ExampleDirectory $D `
                -Configuration ([pscustomobject]@{ Day2 = $true }) -Policy (Get-AvmTerraformUpgradePolicy)
        }
        $result.Content | Should -Match 'target_block_address\s+= "module\.nsg"\s+merge_object_attributes = true\s+asraw \{\s+role_assignments = \{'
        $result.Content | Should -Match 'target_block_address\s+= "module\.nsg"\s+asraw \{\s+tags = merge\(local\.tags, \{ avm_upgrade_test = "day2" \}\)'
    }

    It 'quotes a location the example writes as a plain string' {
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ D = $script:exampleDir; I = $script:injection } {
            param($D, $I)
            $call = [pscustomobject]@{ Name = 'asg'; Kind = 'root'; Inputs = [ordered]@{ parent_id = 'azurerm_resource_group.this.id'; location = 'eastus' } }
            Get-AvmTerraformUpgradeDay2 -RootCall @($call) -Injection $I -CandidateVariable @{ role_assignments = @{} } -ExampleDirectory $D `
                -Configuration ([pscustomobject]@{ Day2 = $true }) -Policy (Get-AvmTerraformUpgradePolicy)
        }
        $result.Content | Should -Match 'location  = "eastus"'
    }
    It 'says why it cannot place the new identity' {
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ D = $script:exampleDir; I = $script:injection } {
            param($D, $I)
            $call = [pscustomobject]@{ Name = 'asg'; Kind = 'root'; Inputs = [ordered]@{ parent_id = 'var.parent_id'; location = 'var.location'; tags = 'var.tags' } }
            Get-AvmTerraformUpgradeDay2 -RootCall @($call) -Injection $I -CandidateVariable @{ role_assignments = @{}; tags = @{} } -ExampleDirectory $D `
                -Configuration ([pscustomobject]@{ Day2 = $true }) -Policy (Get-AvmTerraformUpgradePolicy)
        }
        $result.Content | Should -Not -Match 'avm_upgrade_test_day2_identity'
        $result.Skipped | Should -Be @("No new-principal role assignment on module.asg: its parent isn't a resource group reference the policy recognises.")
    }

    It 'skips the new identity for an iterated call and merges the tag into a for expression' {
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ D = $script:exampleDir; I = $script:injection } {
            param($D, $I)
            $call = [pscustomobject]@{ Name = 'asg'; Kind = 'root'; Iterated = $true; Inputs = [ordered]@{
                    resource_group_name = 'azurerm_resource_group.this[each.key].name'
                    location            = 'each.value.location'
                    tags                = '{ for k, v in var.tags : k => v }'
                }
            }
            Get-AvmTerraformUpgradeDay2 -RootCall @($call) -Injection $I -CandidateVariable @{ role_assignments = @{}; tags = @{} } -ExampleDirectory $D `
                -Configuration ([pscustomobject]@{ Day2 = $true }) -Policy (Get-AvmTerraformUpgradePolicy)
        }
        $result.Content | Should -Match 'tags = merge\(\{ for k, v in var\.tags : k => v \}, \{ avm_upgrade_test = "day2" \}\)'
        $result.Content | Should -Not -Match 'merge_object_attributes'
        $result.Skipped | Should -Be @('No new-principal role assignment on module.asg: it uses for_each or count.')
    }

    It 'changes nothing when the module turns the day-2 change off, and says so' {
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ D = $script:exampleDir; I = $script:injection } {
            param($D, $I)
            $call = [pscustomobject]@{ Name = 'asg'; Kind = 'root'; Inputs = [ordered]@{ location = 'x' } }
            Get-AvmTerraformUpgradeDay2 -RootCall @($call) -Injection $I -CandidateVariable @{ tags = @{} } -ExampleDirectory $D `
                -Configuration ([pscustomobject]@{ Day2 = $false }) -Policy (Get-AvmTerraformUpgradePolicy)
        }
        $result.Content | Should -BeNullOrEmpty
        $result.Skipped | Should -Be @('Turned off by "day2": false in .avm/upgrade-test.json.')
    }

    It 'says why it changes nothing: <Case>' -ForEach @(
        @{ Case = 'no call to the module root'; Calls = 0; Variables = @('role_assignments', 'tags'); Expected = @('The example does not call the module root.') }
        @{ Case = 'neither input'; Calls = 1; Variables = @(); Expected = @(
                'No new-principal role assignment: the module has no role_assignments input.'
                'No tag: the module has no tags input.') }
        @{ Case = 'no role assignments set or injected'; Calls = 1; Variables = @('role_assignments'); Expected = @(
                'No new-principal role assignment on module.pip: it sets no role assignments and none were injected.'
                'No tag: the module has no tags input.') }
    ) {
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ D = $script:exampleDir; Calls = $Calls; Variables = $Variables } {
            param($D, $Calls, $Variables)
            $injection = [pscustomobject]@{ RoleCalls = [string[]]@(); PrincipalVariable = $null; RoleAssignments = @() }
            $call = [pscustomobject]@{ Name = 'pip'; Kind = 'root'; Inputs = [ordered]@{
                    parent_id = 'azurerm_resource_group.this.id'
                    location  = 'azurerm_resource_group.this.location'
                }
            }
            $candidate = @{}
            foreach ($name in $Variables) { $candidate[$name] = @{} }
            Get-AvmTerraformUpgradeDay2 -RootCall @(@($call) | Select-Object -First $Calls) -Injection $injection -CandidateVariable $candidate -ExampleDirectory $D `
                -Configuration ([pscustomobject]@{ Day2 = $true }) -Policy (Get-AvmTerraformUpgradePolicy)
        }
        $result.Content | Should -BeNullOrEmpty
        $result.Skipped | Should -Be $Expected
    }
}

Describe 'Get-AvmTerraformUpgradeDay2Summary' {
    It 'reports what changed and what was skipped, and says when nothing ran' {
        $result = InModuleScope 'Avm.Authoring' {
            [pscustomobject]@{
                Ran     = Get-AvmTerraformUpgradeDay2Summary -Note @('set tag avm_upgrade_test on module.pip') -Result '0 added, 1 changed, 0 destroyed; next plan: No changes' `
                    -Skipped @('No new-principal role assignment on module.pip: it sets no role assignments and none were injected.')
                Skipped = Get-AvmTerraformUpgradeDay2Summary -Skipped @('Turned off by "day2": false in .avm/upgrade-test.json.')
            }
        }
        $result.Ran | Should -BeExactly ('set tag avm_upgrade_test on module.pip: 0 added, 1 changed, 0 destroyed; next plan: No changes. ' +
            'No new-principal role assignment on module.pip: it sets no role assignments and none were injected.')
        $result.Skipped | Should -BeExactly 'Not run. Turned off by "day2": false in .avm/upgrade-test.json.'
    }
}

Describe 'Get-AvmTerraformUpgradeEnvironment' {
    It 'reads the directory from the environment variable and passes only the variables its files declare' {
        $directory = Join-Path $TestDrive 'environment'
        $null = New-Item -ItemType Directory -Path $directory -Force
        [System.IO.File]::WriteAllText((Join-Path $directory 'policy.mptf.hcl'), "variable `"avm_module_variables`" {`n  type = list(string)`n}`n")
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ Directory = $directory } {
            param($Directory)
            $policy = Get-AvmTerraformUpgradePolicy
            $name = $policy['environmentVariable']
            $previous = [Environment]::GetEnvironmentVariable($name)
            [Environment]::SetEnvironmentVariable($name, $Directory)
            try {
                $environment = Get-AvmTerraformUpgradeEnvironment -Policy $policy
            }
            finally {
                [Environment]::SetEnvironmentVariable($name, $previous)
            }
            [pscustomobject]@{
                Files     = $environment.Files
                Variables = Get-AvmTerraformUpgradeEnvironmentVariable -Environment $environment -RootCall @([pscustomobject]@{ Name = 'pip' }) `
                    -ReleaseVariable ([ordered]@{ ip_tags = @{}; resource_group_name = @{}; zones = @{} }) `
                    -CandidateVariable ([ordered]@{ ip_tags = @{}; parent_id = @{}; zones = @{} })
            }
        }
        $result.Files | Should -Be @('policy.mptf.hcl')
        @($result.Variables.Keys) | Should -Be @('avm_module_variables')
        $result.Variables['avm_module_variables'] | Should -Be '["ip_tags","zones"]'
    }

    It 'rejects a directory that does not exist' {
        $missing = Join-Path $TestDrive 'missing'
        {
            InModuleScope 'Avm.Authoring' -Parameters @{ Missing = $missing } {
                param($Missing)
                Get-AvmTerraformUpgradeEnvironment -Path $Missing -Policy (Get-AvmTerraformUpgradePolicy)
            }
        } | Should -Throw '*does not exist*'
    }
}

Describe 'Invoke-AvmTerraformUpgradeChange' {
    It 'fails a replacement the change causes, even at an address that only had a perpetual update' {
        Mock -ModuleName Avm.Authoring Invoke-AvmTerraformUpgradeInit { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = ''; ProviderChanges = [string[]]@() } }
        Mock -ModuleName Avm.Authoring Invoke-AvmTerraformUpgradePlan {
            $changes = if ($PlanPath -like '*-next.tfplan') { @() } else {
                foreach ($address in 'module.m.azapi_resource.role["a"]', 'module.m.azapi_resource.role["b"]') {
                    [pscustomobject]@{
                        Address = $address; Kind = 'replace'; Telemetry = $false; AzureResource = $true; BeforeId = '/subscriptions/s/ra'
                        ReplacePaths = [string[]]@('body.properties.roleDefinitionId'); ChangedPaths = [string[]]@()
                    }
                }
                [pscustomobject]@{
                    Address = 'azapi_resource.identity'; Kind = 'create'; Telemetry = $false; AzureResource = $true; BeforeId = $null
                    ReplacePaths = [string[]]@(); ChangedPaths = [string[]]@()
                }
            }
            [pscustomobject]@{ ExitCode = 2; Error = $null; Summary = [pscustomobject]@{ Changes = @($changes); Counts = [pscustomobject]@{ add = 3; change = 0; destroy = 2 } } }
        }
        Mock -ModuleName Avm.Authoring Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = 'Apply complete! Resources: 3 added, 0 changed, 2 destroyed.'; StdErr = '' } }
        $findings = InModuleScope 'Avm.Authoring' -Parameters @{ Root = $TestDrive } {
            param($Root)
            $list = [System.Collections.Generic.List[object]]::new()
            $null = Invoke-AvmTerraformUpgradeChange -Name 'day2' -TerraformPath 'terraform' -Directory $Root -EnvVars @{} -CaseRoot $Root -Configuration @{} `
                -Policy (Get-AvmTerraformUpgradePolicy) -Label 'examples/default' -Findings $list -AllowCreate -Noise @(
                [pscustomobject]@{ Address = 'module.m.azapi_resource.role["a"]'; Kind = 'update'; ChangedPaths = [string[]]@('tags') }
                [pscustomobject]@{ Address = 'module.m.azapi_resource.role["b"]'; Kind = 'replace'; ChangedPaths = [string[]]@() })
            , $list.ToArray()
        }
        $findings.Count | Should -Be 1
        $findings[0].Rule | Should -Be 'day2-replace'
        $findings[0].Address | Should -Be 'module.m.azapi_resource.role["a"]'
        $findings[0].Message | Should -BeLike '*replace triggered by body.properties.roleDefinitionId*'
    }

    It 'undoes a change that cannot be applied, so destroy still works: <Case>' -ForEach @(
        @{ Case = 'init fails'; InitExit = 1; Rule = 'day2-init-failed' }
        @{ Case = 'plan fails'; InitExit = 0; Rule = 'day2-plan-failed' }
    ) {
        $script:initExit = $InitExit
        Mock -ModuleName Avm.Authoring Invoke-AvmTerraformUpgradeInit { [pscustomobject]@{ ExitCode = $script:initExit; StdOut = ''; StdErr = 'Error: broken'; ProviderChanges = [string[]]@() } }
        # Terraform writes the plan file even when planning fails.
        Mock -ModuleName Avm.Authoring Invoke-AvmTerraformUpgradePlan {
            Set-Content -LiteralPath $PlanPath -Value 'incomplete'
            [pscustomobject]@{ ExitCode = 1; Summary = $null; Error = 'broken'; Text = 'Error: broken' }
        }
        $directory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $directory
        Set-Content -LiteralPath (Join-Path $directory 'main.tf') -Value 'original' -NoNewline
        $findings = InModuleScope 'Avm.Authoring' -Parameters @{ Root = $directory } {
            param($Root)
            $configuration = Read-AvmTerraformUpgradeConfiguration -Directory $Root
            Set-Content -LiteralPath (Join-Path $Root 'main.tf') -Value 'broken'
            $list = [System.Collections.Generic.List[object]]::new()
            $null = Invoke-AvmTerraformUpgradeChange -Name 'day2' -TerraformPath 'terraform' -Directory $Root -EnvVars @{} -CaseRoot $Root -Configuration $configuration `
                -Policy (Get-AvmTerraformUpgradePolicy) -Label 'examples/default' -Findings $list
            , $list.ToArray()
        }
        $findings.Rule | Should -Be $Rule
        Get-Content -LiteralPath (Join-Path $directory 'main.tf') -Raw | Should -BeExactly 'original'
    }

    It 'flags a new role assignment that does not retry PrincipalNotFound' {
        Mock -ModuleName Avm.Authoring Invoke-AvmTerraformUpgradeInit { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = ''; ProviderChanges = [string[]]@() } }
        Mock -ModuleName Avm.Authoring Invoke-AvmTerraformUpgradePlan {
            $changes = if ($PlanPath -like '*-next.tfplan') { @() } else {
                foreach ($module in 'plain', 'retried') {
                    [pscustomobject]@{
                        Address = ('module.{0}.azapi_resource.role_assignments["new"]' -f $module); Type = 'azapi_resource'; Kind = 'create'
                        Telemetry = $false; AzureResource = $true; BeforeId = $null; ReplacePaths = [string[]]@(); ChangedPaths = [string[]]@()
                        RetryPatterns = [string[]]@(if ($module -eq 'retried') { 'PrincipalNotFound' })
                    }
                }
            }
            [pscustomobject]@{ ExitCode = 2; Error = $null; Text = $null; Summary = [pscustomobject]@{ Changes = @($changes); Counts = [pscustomobject]@{ add = 2; change = 0; destroy = 0 } } }
        }
        Mock -ModuleName Avm.Authoring Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = 'Apply complete! Resources: 2 added, 0 changed, 0 destroyed.'; StdErr = '' } }
        $findings = InModuleScope 'Avm.Authoring' -Parameters @{ Root = $TestDrive } {
            param($Root)
            $list = [System.Collections.Generic.List[object]]::new()
            $null = Invoke-AvmTerraformUpgradeChange -Name 'day2' -TerraformPath 'terraform' -Directory $Root -EnvVars @{} -CaseRoot $Root -Configuration @{} `
                -Policy (Get-AvmTerraformUpgradePolicy) -Label 'examples/default' -Findings $list -AllowCreate -RetryAddressSuffix '["new"]' -RetryError 'PrincipalNotFound'
            , $list.ToArray()
        }
        $findings.Count | Should -Be 1
        $findings[0].Rule | Should -Be 'day2-no-retry'
        $findings[0].Severity | Should -Be 'review'
        $findings[0].Address | Should -Be 'module.plain.azapi_resource.role_assignments["new"]'
    }
}

Describe 'Invoke-AvmTerraformUpgradeChange with a role assignment that hits PrincipalNotFound' {
    It 'fails only when the release would have retried: <Case>' -ForEach @(
        @{ Case = 'release has the same gap'; Type = 'azapi_resource'; Patterns = @(); Release = 'module.m.azapi_resource.role_assignments["a"]'; Code = 'PrincipalNotFound'; Severity = 'review' }
        @{ Case = 'release used AzureRM'; Type = 'azurerm_role_assignment'; Patterns = @(); Release = 'module.m.azurerm_role_assignment.this["a"]'; Code = 'PrincipalNotFound'; Severity = 'fail' }
        @{ Case = 'release retried'; Type = 'azapi_resource'; Patterns = @('PrincipalNotFound'); Release = 'module.m.azapi_resource.role_assignments["a"]'; Code = 'PrincipalNotFound'; Severity = 'fail' }
        @{ Case = 'gap is in another module call'; Type = 'azapi_resource'; Patterns = @(); Release = 'module.main.azapi_resource.role_assignments["a"]'; Code = 'PrincipalNotFound'; Severity = 'fail' }
        @{ Case = 'another error'; Type = 'azapi_resource'; Patterns = @(); Release = 'module.m.azapi_resource.role_assignments["a"]'; Code = 'AuthorizationFailed'; Severity = 'fail' }
    ) {
        $script:applyError = $Code
        Mock -ModuleName Avm.Authoring Invoke-AvmTerraformUpgradeInit { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = ''; ProviderChanges = [string[]]@() } }
        Mock -ModuleName Avm.Authoring Invoke-AvmTerraformUpgradePlan {
            $change = [pscustomobject]@{
                Address = 'module.m.azapi_resource.role_assignments["new"]'; Type = 'azapi_resource'; Kind = 'create'; Telemetry = $false; AzureResource = $true
                BeforeId = $null; ReplacePaths = [string[]]@(); ChangedPaths = [string[]]@(); RetryPatterns = [string[]]@()
            }
            [pscustomobject]@{ ExitCode = 2; Error = $null; Text = $null; Summary = [pscustomobject]@{ Changes = @($change); Counts = [pscustomobject]@{ add = 1; change = 0; destroy = 0 } } }
        }
        Mock -ModuleName Avm.Authoring Invoke-AvmProcess {
            [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = "Error: Failed to create/update resource`n`n  with module.m.azapi_resource.role_assignments[`"new`"],`n`nERROR CODE: $($script:applyError)`n" }
        }
        $released = [pscustomobject]@{ Address = $Release; Type = $Type; BeforeId = '/subscriptions/s/resourceGroups/rg/providers/Microsoft.Authorization/roleAssignments/1'; RetryPatterns = [string[]]$Patterns }
        $findings = InModuleScope 'Avm.Authoring' -Parameters @{ Root = $TestDrive; Released = $released } {
            param($Root, $Released)
            $list = [System.Collections.Generic.List[object]]::new()
            $null = Invoke-AvmTerraformUpgradeChange -Name 'day2' -TerraformPath 'terraform' -Directory $Root -EnvVars @{} -CaseRoot $Root -Configuration @{} `
                -Policy (Get-AvmTerraformUpgradePolicy) -Label 'examples/default' -Findings $list -AllowCreate -RetryAddressSuffix '["new"]' -RetryError 'PrincipalNotFound' -Release @($Released)
            , $list.ToArray()
        }
        ($findings | Where-Object Rule -EQ 'day2-apply-failed').Severity | Should -BeExactly $Severity
    }
}

Describe 'Test-AvmTerraformUpgradeReleaseLockGap' {
    It 'recognizes a blocked destroy the release is open to as well: <Case>' -ForEach @(
        @{ Case = 'lock does not wait'; LockDependsOn = @('module.m.azapi_resource.this'); Lock = $true; Other = ''; Blocked = 'Microsoft.Authorization/roleAssignments/1'; Expected = $true }
        @{ Case = 'lock waits for them'; LockDependsOn = @('module.m.azapi_resource.this', 'module.m.azapi_resource.role'); Lock = $true; Other = ''; Blocked = 'Microsoft.Authorization/roleAssignments/1'; Expected = $false }
        @{ Case = 'kind of resource the release lacks'; LockDependsOn = @('module.m.azapi_resource.this'); Lock = $true; Other = ''; Blocked = 'Microsoft.Insights/diagnosticSettings/1'; Expected = $false }
        @{ Case = 'release without a lock'; LockDependsOn = @(); Lock = $false; Other = ''; Blocked = 'Microsoft.Authorization/roleAssignments/1'; Expected = $false }
        @{ Case = 'another error as well'; LockDependsOn = @('module.m.azapi_resource.this'); Lock = $true; Other = "Error: Failed to delete resource`n`nERROR CODE: AuthorizationFailed`n"; Blocked = 'Microsoft.Authorization/roleAssignments/1'; Expected = $false }
    ) {
        $scope = '/subscriptions/s/resourceGroups/rg/providers/Microsoft.X/things/t'
        $resources = @(
            @{ address = 'module.m["k"].azapi_resource.this'; mode = 'managed'; type = 'azapi_resource'; values = @{ id = $scope } }
            @{ address = 'module.m["k"].azapi_resource.role["a.b"]'; mode = 'managed'; type = 'azapi_resource'; values = @{ id = "$scope/providers/Microsoft.Authorization/roleAssignments/1" }; depends_on = @('module.m.azapi_resource.this') }
            if ($Lock) { @{ address = 'module.m["k"].azapi_resource.lock[0]'; mode = 'managed'; type = 'azapi_resource'; values = @{ id = "$scope/providers/Microsoft.Authorization/locks/l" }; depends_on = $LockDependsOn } }
        )
        $text = "Error: Failed to delete resource`n`nERROR CODE: ScopeLocked`n  `"message`": `"The scope '$scope/providers/$Blocked' cannot perform delete operation because following scope(s) are locked: '$scope'.`"`n$Other"
        InModuleScope 'Avm.Authoring' -Parameters @{ Resources = $resources; Text = $text } {
            param($Resources, $Text)
            $release = Get-AvmTerraformStateResource -State @{ values = @{ root_module = @{ child_modules = @(@{ resources = $Resources }) } } }
            Test-AvmTerraformUpgradeReleaseLockGap -Release $release -Text $Text -BlockedPattern (Get-AvmTerraformUpgradePolicy)['arm']['lockedDeletePattern']
        } | Should -Be $Expected
    }
}

Describe 'Test-AvmTerraformUpgradeSetupFailure' {
    It 'blames the test only when every error names a resource the test added' {
        $result = InModuleScope 'Avm.Authoring' {
            $address = @('azapi_resource.avm_upgrade_test_day2_identity')
            $progress = "azapi_resource.avm_upgrade_test_day2_identity: Creating...`n"
            [pscustomobject]@{
                Config  = Test-AvmTerraformUpgradeSetupFailure -SetupAddress $address -Text ($progress +
                    "Error: Error in function call`n  on avm_upgrade_test.tf line 9, in resource `"azapi_resource`" `"avm_upgrade_test_day2_identity`":`n")
                Module  = Test-AvmTerraformUpgradeSetupFailure -SetupAddress $address -Text ($progress +
                    "Error: Failed to create/update resource`n  with module.asg.azapi_resource.role_assignments[`"new`"],`nPrincipalNotFound`n")
                Mixed   = Test-AvmTerraformUpgradeSetupFailure -SetupAddress $address -Text (
                    "Error: Failed`n  with azapi_resource.avm_upgrade_test_day2_identity,`nError: Failed`n  with module.asg.azapi_resource.this,`n")
            }
        }
        $result.Config | Should -BeTrue
        $result.Module | Should -BeFalse
        $result.Mixed | Should -BeFalse
    }
}

Describe 'Invoke-AvmTerraformUpgradeCleanup' {
    It 'unlocks, tags and destroys unfinished cases, deletes their resource groups when destroy fails and records the outcome' {
        $workspace = Join-Path $TestDrive 'workspace'
        foreach ($case in @(
                @{ Example = 'done'; Destroyed = $true; ResourceGroups = @() },
                @{ Example = 'stuck'; Destroyed = $false; ResourceGroups = @('/subscriptions/s/resourceGroups/rg-a') })) {
            $directory = Join-Path $workspace $case.Example
            $null = New-Item -ItemType Directory -Path (Join-Path $directory 'example') -Force
            $state = [ordered]@{
                Example = $case.Example; ExampleDirectory = (Join-Path $directory 'example'); Phase = 'upgraded'
                Destroyed = $case.Destroyed; TfVars = @{ TF_VAR_enable_telemetry = 'false' }; ResourceGroups = $case.ResourceGroups
            }
            [System.IO.File]::WriteAllText((Join-Path $directory 'case-state.json'), (ConvertTo-Json -InputObject $state))
        }
        Mock -ModuleName Avm.Authoring ConvertFrom-AvmDotEnv { @{} }
        Mock -ModuleName Avm.Authoring Get-AvmTerraformAuthenticationEnvironment { @{} }
        Mock -ModuleName Avm.Authoring Invoke-AvmTerraformUpgradeInit { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = ''; ProviderChanges = [string[]]@() } }
        Mock -ModuleName Avm.Authoring Get-AvmTerraformUpgradeState { [pscustomobject]@{ Address = 'azurerm_resource_group.extra'; Id = '/subscriptions/s/resourceGroups/rg-b' } }
        $script:cleanupOrder = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName Avm.Authoring Remove-AvmUpgradeLock { $script:cleanupOrder.Add('unlock ' + ($ResourceGroupId -join ',')); 1 }
        Mock -ModuleName Avm.Authoring Invoke-AvmTerraformE2eCleanup {
            $script:cleanupOrder.Add('destroy')
            [pscustomobject]@{ TagResult = @(); TagErrors = @(); DestroyResult = [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'Error: deleting: ScopeLocked' }; StatePresent = $true }
        }
        Mock -ModuleName Avm.Authoring Remove-AvmUpgradeResourceGroup { foreach ($id in $ResourceGroupId) { [pscustomobject]@{ Name = ($id -split '/')[-1]; Outcome = 'deleted' } } }
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ Workspace = $workspace } {
            param($Workspace)
            Invoke-AvmTerraformUpgradeCleanup -Workspace $Workspace -TerraformPath 'terraform' -Cli ([pscustomobject]@{}) `
                -Policy (Get-AvmTerraformUpgradePolicy) -ModulePath 'tf/res/x/one' -StartTime ([datetime]::UtcNow)
        }
        $result.FilesProcessed | Should -Be 1
        $result.Status | Should -Be 'pass'
        $script:cleanupOrder | Should -Be @('unlock /subscriptions/s/resourceGroups/rg-a,/subscriptions/s/resourceGroups/rg-b', 'destroy')
        Should -Invoke Invoke-AvmTerraformE2eCleanup -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
            $Environment['TF_VAR_enable_telemetry'] -eq 'false' -and $ResourceTags['avm-module'] -eq 'tf/res/x/one' -and $ResourceTags['avm-test'] -eq 'stuck'
        }
        Should -Invoke Remove-AvmUpgradeResourceGroup -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
            ($ResourceGroupId -join ',') -eq '/subscriptions/s/resourceGroups/rg-a,/subscriptions/s/resourceGroups/rg-b'
        }
        (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $workspace 'stuck' 'case-state.json')))).Destroyed | Should -BeTrue
    }
}

Describe 'Restore-AvmTerraformUpgradeConfiguration' {
    It 'undoes edits to the example, including files the change added' {
        $directory = Join-Path $TestDrive 'restore'
        $null = New-Item -ItemType Directory -Path $directory
        Set-Content -LiteralPath (Join-Path $directory 'main.tf') -Value 'original' -NoNewline
        Set-Content -LiteralPath (Join-Path $directory 'terraform.tfstate') -Value 'state' -NoNewline
        InModuleScope 'Avm.Authoring' -Parameters @{ Directory = $directory } {
            param($Directory)
            $configuration = Read-AvmTerraformUpgradeConfiguration -Directory $Directory
            Set-Content -LiteralPath (Join-Path $Directory 'main.tf') -Value 'broken'
            Set-Content -LiteralPath (Join-Path $Directory 'avm_upgrade_test.tf') -Value 'added'
            Set-Content -LiteralPath (Join-Path $Directory 'terraform.tfstate') -Value 'newer state' -NoNewline
            Restore-AvmTerraformUpgradeConfiguration -Directory $Directory -Configuration $configuration
        }
        Get-Content -LiteralPath (Join-Path $directory 'main.tf') -Raw | Should -BeExactly 'original'
        Test-Path -LiteralPath (Join-Path $directory 'avm_upgrade_test.tf') | Should -BeFalse
        Get-Content -LiteralPath (Join-Path $directory 'terraform.tfstate') -Raw | Should -BeExactly 'newer state'
    }
}
