#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $script:moduleRoot = Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..' '..' 'src' 'Avm.Authoring')
    Import-Module (Join-Path $script:moduleRoot 'Avm.Authoring.psd1') -Force
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Set-AvmBicepTemplateResourceOverride' {
    It 'sets properties on deployed resources of the type, including in nested deployments and expressions' {
        $result = InModuleScope 'Avm.Authoring' {
            $template = ConvertFrom-AvmStrictJson -Json '{
                "resources": [
                    { "type": "Microsoft.ManagedIdentity/userAssignedIdentities", "apiVersion": "2023-01-31", "name": "top" },
                    { "type": "Microsoft.Resources/deployments", "apiVersion": "2022-09-01", "name": "nested", "properties": { "template": { "resources": {
                        "identity": { "type": "microsoft.managedidentity/userassignedidentities", "apiVersion": "2023-01-31", "name": "inner", "properties": { "tags": {} } },
                        "existing": { "type": "Microsoft.ManagedIdentity/userAssignedIdentities", "apiVersion": "2023-01-31", "name": "old", "existing": true },
                        "expression": { "type": "Microsoft.ManagedIdentity/userAssignedIdentities", "apiVersion": "2023-01-31", "name": "expr", "properties": "[variables(''p'')]" }
                    } } } }
                ]
            }'
            $override = @{ type = 'Microsoft.ManagedIdentity/userAssignedIdentities'; apiVersion = '2024-11-30'; properties = @{ isolationScope = 'Regional' } }
            [pscustomobject]@{ Count = (Set-AvmBicepTemplateResourceOverride -Template $template -ResourceOverride @($override)); Template = $template }
        }
        $result.Count | Should -Be 3
        $result.Template['resources'][0]['apiVersion'] | Should -BeExactly '2024-11-30'
        $result.Template['resources'][0]['properties']['isolationScope'] | Should -BeExactly 'Regional'
        $nested = $result.Template['resources'][1]['properties']['template']['resources']
        $nested['identity']['properties']['isolationScope'] | Should -BeExactly 'Regional'
        $nested['identity']['properties'].Contains('tags') | Should -BeTrue
        $nested['existing'].Contains('properties') | Should -BeFalse
        $nested['existing']['apiVersion'] | Should -BeExactly '2023-01-31'
        $nested['expression']['apiVersion'] | Should -BeExactly '2024-11-30'
        $nested['expression']['properties'] | Should -BeExactly "[union(variables('p'), json('{`"isolationScope`":`"Regional`"}'))]"
    }
}

Describe 'New-AvmBicepTestTemplate' {
    It 'writes and returns the overridden template, and the compiled one without overrides' {
        $compiled = '{"$schema":"https://schema.management.azure.com/schemas/2018-05-01/subscriptionDeploymentTemplate.json#","resources":[{"type":"Microsoft.ManagedIdentity/userAssignedIdentities","apiVersion":"2023-01-31","name":"id"}]}'
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ Compiled = $compiled; Directory = $TestDrive } {
            param($Compiled, $Directory)
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = $Compiled; StdErr = '' } }
            $tokens = [System.Collections.Generic.Dictionary[string, string]]::new()
            $common = @{ SourcePath = 'main.test.bicep'; BicepPath = 'bicep'; Tokens = $tokens; DeferTokens = $true; Confirm = $false }
            $plain = New-AvmBicepTestTemplate @common -DestinationPath (Join-Path $Directory 'plain.json')
            $overridden = New-AvmBicepTestTemplate @common -DestinationPath (Join-Path $Directory 'overridden.json') `
                -ResourceOverride @(@{ type = 'Microsoft.ManagedIdentity/userAssignedIdentities'; properties = @{ isolationScope = 'Regional' } })
            [pscustomobject]@{ Plain = $plain; Overridden = $overridden; File = [System.IO.File]::ReadAllText((Join-Path $Directory 'overridden.json')) }
        }
        $result.Plain.CompiledContent | Should -BeExactly $compiled
        $result.Overridden.CompiledContent | Should -Match '"isolationScope":"Regional"'
        $result.File | Should -BeExactly $result.Overridden.CompiledContent
        $result.Overridden.Template['resources'][0]['properties']['isolationScope'] | Should -BeExactly 'Regional'
    }
}

Describe 'Invoke-AvmBicepTestE2e -RunId' {
    It 'rejects a run ID that is not 32 lower-case hex characters' {
        {
            InModuleScope 'Avm.Authoring' {
                Mock Get-AvmBicepTestCase { [pscustomobject]@{ RelativeDirectory = 'tests/e2e/max'; RelativePath = 'tests/e2e/max/main.test.bicep'; Ignored = $false } }
                Invoke-AvmBicepTestE2e -Context ([pscustomobject]@{ Root = 'module'; Ecosystem = 'bicep' }) -RunId ('A' * 32) -Confirm:$false
            }
        } | Should -Throw '*explicit -RunId*'
    }

    It 'rejects a run ID shared by more than one case' {
        {
            InModuleScope 'Avm.Authoring' {
                Mock Get-AvmBicepTestCase {
                    [pscustomobject]@{ RelativeDirectory = 'tests/e2e/max'; RelativePath = 'tests/e2e/max/main.test.bicep'; Ignored = $false }
                    [pscustomobject]@{ RelativeDirectory = 'tests/e2e/defaults'; RelativePath = 'tests/e2e/defaults/main.test.bicep'; Ignored = $false }
                }
                Invoke-AvmBicepTestE2e -Context ([pscustomobject]@{ Root = 'module'; Ecosystem = 'bicep' }) -RunId ('a' * 32) -Confirm:$false
            }
        } | Should -Throw '*explicit -RunId*'
    }
}

Describe 'Get-AvmBicepUpgradeCaseInput' {
    It 'reads the scope and gives newGuid() and utcNow() defaults one value for both deployments' {
        $path = Join-Path $TestDrive 'main.test.bicep'
        Set-Content -LiteralPath $path -Value @(
            "targetScope = 'subscription'"
            '@secure()'
            'param password string = newGuid()'
            "param baseTime string = utcNow('u') // stamp"
            'param stamp string = utcNow()'
            "param mixed string = 'pw-`${newGuid()}'"
            "param plain string = 'abc'"
        )
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ Path = $path } { param($Path) Get-AvmBicepUpgradeCaseInput -Path $Path }
        $result.Scope | Should -BeExactly 'subscription'
        @($result.Pinned.Keys | Sort-Object) | Should -Be @('baseTime', 'password', 'stamp')
        $result.Pinned['password'] | Should -Match '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
        $result.Pinned['baseTime'] | Should -Match '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}Z$'
        $result.Pinned['stamp'] | Should -Match '^\d{8}T\d{6}Z$'
        $result.Unpinned | Should -Be @('mixed')
    }

    It 'treats a test without targetScope as resource-group scoped' {
        $path = Join-Path $TestDrive 'group.test.bicep'
        Set-Content -LiteralPath $path -Value "param name string = 'x'"
        (InModuleScope 'Avm.Authoring' -Parameters @{ Path = $path } { param($Path) Get-AvmBicepUpgradeCaseInput -Path $Path }).Scope |
            Should -BeExactly 'resourceGroup'
    }
}

Describe 'Select-AvmBicepUpgradeCase' {
    It 'prefers max, then waf-aligned, then defaults, then the first test by name: <Expected>' -ForEach @(
        @{ Available = @('defaults', 'max', 'waf-aligned'); Exclude = @(); Expected = 'max' }
        @{ Available = @('defaults', 'max', 'waf-aligned'); Exclude = @('max'); Expected = 'waf-aligned' }
        @{ Available = @('zeta', 'alpha'); Exclude = @(); Expected = 'alpha' }
    ) {
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ Available = $Available; Exclude = $Exclude } {
            param($Available, $Exclude)
            $configuration = [pscustomobject]@{ Examples = [string[]]@(); ExcludeExamples = [string[]]$Exclude }
            Select-AvmBicepUpgradeCase -Available $Available -Configuration $configuration -Policy (Get-AvmBicepUpgradePolicy) -Tag 'avm/res/x/y/0.1.0'
        }
        $result | Should -Be @($Expected)
    }

    It 'runs requested tests and rejects one the release lacks' {
        $result = InModuleScope 'Avm.Authoring' {
            $configuration = [pscustomobject]@{ Examples = [string[]]@('defaults'); ExcludeExamples = [string[]]@() }
            Select-AvmBicepUpgradeCase -Available @('defaults', 'max') -Configuration $configuration -Policy (Get-AvmBicepUpgradePolicy) -Tag 'avm/res/x/y/0.1.0'
        }
        $result | Should -Be @('defaults')
        {
            InModuleScope 'Avm.Authoring' {
                $configuration = [pscustomobject]@{ Examples = [string[]]@(); ExcludeExamples = [string[]]@() }
                Select-AvmBicepUpgradeCase -Available @('max') -Example @('pe') -Configuration $configuration -Policy (Get-AvmBicepUpgradePolicy) -Tag 'avm/res/x/y/0.1.0'
            }
        } | Should -Throw "*Release avm/res/x/y/0.1.0 has no e2e test 'tests/e2e/pe'*"
    }
}

Describe 'Resolve-AvmBicepUpgradeBaseline' {
    It 'starts from the newest release of the module that is not the checked-out commit: <Case>' -ForEach @(
        @{ Case = 'unreleased commit'; Head = 'c00'; Expected = 'avm/res/x/y/0.10.0' }
        @{ Case = 'commit of the newest release'; Head = 'c10'; Expected = 'avm/res/x/y/0.9.0' }
    ) {
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ Head = $Head } {
            param($Head)
            Mock Invoke-AvmTerraformUpgradeGit {
                [pscustomobject]@{ ExitCode = 0; StdOut = "avm/res/x/y/0.9.0|c09|`navm/res/x/y/0.10.0|t10|c10`navm/res/x/y-z/1.0.0|c20|`navm/res/x/y/1.0.0-rc.1|c11|`n"; StdErr = '' }
            } -ParameterFilter { $Argument[0] -ceq 'for-each-ref' }
            Mock Invoke-AvmTerraformUpgradeGit { [pscustomobject]@{ ExitCode = 0; StdOut = "$Head`n"; StdErr = '' } } -ParameterFilter { $Argument[0] -ceq 'rev-parse' }
            Resolve-AvmBicepUpgradeBaseline -RepositoryRoot 'repo' -ModulePath 'avm/res/x/y' -GitPath 'git'
        }
        $result | Should -BeExactly $Expected
    }

    It 'fetches the module''s tags when none are local, and has no baseline for a module that was never released' {
        $result = InModuleScope 'Avm.Authoring' {
            Mock Invoke-AvmTerraformUpgradeGit { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
            [pscustomobject]@{ Baseline = Resolve-AvmBicepUpgradeBaseline -RepositoryRoot 'repo' -ModulePath 'avm/res/x/y' -GitPath 'git' }
        }
        $result.Baseline | Should -BeNullOrEmpty
        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmTerraformUpgradeGit -Exactly 1 -ParameterFilter {
                $Network -and $Argument[0] -ceq 'fetch' -and $Argument -ccontains '+refs/tags/avm/res/x/y/*:refs/tags/avm/res/x/y/*'
            }
        }
    }

    It 'fetches a requested release from origin, shallowly in a shallow clone, and rejects one that does not exist' {
        {
            InModuleScope 'Avm.Authoring' {
                Mock Invoke-AvmTerraformUpgradeGit { [pscustomobject]@{ ExitCode = 0; StdOut = "avm/res/x/y/0.1.0|c01|`n"; StdErr = '' } } -ParameterFilter { $Argument[0] -ceq 'for-each-ref' }
                Mock Invoke-AvmTerraformUpgradeGit { [pscustomobject]@{ ExitCode = 0; StdOut = "true`n"; StdErr = '' } } -ParameterFilter { $Argument[0] -ceq 'rev-parse' }
                Mock Invoke-AvmTerraformUpgradeGit { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = '' } } -ParameterFilter { $Argument[0] -ceq 'fetch' }
                Resolve-AvmBicepUpgradeBaseline -RepositoryRoot 'repo' -ModulePath 'avm/res/x/y' -GitPath 'git' -Requested '0.2.0'
            }
        } | Should -Throw "*Baseline release 'avm/res/x/y/0.2.0' does not exist locally or on origin*"
        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmTerraformUpgradeGit -Exactly 1 -ParameterFilter {
                $Network -and $Argument -ccontains '--depth=1' -and $Argument -ccontains '+refs/tags/avm/res/x/y/0.2.0:refs/tags/avm/res/x/y/0.2.0'
            }
        }
    }
}

Describe 'Get-AvmBicepUpgradeFailure' {
    It 'reports the specific error codes that nested deployments return' {
        $statePath = Join-Path $TestDrive 'state.json'
        Set-Content -LiteralPath $statePath -Value '{}'
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ StatePath = $statePath } {
            param($StatePath)
            Mock Read-AvmBicepCleanupState { @{ deployments = @(@{ id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Resources/deployments/avm-e2e-x-t1' }) } }
            Mock Invoke-AvmArmRequest {
                [pscustomobject]@{ Status = 'ok'; Error = $null; Body = @{ properties = @{ error = @{
                                code    = 'DeploymentFailed'; message = 'At least one resource deployment operation failed.'
                                details = @(@{ code = 'ResourceDeploymentFailure'; message = '{"status":"Failed","error":{"code":"RoleAssignmentExists","message":"The role assignment already exists."}}' })
                            }
                        }
                    }
                }
            }
            Get-AvmBicepUpgradeFailure -StatePath $StatePath -Cli ([pscustomobject]@{}) -Policy (Get-AvmBicepUpgradePolicy)
        }
        $result | Should -BeExactly 'RoleAssignmentExists: The role assignment already exists.'
    }

    It 'follows failed nested deployments to the operation that failed' {
        $statePath = Join-Path $TestDrive 'nested-state.json'
        Set-Content -LiteralPath $statePath -Value '{}'
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ StatePath = $statePath } {
            param($StatePath)
            $rootDeploymentId = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Resources/deployments/avm-e2e-x-t1'
            $nestedDeploymentId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.Resources/deployments/test-init'
            Mock Read-AvmBicepCleanupState { @{ deployments = @(@{ id = $rootDeploymentId }) } }
            Mock Invoke-AvmArmRequest {
                $body = switch -Wildcard ($Url) {
                    "*$rootDeploymentId/operations?*" {
                        @{ value = @(@{ properties = @{ provisioningState = 'Failed'; targetResource = @{ id = $nestedDeploymentId; resourceType = 'Microsoft.Resources/deployments' }
                                        statusMessage = @{ error = @{ code = 'ResourceDeploymentFailure'; message = 'The resource write operation failed.' } } }
                                }) }
                    }
                    "*$nestedDeploymentId/operations?*" {
                        @{ value = @(
                                @{ properties = @{ provisioningState = 'Succeeded'; statusMessage = @{ error = @{ code = 'Ignored'; message = 'Not a failure.' } } } }
                                @{ properties = @{ provisioningState = 'Failed'; targetResource = @{ id = "$nestedDeploymentId/fic"; resourceType = 'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials' }
                                        statusMessage = '{"status":"Failed","error":{"code":"RequestDisallowedByPolicy","message":"Resource ''fic'' was disallowed by policy."}}' }
                                }) }
                    }
                    default { @{ properties = @{ error = @{ code = 'DeploymentFailed'; message = 'At least one resource deployment operation failed.' } } } }
                }
                [pscustomobject]@{ Status = 'ok'; Error = $null; Body = $body }
            }
            Get-AvmBicepUpgradeFailure -StatePath $StatePath -Cli ([pscustomobject]@{}) -Policy (Get-AvmBicepUpgradePolicy)
        }
        $result | Should -BeExactly "RequestDisallowedByPolicy: Resource 'fic' was disallowed by policy."
    }

    It 'falls back to the e2e issues when nothing was submitted' {
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ StatePath = (Join-Path $TestDrive 'missing.json') } {
            param($StatePath)
            Get-AvmBicepUpgradeFailure -StatePath $StatePath -Issues @([pscustomobject]@{ Message = 'Validation failed.' }) -Cli ([pscustomobject]@{}) -Policy (Get-AvmBicepUpgradePolicy)
        }
        $result | Should -BeExactly 'Validation failed.'
    }
}

Describe 'Get-AvmBicepUpgradeEnvironment' {
    It 'reads the resource overrides and rejects an override without a reason' {
        $directory = Join-Path $TestDrive 'environment'
        $null = New-Item -ItemType Directory -Path $directory
        $file = Join-Path $directory 'bicep-environment.json'
        Set-Content -LiteralPath $file -Value '{ "resourceOverrides": [ { "type": "Microsoft.EventHub/namespaces", "properties": { "disableLocalAuth": true }, "reason": "policy" } ] }'
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ Directory = $directory } {
            param($Directory)
            Get-AvmBicepUpgradeEnvironment -Path $Directory -Policy (Get-AvmBicepUpgradePolicy)
        }
        $result.Path | Should -BeExactly $file
        $result.ResourceOverrides[0]['properties']['disableLocalAuth'] | Should -BeTrue
        Set-Content -LiteralPath $file -Value '{ "resourceOverrides": [ { "type": "Microsoft.EventHub/namespaces", "properties": { "disableLocalAuth": true } } ] }'
        {
            InModuleScope 'Avm.Authoring' -Parameters @{ Directory = $directory } {
                param($Directory)
                Get-AvmBicepUpgradeEnvironment -Path $Directory -Policy (Get-AvmBicepUpgradePolicy)
            }
        } | Should -Throw '*Invalid upgrade test environment*'
    }

    It 'adapts nothing when the environment directory has no Bicep file' {
        InModuleScope 'Avm.Authoring' -Parameters @{ Directory = $TestDrive } {
            param($Directory)
            Mock Write-AvmLog {}
            Get-AvmBicepUpgradeEnvironment -Path $Directory -Policy (Get-AvmBicepUpgradePolicy) | Should -BeNullOrEmpty
        }
    }
}

Describe 'Invoke-AvmBicepUpgradeCase' {
    BeforeEach {
        $script:workspace = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        foreach ($side in 'release', 'upgrade') {
            $testDirectory = Join-Path $script:workspace $side 'avm' 'res' 'x' 'y' 'tests' 'e2e' 'max'
            $null = New-Item -ItemType Directory -Path $testDirectory -Force
            Set-Content -LiteralPath (Join-Path $testDirectory 'main.test.bicep') -Value "targetScope = 'subscription'"
        }
    }

    It '<Case>' -ForEach @(
        @{
            Case = 'fails without deploying when the release test does not compile against the module'
            Compiles = $false; ReleaseOutcome = 'pass'; UpgradeOutcome = 'pass'
            Status = 'fail'; Rules = @('upgrade-compile-failed'); Deploys = 0; Completes = @()
        }
        @{
            Case = 'is inconclusive and cleans up the release when the release does not deploy'
            Compiles = $true; ReleaseOutcome = 'fail'; UpgradeOutcome = 'pass'
            Status = 'inconclusive'; Rules = @('baseline-deploy-failed'); Deploys = 1; Completes = @('release-state.json')
        }
        @{
            Case = 'fails and cleans up release and upgrade together when the upgrade does not deploy'
            Compiles = $true; ReleaseOutcome = 'pass'; UpgradeOutcome = 'fail'
            Status = 'fail'; Rules = @('upgrade-deploy-failed'); Deploys = 2; Completes = @('upgrade-state.json')
        }
        @{
            Case = 'fails on a created resource and asks for review of one no longer deployed'
            Compiles = $true; ReleaseOutcome = 'pass'; UpgradeOutcome = 'pass'
            Status = 'fail'; Rules = @('azure-resource-created', 'azure-resource-not-redeployed'); Deploys = 2; Completes = @('upgrade-state.json')
        }
    ) {
        $case = InModuleScope 'Avm.Authoring' -Parameters @{ Workspace = $script:workspace; Compiles = $Compiles; ReleaseOutcome = $ReleaseOutcome; UpgradeOutcome = $UpgradeOutcome } {
            param($Workspace, $Compiles, $ReleaseOutcome, $UpgradeOutcome)
            $rg = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg'
            Mock Resolve-AvmTool { [pscustomobject]@{ Path = 'bicep' } }
            Mock Get-AvmBicepTestRepositoryRoot { Join-Path $Workspace 'upgrade' }
            Mock Invoke-AvmProcess {
                if ($Compiles) { [pscustomobject]@{ ExitCode = 0; StdOut = '{}'; StdErr = '' } }
                else { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = "$Workspace\upgrade\avm\res\x\y\tests\e2e\max\main.test.bicep(3,5) : Error BCP036: The property `"quota`" expected a value of type `"string`".`n" } }
            }
            Mock Invoke-AvmBicepTestE2e {
                Set-Content -LiteralPath $CleanupStatePath -Value '{}'
                [pscustomobject]@{ Status = $(if ($CleanupStatePath -like '*release-state.json') { $ReleaseOutcome } else { $UpgradeOutcome }); Issues = @() }
            } -ParameterFilter { $Phase -ceq 'Deploy' }
            Mock Invoke-AvmBicepTestE2e { [pscustomobject]@{ Status = 'pass'; Issues = @(); AssertionResults = @() } } -ParameterFilter { $Phase -ceq 'Complete' }
            Mock Get-AvmBicepUpgradeFailure { 'RoleAssignmentExists: The role assignment already exists.' }
            Mock Get-AvmBicepUpgradeResourceId {
                $suffix = if ($StatePath -like '*release-state.json') { 'old' } else { 'new' }
                [pscustomobject]@{ ResourceIds = [string[]]@($rg, "$rg/providers/Microsoft.Authorization/locks/$suffix"); Issues = @() }
            }
            Mock Get-AvmArmSnapshot {
                $snapshot = [ordered]@{}
                foreach ($resourceId in $Id) {
                    $snapshot[$resourceId.ToLowerInvariant()] = [pscustomobject]@{ Id = $resourceId; Type = 'x'; ApiVersion = '1'; Status = 'ok'; Body = @{ name = 'same' }; Error = $null }
                }
                $snapshot
            }
            Mock Add-AvmBicepUpgradeCleanupResource {}
            Mock Read-AvmBicepCleanupState { @{ status = 'Complete' } }
            $context = { param($Side) [pscustomobject]@{ Root = (Join-Path $Workspace $Side 'avm' 'res' 'x' 'y'); Ecosystem = 'bicep' } }
            Invoke-AvmBicepUpgradeCase -Name 'max' -ReleaseContext (& $context 'release') -CandidateContext (& $context 'upgrade') `
                -Tag 'avm/res/x/y/0.1.0' -Candidate 'abc1234' -Workspace $Workspace -Location 'westus2' `
                -SubscriptionId ([guid]::Empty) -TenantId ([guid]::NewGuid()) -Cli ([pscustomobject]@{}) -Policy (Get-AvmBicepUpgradePolicy) `
                -Configuration (Get-AvmUpgradeTestConfiguration -Root $Workspace) -Environment $null
        }
        $case.Status | Should -BeExactly $Status
        @($case.Findings | Where-Object Severity -NE 'info' | ForEach-Object Rule) | Should -Be $Rules
        $case.Cleaned | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:workspace 'max' 'upgrade-report.md') | Should -BeTrue
        InModuleScope 'Avm.Authoring' -Parameters @{ Deploys = $Deploys; Completes = $Completes } {
            param($Deploys, $Completes)
            Should -Invoke Invoke-AvmBicepTestE2e -Exactly $Deploys -ParameterFilter { $Phase -ceq 'Deploy' -and $RunId -cmatch '^[0-9a-f]{32}$' -and $DeploymentRetryLimit -eq 1 }
            Should -Invoke Invoke-AvmBicepTestE2e -Exactly $Completes.Count -ParameterFilter { $Phase -ceq 'Complete' }
            foreach ($state in $Completes) {
                Should -Invoke Invoke-AvmBicepTestE2e -Exactly 1 -ParameterFilter { $Phase -ceq 'Complete' -and $CleanupStatePath -like "*$state" }
            }
        }
        if ($Deploys -eq 2) {
            Test-Path -LiteralPath (Join-Path $script:workspace 'max' 'release-state.json') | Should -BeFalse
            InModuleScope 'Avm.Authoring' {
                Should -Invoke Add-AvmBicepUpgradeCleanupResource -Exactly 1 -ParameterFilter { $ResourceId -like '*/locks/old' }
            }
        }
    }

    It 'ignores the property changes the policy lists for a resource type and reports the rest' {
        $case = InModuleScope 'Avm.Authoring' -Parameters @{ Workspace = $script:workspace } {
            param($Workspace)
            $workflow = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.Logic/workflows/wf'
            Mock Resolve-AvmTool { [pscustomobject]@{ Path = 'bicep' } }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = '{}'; StdErr = '' } }
            Mock Invoke-AvmBicepTestE2e { Set-Content -LiteralPath $CleanupStatePath -Value '{}'; [pscustomobject]@{ Status = 'pass'; Issues = @() } } -ParameterFilter { $Phase -ceq 'Deploy' }
            Mock Invoke-AvmBicepTestE2e { [pscustomobject]@{ Status = 'pass'; Issues = @(); AssertionResults = @() } } -ParameterFilter { $Phase -ceq 'Complete' }
            Mock Get-AvmBicepUpgradeResourceId { [pscustomobject]@{ ResourceIds = [string[]]@($workflow); Issues = @() } }
            $script:snapshotReads = 0
            Mock Get-AvmArmSnapshot {
                $script:snapshotReads++
                $upgraded = $script:snapshotReads -ge 3
                $body = @{ properties = @{ version = $(if ($upgraded) { '2' } else { '1' }); state = $(if ($upgraded) { 'Disabled' } else { 'Enabled' }) } }
                [ordered]@{ ($workflow.ToLowerInvariant()) = [pscustomobject]@{ Id = $workflow; Type = 'Microsoft.Logic/workflows'; ApiVersion = '1'; Status = 'ok'; Body = $body; Error = $null } }
            }
            Mock Add-AvmBicepUpgradeCleanupResource {}
            Mock Read-AvmBicepCleanupState { @{ status = 'Complete' } }
            $context = { param($Side) [pscustomobject]@{ Root = (Join-Path $Workspace $Side 'avm' 'res' 'x' 'y'); Ecosystem = 'bicep' } }
            Invoke-AvmBicepUpgradeCase -Name 'max' -ReleaseContext (& $context 'release') -CandidateContext (& $context 'upgrade') `
                -Tag 'avm/res/x/y/0.1.0' -Candidate 'abc1234' -Workspace $Workspace -Location 'westus2' `
                -SubscriptionId ([guid]::Empty) -TenantId ([guid]::NewGuid()) -Cli ([pscustomobject]@{}) -Policy (Get-AvmBicepUpgradePolicy) `
                -Configuration (Get-AvmUpgradeTestConfiguration -Root $Workspace) -Environment $null
        }
        $case.Status | Should -BeExactly 'pass'
        $changes = @($case.Findings | Where-Object Rule -EQ 'azure-property-changed')
        $changes.Count | Should -Be 1
        $changes[0].Message | Should -BeLike '*properties.state*'
    }

    It 'names created and no longer deployed resources in its findings' {
        $case = InModuleScope 'Avm.Authoring' -Parameters @{ Workspace = $script:workspace } {
            param($Workspace)
            $rg = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg'
            Mock Resolve-AvmTool { [pscustomobject]@{ Path = 'bicep' } }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = '{}'; StdErr = '' } }
            Mock Invoke-AvmBicepTestE2e { Set-Content -LiteralPath $CleanupStatePath -Value '{}'; [pscustomobject]@{ Status = 'pass'; Issues = @() } } -ParameterFilter { $Phase -ceq 'Deploy' }
            Mock Invoke-AvmBicepTestE2e { [pscustomobject]@{ Status = 'pass'; Issues = @(); AssertionResults = @() } } -ParameterFilter { $Phase -ceq 'Complete' }
            Mock Get-AvmBicepUpgradeResourceId {
                $suffix = if ($StatePath -like '*release-state.json') { 'old' } else { 'new' }
                [pscustomobject]@{ ResourceIds = [string[]]@("$rg/providers/Microsoft.Authorization/locks/$suffix"); Issues = @() }
            }
            Mock Get-AvmArmSnapshot {
                $snapshot = [ordered]@{}
                foreach ($resourceId in $Id) { $snapshot[$resourceId.ToLowerInvariant()] = [pscustomobject]@{ Id = $resourceId; Type = 'x'; ApiVersion = '1'; Status = 'ok'; Body = @{}; Error = $null } }
                $snapshot
            }
            Mock Add-AvmBicepUpgradeCleanupResource {}
            Mock Read-AvmBicepCleanupState { @{ status = 'Complete' } }
            $context = { param($Side) [pscustomobject]@{ Root = (Join-Path $Workspace $Side 'avm' 'res' 'x' 'y'); Ecosystem = 'bicep' } }
            Invoke-AvmBicepUpgradeCase -Name 'max' -ReleaseContext (& $context 'release') -CandidateContext (& $context 'upgrade') `
                -Tag 'avm/res/x/y/0.1.0' -Candidate 'abc1234' -Workspace $Workspace -Location 'westus2' `
                -SubscriptionId ([guid]::Empty) -TenantId ([guid]::NewGuid()) -Cli ([pscustomobject]@{}) -Policy (Get-AvmBicepUpgradePolicy) `
                -Configuration (Get-AvmUpgradeTestConfiguration -Root $Workspace) -Environment $null
        }
        ($case.Findings | Where-Object Rule -EQ 'azure-resource-created').ResourceId | Should -BeLike '*/locks/new'
        ($case.Findings | Where-Object Rule -EQ 'azure-resource-not-redeployed').ResourceId | Should -BeLike '*/locks/old'
        ($case.Findings | Where-Object Rule -EQ 'azure-resource-not-redeployed').Severity | Should -BeExactly 'review'
    }

    It 'keeps the release state when its resources could not all be listed and only deletes its leftovers after the upgrade completes' {
        $case = InModuleScope 'Avm.Authoring' -Parameters @{ Workspace = $script:workspace } {
            param($Workspace)
            Mock Resolve-AvmTool { [pscustomobject]@{ Path = 'bicep' } }
            Mock Invoke-AvmProcess { [pscustomobject]@{ ExitCode = 0; StdOut = '{}'; StdErr = '' } }
            Mock Invoke-AvmBicepTestE2e { Set-Content -LiteralPath $CleanupStatePath -Value '{}'; [pscustomobject]@{ Status = 'pass'; Issues = @() } } -ParameterFilter { $Phase -ceq 'Deploy' }
            Mock Invoke-AvmBicepTestE2e { [pscustomobject]@{ Status = 'pass'; Issues = @(); AssertionResults = @() } } -ParameterFilter { $Phase -ceq 'Complete' }
            Mock Get-AvmBicepUpgradeResourceId {
                $issues = if ($StatePath -like '*release-state.json') { @([pscustomobject]@{ Message = 'Nested deployment history is missing.' }) } else { @() }
                [pscustomobject]@{ ResourceIds = [string[]]@('/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg'); Issues = $issues }
            }
            Mock Get-AvmArmSnapshot {
                $snapshot = [ordered]@{}
                foreach ($resourceId in $Id) { $snapshot[$resourceId.ToLowerInvariant()] = [pscustomobject]@{ Id = $resourceId; Type = 'x'; ApiVersion = '1'; Status = 'ok'; Body = @{}; Error = $null } }
                $snapshot
            }
            Mock Add-AvmBicepUpgradeCleanupResource {}
            Mock Invoke-AvmBicepAzureContext { & $ScriptBlock }
            Mock Invoke-AvmBicepCleanup { [pscustomobject]@{ Cleaned = $true; Issues = @() } }
            Mock Read-AvmBicepCleanupState { @{ status = 'Complete' } }
            $context = { param($Side) [pscustomobject]@{ Root = (Join-Path $Workspace $Side 'avm' 'res' 'x' 'y'); Ecosystem = 'bicep' } }
            Invoke-AvmBicepUpgradeCase -Name 'max' -ReleaseContext (& $context 'release') -CandidateContext (& $context 'upgrade') `
                -Tag 'avm/res/x/y/0.1.0' -Candidate 'abc1234' -Workspace $Workspace -Location 'westus2' `
                -SubscriptionId ([guid]::Empty) -TenantId ([guid]::NewGuid()) -Cli ([pscustomobject]@{}) -Policy (Get-AvmBicepUpgradePolicy) `
                -Configuration (Get-AvmUpgradeTestConfiguration -Root $Workspace) -Environment $null
        }
        $case.Status | Should -BeExactly 'inconclusive'
        $case.Cleaned | Should -BeTrue
        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmBicepTestE2e -Exactly 1 -ParameterFilter { $Phase -ceq 'Complete' -and $CleanupStatePath -like '*upgrade-state.json' }
            Should -Invoke Invoke-AvmBicepTestE2e -Exactly 0 -ParameterFilter { $Phase -ceq 'Complete' -and $CleanupStatePath -like '*release-state.json' }
            Should -Invoke Invoke-AvmBicepCleanup -Exactly 1 -ParameterFilter { $StatePath -like '*release-state.json' }
        }
    }
}

Describe 'Export-AvmBicepUpgradeRelease and Copy-AvmBicepUpgradeCandidate' {
    It 'exports the module and shared assets at the release with the current root files, then swaps in the working tree module' {
        $repo = Join-Path $TestDrive 'repo'
        $module = Join-Path $repo 'avm' 'res' 'x' 'y'
        $null = New-Item -ItemType Directory -Path (Join-Path $module 'tests' 'e2e' 'max') -Force
        $null = New-Item -ItemType Directory -Path (Join-Path $repo 'utilities' 'e2e-template-assets') -Force
        Set-Content -LiteralPath (Join-Path $repo 'bicepconfig.json') -Value '{}'
        Set-Content -LiteralPath (Join-Path $module 'main.bicep') -Value "param release string = 'v1'"
        Set-Content -LiteralPath (Join-Path $module 'tests' 'e2e' 'max' 'main.test.bicep') -Value '// release test'
        Set-Content -LiteralPath (Join-Path $repo 'utilities' 'e2e-template-assets' 'shared.bicep') -Value '// shared'
        Set-Content -LiteralPath (Join-Path $repo 'avm' 'res' 'other.bicep') -Value '// another module'
        & git -C $repo init -q
        & git -C $repo add -A
        & git -C $repo -c user.name=avm -c user.email=avm@example.com commit -q -m release
        & git -C $repo tag 'avm/res/x/y/0.1.0'
        Set-Content -LiteralPath (Join-Path $module 'main.bicep') -Value "param release string = 'v2'"
        Set-Content -LiteralPath (Join-Path $module 'tests' 'e2e' 'max' 'main.test.bicep') -Value '// changed test'
        Set-Content -LiteralPath (Join-Path $module 'new.bicep') -Value '// new file'
        Set-Content -LiteralPath (Join-Path $repo '.reserved-test-subscriptions.json') -Value '{}'
        $release = Join-Path $TestDrive 'ws' 'release'
        $upgrade = Join-Path $TestDrive 'ws' 'upgrade'
        InModuleScope 'Avm.Authoring' -Parameters @{ Repo = $repo; Release = $release; Upgrade = $upgrade; Module = $module } {
            param($Repo, $Release, $Upgrade, $Module)
            $gitPath = (Get-Command -Name git -CommandType Application | Select-Object -First 1).Source
            Export-AvmBicepUpgradeRelease -RepositoryRoot $Repo -ModulePath 'avm/res/x/y' -Tag 'avm/res/x/y/0.1.0' -Destination $Release `
                -GitPath $gitPath -SharedPath @('utilities/e2e-template-assets', 'avm/utilities/e2e-template-assets')
            Copy-AvmBicepUpgradeCandidate -ReleaseRoot $Release -ModulePath 'avm/res/x/y' -ModuleRoot $Module -Destination $Upgrade
            Get-AvmBicepUpgradeCandidateLabel -RepositoryRoot $Repo -ModulePath 'avm/res/x/y' -GitPath $gitPath | Should -BeLike '* + local changes'
        }
        Get-Content -LiteralPath (Join-Path $release 'avm' 'res' 'x' 'y' 'main.bicep') | Should -BeExactly "param release string = 'v1'"
        Get-Content -LiteralPath (Join-Path $release 'avm' 'res' 'x' 'y' 'tests' 'e2e' 'max' 'main.test.bicep') | Should -BeExactly '// release test'
        Test-Path -LiteralPath (Join-Path $release 'utilities' 'e2e-template-assets' 'shared.bicep') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $release '.reserved-test-subscriptions.json') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $release 'avm' 'res' 'other.bicep') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $release '.git') | Should -BeFalse
        Get-Content -LiteralPath (Join-Path $upgrade 'avm' 'res' 'x' 'y' 'main.bicep') | Should -BeExactly "param release string = 'v2'"
        Test-Path -LiteralPath (Join-Path $upgrade 'avm' 'res' 'x' 'y' 'new.bicep') | Should -BeTrue
        Get-Content -LiteralPath (Join-Path $upgrade 'avm' 'res' 'x' 'y' 'tests' 'e2e' 'max' 'main.test.bicep') | Should -BeExactly '// release test'
    }
}

Describe 'Invoke-AvmBicepTestUpgrade' {
    BeforeAll {
        $script:defaults = [pscustomobject]@{
            Path = $null; Skip = $null; Baseline = $null; Examples = [string[]]@(); ExcludeExamples = [string[]]@()
            InjectLock = $true; InjectRoleAssignments = $true; Day2 = $true; Allow = @(); Ignore = @(); Require = @()
        }
    }

    It 'skips <Case>' -ForEach @(
        @{ Case = 'when the module configuration says so'; TestSkip = 'Retired.'; TestRoot = 'repo'; TestBaseline = 'avm/res/x/y/0.1.0'; Message = '*Retired.*' }
        @{ Case = 'a module outside the registry layout'; TestSkip = $null; TestRoot = 'module'; TestBaseline = 'avm/res/x/y/0.1.0'; Message = '*registry layout*' }
        @{ Case = 'a module without a release'; TestSkip = $null; TestRoot = 'repo'; TestBaseline = $null; Message = '*no release*' }
    ) {
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ TestSkip = $TestSkip; TestRoot = $TestRoot; TestBaseline = $TestBaseline; Defaults = $script:defaults } {
            param($TestSkip, $TestRoot, $TestBaseline, $Defaults)
            $testConfiguration = $Defaults.PSObject.Copy()
            $testConfiguration.Skip = $TestSkip
            Mock Write-AvmLog {}
            Mock Get-AvmUpgradeTestConfiguration { $testConfiguration }
            Mock Get-AvmBicepTestRepositoryRoot { $TestRoot }
            Mock Resolve-AvmBicepUpgradeBaseline { $TestBaseline }
            Mock Export-AvmBicepUpgradeRelease { throw 'Nothing may be exported.' }
            $context = [pscustomobject]@{ Root = $(if ($TestRoot -ceq 'module') { 'module' } else { Join-Path 'repo' 'avm' 'res' 'x' 'y' }); Ecosystem = 'bicep' }
            [pscustomobject]@{
                List   = Invoke-AvmBicepTestUpgrade -Context $context -List
                Result = Invoke-AvmBicepTestUpgrade -Context $context -Confirm:$false
            }
        }
        $result.List | Should -BeExactly '[]'
        $result.Result.Status | Should -BeExactly 'skipped'
        $result.Result.Issues[0].Message | Should -BeLike $Message
    }

    It 'refuses a workspace that still holds resources from an earlier run' {
        $workspace = Join-Path $TestDrive 'leftover'
        $null = New-Item -ItemType Directory -Path (Join-Path $workspace 'max') -Force
        Set-Content -LiteralPath (Join-Path $workspace 'max' 'case-state.json') -Value '{ "Case": "max", "Cleaned": false }'
        {
            InModuleScope 'Avm.Authoring' -Parameters @{ Workspace = $workspace; Defaults = $script:defaults } {
                param($Workspace, $Defaults)
                Mock Get-AvmUpgradeTestConfiguration { $Defaults }
                Mock Get-AvmBicepTestRepositoryRoot { 'repo' }
                Mock Resolve-AvmBicepUpgradeBaseline { 'avm/res/x/y/0.1.0' }
                Invoke-AvmBicepTestUpgrade -Context ([pscustomobject]@{ Root = (Join-Path 'repo' 'avm' 'res' 'x' 'y'); Ecosystem = 'bicep' }) -WorkspacePath $Workspace -Confirm:$false
            }
        } | Should -Throw "*holds state for tests/e2e/max*--cleanup*"
    }

    It 'lists the selected test, then runs it and reports failures, reviews and leftovers as issues' {
        $workspace = Join-Path $TestDrive 'run'
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ Workspace = $workspace; Defaults = $script:defaults } {
            param($Workspace, $Defaults)
            Mock Write-AvmLog {}
            Mock Get-AvmUpgradeTestConfiguration { $Defaults }
            Mock Get-AvmBicepTestRepositoryRoot { 'repo' }
            Mock Resolve-AvmBicepUpgradeBaseline { 'avm/res/x/y/0.1.0' }
            Mock Export-AvmBicepUpgradeRelease {}
            Mock Copy-AvmBicepUpgradeCandidate {}
            Mock Get-AvmModuleContextInternal { [pscustomobject]@{ Root = $Path; Ecosystem = 'bicep' } }
            Mock Get-AvmBicepTestCase {
                [pscustomobject]@{ RelativeDirectory = 'tests/e2e/defaults'; Ignored = $false }
                [pscustomobject]@{ RelativeDirectory = 'tests/e2e/max'; Ignored = $false }
                [pscustomobject]@{ RelativeDirectory = 'tests/e2e/old'; Ignored = $true }
            }
            Mock Get-AvmBicepUpgradeEnvironment { $null }
            Mock Assert-AvmBicepAzureDependency {}
            Mock Get-AvmBicepUpgradeAzureTarget { [pscustomobject]@{ SubscriptionId = [guid]::NewGuid(); TenantId = [guid]::NewGuid() } }
            Mock Get-AvmBicepResourceLocation { [pscustomobject]@{ Location = 'West US 2' } }
            Mock Resolve-AvmAzureCli { [pscustomobject]@{ Path = 'az' } }
            Mock Get-AvmBicepUpgradeCandidateLabel { 'abc1234' }
            Mock Invoke-AvmBicepUpgradeCase {
                [pscustomobject]@{
                    Example    = $Name
                    Cleaned    = $false
                    ReportPath = 'upgrade-report.md'
                    Findings   = @(
                        (New-AvmUpgradeFinding -Rule 'azure-resource-created' -Severity 'fail' -Message 'Created.' -ResourceId '/subscriptions/s/resourceGroups/rg')
                        (New-AvmUpgradeFinding -Rule 'azure-property-changed' -Severity 'review' -Message 'Changed.')
                        (New-AvmUpgradeFinding -Rule 'azure-resource-deleted' -Severity 'info' -Message 'Allowed.')
                    )
                }
            }
            $context = [pscustomobject]@{ Root = (Join-Path 'repo' 'avm' 'res' 'x' 'y'); Ecosystem = 'bicep' }
            [pscustomobject]@{
                List   = Invoke-AvmBicepTestUpgrade -Context $context -List -WorkspacePath $Workspace
                Result = Invoke-AvmBicepTestUpgrade -Context $context -WorkspacePath $Workspace -Confirm:$false
            }
        }
        $result.List | Should -BeExactly '["max"]'
        $result.Result.Status | Should -BeExactly 'fail'
        $result.Result.Baseline | Should -BeExactly 'avm/res/x/y/0.1.0'
        @($result.Result.Issues | ForEach-Object Severity) | Should -Be @('error', 'warning', 'warning')
        $result.Result.Issues[0].Message | Should -BeExactly '[azure-resource-created] /subscriptions/s/resourceGroups/rg: Created.'
        $result.Result.Issues[2].Message | Should -BeLike '*avm test upgrade --cleanup*'
        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmBicepUpgradeCase -Exactly 1 -ParameterFilter { $Name -ceq 'max' -and $Location -ceq 'westus2' -and $Candidate -ceq 'abc1234' }
        }
    }
}

Describe 'Invoke-AvmBicepUpgradeCleanup' {
    It 'resumes cleanup of the states an interrupted case tracks and fails while resources may remain' {
        $workspace = Join-Path $TestDrive 'interrupted'
        foreach ($case in 'max', 'defaults', 'done') { $null = New-Item -ItemType Directory -Path (Join-Path $workspace $case) -Force }
        $kept = Join-Path $workspace 'max' 'upgrade-state.json'
        $failing = Join-Path $workspace 'defaults' 'release-state.json'
        Set-Content -LiteralPath $kept -Value '{}'
        Set-Content -LiteralPath $failing -Value '{}'
        $ids = '"SubscriptionId": "00000000-0000-0000-0000-000000000001", "TenantId": "00000000-0000-0000-0000-000000000002"'
        Set-Content -LiteralPath (Join-Path $workspace 'max' 'case-state.json') -Value ('{{ "Case": "max", {0}, "StatePaths": [{1}, {2}], "Cleaned": false }}' -f $ids, (ConvertTo-Json $kept), (ConvertTo-Json (Join-Path $workspace 'max' 'gone.json')))
        Set-Content -LiteralPath (Join-Path $workspace 'defaults' 'case-state.json') -Value ('{{ "Case": "defaults", {0}, "StatePaths": [{1}], "Cleaned": false }}' -f $ids, (ConvertTo-Json $failing))
        Set-Content -LiteralPath (Join-Path $workspace 'done' 'case-state.json') -Value ('{{ "Case": "done", {0}, "StatePaths": [], "Cleaned": true }}' -f $ids)
        $result = InModuleScope 'Avm.Authoring' -Parameters @{ Workspace = $workspace } {
            param($Workspace)
            Mock Assert-AvmBicepAzureDependency {}
            Mock Get-Command { [pscustomobject]@{ Source = 'az' } } -ParameterFilter { $Name -ceq 'az' }
            Mock Invoke-AvmBicepAzureContext { & $ScriptBlock }
            Mock Assert-AvmBicepAzureIdentity {}
            Mock Invoke-AvmBicepCleanup {
                if ($StatePath -like '*release-state.json') { [pscustomobject]@{ Cleaned = $false; Issues = @([pscustomobject]@{ Message = 'A lock blocks deletion.' }) } }
                else { [pscustomobject]@{ Cleaned = $true; Issues = @() } }
            }
            Invoke-AvmBicepUpgradeCleanup -Workspace $Workspace -StartTime ([datetime]::UtcNow)
        }
        $result.Status | Should -BeExactly 'fail'
        $result.FilesProcessed | Should -Be 2
        $result.Issues.Message | Should -Be @('A lock blocks deletion.')
        (Get-Content -Raw -LiteralPath (Join-Path $workspace 'max' 'case-state.json') | ConvertFrom-Json).Cleaned | Should -BeTrue
        (Get-Content -Raw -LiteralPath (Join-Path $workspace 'defaults' 'case-state.json') | ConvertFrom-Json).Cleaned | Should -BeFalse
        InModuleScope 'Avm.Authoring' {
            Should -Invoke Invoke-AvmBicepCleanup -Exactly 2
        }
    }
}

Describe 'Get-AvmBicepUpgradeResourceId' {
    It 'lists the resources of the recorded deployments and nothing when none was recorded' {
        $result = InModuleScope 'Avm.Authoring' {
            $script:deployments = @(@{ id = '/subscriptions/s/providers/Microsoft.Resources/deployments/d' })
            Mock Read-AvmBicepCleanupState { @{ deployments = $script:deployments } }
            Mock Invoke-AvmBicepAzureContext { & $ScriptBlock }
            Mock Get-AvmBicepDeploymentCleanupTarget { [pscustomobject]@{ ResourceIds = [string[]]@('/b', '/a', '/b'); Issues = @() } }
            $listed = Get-AvmBicepUpgradeResourceId -StatePath 'state.json' -SubscriptionId ([guid]::NewGuid()) -TenantId ([guid]::NewGuid())
            $script:deployments = @()
            [pscustomobject]@{ Listed = $listed; Empty = Get-AvmBicepUpgradeResourceId -StatePath 'state.json' -SubscriptionId ([guid]::NewGuid()) -TenantId ([guid]::NewGuid()) }
        }
        $result.Listed.ResourceIds | Should -Be @('/a', '/b')
        $result.Empty.ResourceIds.Count | Should -Be 0
        InModuleScope 'Avm.Authoring' {
            Should -Invoke Get-AvmBicepDeploymentCleanupTarget -Exactly 1 -ParameterFilter { -not $RequireCompleteRemoval -and $DeploymentIds -ccontains '/subscriptions/s/providers/Microsoft.Resources/deployments/d' }
        }
    }
}
