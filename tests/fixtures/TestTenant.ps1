function New-AvmTestBamiSettings {
    $subscriptions = foreach ($number in 1..28) {
        @{ name = "test-$number"; id = '00000000-0000-4000-8000-{0:000000000000}' -f $number }
    }
    return @{
        TEST_BAMI_TENANT_ID = '10000000-0000-4000-8000-000000000001'
        TEST_BAMI_CONTROLLER_CLIENT_ID = '10000000-0000-4000-8000-000000000002'
        TEST_BAMI_ADMIN_SUBSCRIPTION_ID = '10000000-0000-4000-8000-000000000003'
        TEST_BAMI_SUBSCRIPTION_IDS = $subscriptions
        TEST_BAMI_MANAGEMENT_GROUP_ID = 'mg-bami-test'
        TEST_BAMI_IDENTITY_RESOURCE_GROUP_NAME = 'rg-bami-test'
        TEST_BAMI_BICEP_CLIENT_ID = '10000000-0000-4000-8000-000000000004'
        TEST_BAMI_PERSISTENT_SUBSCRIPTION_ID = '10000000-0000-4000-8000-000000000005'
    }
}

function ConvertFrom-AvmTestTerraformPlan {
    param(
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Plan,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $GroupContracts,
        [string] $AddressPrefix = ''
    )

    if ($Plan['resource_changes'] -isnot [System.Collections.IList] -or $GroupContracts.Count -eq 0) {
        throw [System.IO.InvalidDataException]::new('An actual mocked Terraform plan and its observed group contracts are required.')
    }
    $changes = @(foreach ($source in $Plan['resource_changes']) {
        $change = @{}
        foreach ($key in $source.Keys) { $change[$key] = $source[$key] }
        $change['address'] = "$AddressPrefix$($source['address'])"
        if ($source.Contains('previous_address')) {
            $change['previous_address'] = "$AddressPrefix$($source['previous_address'])"
        }
        $change
    })
    $resources = @(foreach ($change in $changes) {
        if ($null -ne $change['change']['after']) {
            @{
                address = $change['address']; mode = $change['mode']; type = $change['type']
                provider_name = $change['provider_name']; values = $change['change']['after']
            }
        }
    })
    $dataResources = @(foreach ($address in $GroupContracts.Keys) {
        $evidence = $GroupContracts[$address]
        if ($evidence -isnot [System.Collections.IDictionary] -or $evidence['groups'] -isnot [System.Collections.IDictionary]) {
            throw [System.IO.InvalidDataException]::new('The actual mocked plan must expose observed provider and group evidence.')
        }
        @{ address = "$address.data.azapi_client_config.current"; mode = 'data'; type = 'azapi_client_config'; values = $evidence['azure_context'] }
        @{ address = "$address.data.azuread_client_config.current"; mode = 'data'; type = 'azuread_client_config'; values = $evidence['graph_context'] }
        foreach ($name in $evidence['groups'].Keys) {
            $key = ConvertTo-Json -InputObject $name -Compress
            @{ address = "$address.data.azuread_group.test_permissions[$key]"; mode = 'data'; type = 'azuread_group'; values = $evidence['groups'][$name] }
        }
    })
    $result = @{
        resource_changes = $changes
        planned_values = @{ root_module = @{ resources = $resources } }
        prior_state = @{ values = @{ root_module = @{ resources = $dataResources } } }
    }
    foreach ($key in @('errored', 'complete')) {
        if ($Plan.Contains($key)) { $result[$key] = $Plan[$key] }
    }
    return $result
}

function New-AvmTestBamiIdentity {
    return @{
        tenant_id = '10000000-0000-4000-8000-000000000001'
        client_id = '10000000-0000-4000-8000-000000000006'
        identity_resource_id = '/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-bami-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-test-terraform-azurerm-avm-ptn-example-repo'
        repository_id = '1234'
        repository_owner_id = '6844498'
    }
}

function New-AvmTestBamiPlan {
    param(
        [switch] $KnownClient,
        [switch] $RetireValidation,
        [switch] $OwnerMigration,
        [switch] $LegacyMembershipMigration,
        [switch] $NamingMigration,
        [string] $RemovedGroup,
        [string[]] $GroupNames = @('avm-test-management-group-owners', 'avm-test-entra-readers'),
        [string] $RepositoryOwnerId = '6844498',
        [string] $RepositorySyncRepositoryId = '1239632211',
        [string] $JobWorkflowPath = 'Azure/azure-verified-modules-tools/.github/workflows/terraform-module.yml',
        [string] $ModuleAddress = 'module.azure',
        [string] $IdentityName = 'id-test-terraform-azurerm-avm-ptn-example-repo',
        [string] $PreviousIdentityName = 'Azure-terraform-azurerm-avm-ptn-example-repo',
        [string] $PreviousClientId = '10000000-0000-4000-8000-000000000106',
        [string] $PreviousPrincipalId = '10000000-0000-4000-8000-000000000107',
        [string] $RepositoryId = '1234',
        [string] $ClientId = '10000000-0000-4000-8000-000000000006',
        [string] $PrincipalId = '10000000-0000-4000-8000-000000000007',
        [string] $WorkflowRef,
        [switch] $IncludeMainWorkflow = $true,
        [System.Collections.IDictionary] $IdentityTags = @{},
        [switch] $BicepRegistryFederation,
        [string[]] $Environments = @('pr-check', 'integration-test', 'examples-test-execution')
    )

    $condition = @'
(
 (
  !(ActionMatches{'Microsoft.Authorization/roleAssignments/write'})
 )
 OR
 (
  @Request[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAllValues:GuidNotEquals {18d7d88d-d35e-4fb5-a5c3-7773c20a72d9, 8e3af657-a8ff-443c-a75c-2fe8c4bcb635, f58310d9-a9f6-439a-9e8d-f62e7b41a168}
 )
)
AND
(
 (
  !(ActionMatches{'Microsoft.Authorization/roleAssignments/delete'})
 )
 OR
 (
  @Resource[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAllValues:GuidNotEquals {18d7d88d-d35e-4fb5-a5c3-7773c20a72d9, 8e3af657-a8ff-443c-a75c-2fe8c4bcb635, f58310d9-a9f6-439a-9e8d-f62e7b41a168}
 )
)
'@
    $identity = New-AvmTestBamiIdentity
    $identity.identity_resource_id = $identity.identity_resource_id.Replace('id-test-terraform-azurerm-avm-ptn-example-repo', $IdentityName)
    $identity.client_id = $ClientId
    $identity.repository_id = $RepositoryId
    $settings = New-AvmTestBamiSettings
    if (-not $KnownClient) { $identity.Remove('client_id') }
    $resources = @(
        @{
            address = 'module.azure.azapi_resource.identity[0]'
            mode = 'managed'
            type = 'azapi_resource'
            values = @{
                type = 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-07-31-preview'
                parent_id = '/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-bami-test'
                name = $IdentityName
                id = if ($KnownClient) { $identity.identity_resource_id } else { $null }
                output = if ($KnownClient) {
                    @{ properties = @{ tenantId = $identity.tenant_id; clientId = $identity.client_id; principalId = $principalId } }
                } else { $null }
                body = if ($IdentityTags.Count -gt 0) { @{ tags = $IdentityTags } } else { @{} }
            }
        }

    )
    $groups = @{}
    $number = 8
    foreach ($groupName in $GroupNames) {
        $groups[$groupName] = '10000000-0000-4000-8000-{0:000000000000}' -f $number
        $key = ConvertTo-Json -InputObject $groupName -Compress
        $resources += @{
            address = "module.azure.azuread_group_member.test_permissions[$key]"
            mode = 'managed'; type = 'azuread_group_member'
            values = @{
                group_object_id = $groups[$groupName]
                member_object_id = if ($KnownClient) { $principalId } else { $null }
            }
        }
        $number++
    }
    $credentials = @(
        if ($BicepRegistryFederation) {
            $registry = Get-AvmBicepRegistryFederation -IdentityName $IdentityName `
                -RepositoryId $RepositoryId -RepositoryOwnerId $RepositoryOwnerId
            foreach ($key in $registry.Keys) {
                @{
                    Address = "module.azure.azapi_resource.federated_credentials[`"$key`"]"
                    Name = $registry[$key].Name
                    Expression = $registry[$key].Expression
                }
            }
        }
        if ($IncludeMainWorkflow) {
            foreach ($environment in $Environments) {
                @{
                    Address = 'module.azure.azapi_resource.federated_credentials["module-' + $environment + '"]'
                    Name = "$IdentityName-fic-m-$environment"
                    Expression = Get-AvmBamiModuleFederationExpression -RepositoryOwnerId $RepositoryOwnerId `
                        -RepositoryId $RepositoryId -Environment $environment -JobWorkflowPath $JobWorkflowPath -WorkflowRef $WorkflowRef
                }
            }
        }
        if ($RetireValidation) {
            @{
                Address = 'module.azure.azapi_resource.federated_credentials["validation"]'
                Name = "$IdentityName-fic-v-avm-validation"
                Expression = Get-AvmBamiFederationExpression `
                    -SubjectPattern "repository_owner_id:${RepositoryOwnerId}:repository_id:${RepositorySyncRepositoryId}:environment:avm-validation" `
                    -RepositoryOwnerId $RepositoryOwnerId -RepositoryId $RepositorySyncRepositoryId
            }
        }
    )
    foreach ($credential in $credentials) {
        $resources += @{
            address = $credential.Address
            mode = 'managed'
            type = 'azapi_resource'
            values = @{
                type = 'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials@2025-01-31-preview'
                name = $credential.Name
                id = if ($KnownClient) { "$($identity.identity_resource_id)/federatedIdentityCredentials/$($credential.Name)" } else { $null }
                parent_id = if ($KnownClient) { $identity.identity_resource_id } else { $null }
                body = @{
                    properties = @{
                        audiences = @('api://AzureADTokenExchange')
                        issuer = 'https://token.actions.githubusercontent.com'
                    }
                }
            }
        }
        $resources[-1].values.body.properties['claimsMatchingExpression'] = @{
            languageVersion = 1
            value = $credential.Expression
        }
    }
    $changes = @($resources | ForEach-Object {
            $actions = @(if ($KnownClient) {
                'no-op'
            }
            else {
                'create'
            })
            $unknown = if ($KnownClient) { @{} } elseif ($_.type -ceq 'azuread_group_member') {
                @{ member_object_id = $true }
            } elseif ($_.address -ceq 'module.azure.azapi_resource.identity[0]') {
                @{ id = $true; output = $true }
            } else {
                @{ parent_id = $true }
            }
            @{ address = $_.address; mode = $_.mode; type = $_.type
                change = @{
                    actions = $actions; after = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $_.values -Depth 10) -AsHashtable
                    after_unknown = $unknown; after_sensitive = @{}
                    before = if ($KnownClient -and $actions[0] -ceq 'no-op') {
                        ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $_.values -Depth 10) -AsHashtable
                    } else { $null }
                }
            }
        })
    if ($RetireValidation) {
        $address = 'module.azure.azapi_resource.federated_credentials["validation"]'
        $credential = $changes | Where-Object address -CEQ $address
        $credential.change.actions = @('delete')
        $credential.change.after = $null
        $resources = @($resources | Where-Object address -CNE $address)
    }
    if ($OwnerMigration) {
        $assignmentName = Get-AvmBamiOwnerAssignmentName -Repository 'Azure/terraform-azurerm-avm-ptn-example-repo' -Settings $settings
        $scope = "/providers/Microsoft.Management/managementGroups/$($settings.TEST_BAMI_MANAGEMENT_GROUP_ID)"
        $changes += @{
            address = 'module.azure.azapi_resource.identity_role_assignment[0]'
            previous_address = 'module.azure.azapi_resource.identity_role_assignment'
            mode = 'managed'; type = 'azapi_resource'
            change = @{
                actions = @('delete'); after = $null
                before = @{
                    type = 'Microsoft.Authorization/roleAssignments@2022-04-01'
                    name = $assignmentName; parent_id = $scope
                    id = "$scope/providers/Microsoft.Authorization/roleAssignments/$assignmentName"
                    body = @{ properties = @{
                        roleDefinitionId = '/providers/Microsoft.Authorization/roleDefinitions/8e3af657-a8ff-443c-a75c-2fe8c4bcb635'
                        principalType = 'ServicePrincipal'; principalId = $principalId
                        conditionVersion = '2.0'; condition = $condition
                    } }
                }
            }
        }
    }
    if ($RemovedGroup -or $LegacyMembershipMigration) {
        $key = ConvertTo-Json -InputObject $RemovedGroup -Compress
        $changes += @{
            address = if ($LegacyMembershipMigration) { 'module.azure.azuread_group_member.example' } else {
                "module.azure.azuread_group_member.test_permissions[$key]"
            }
            mode = 'managed'; type = 'azuread_group_member'
            change = @{
                actions = @('delete'); after = $null
                before = @{ group_object_id = '10000000-0000-4000-8000-000000000099'; member_object_id = $principalId }
            }
        }
    }
    $resources += @{
        address = 'module.azure.data.azapi_client_config.current'; mode = 'data'; type = 'azapi_client_config'
        values = @{ tenant_id = $settings.TEST_BAMI_TENANT_ID; subscription_id = $settings.TEST_BAMI_ADMIN_SUBSCRIPTION_ID }
    }, @{
        address = 'module.azure.data.azuread_client_config.current'; mode = 'data'; type = 'azuread_client_config'
        values = @{ tenant_id = $settings.TEST_BAMI_TENANT_ID; client_id = $settings.TEST_BAMI_CONTROLLER_CLIENT_ID; object_id = '10000000-0000-4000-8000-000000000011' }
    }
    foreach ($groupName in $GroupNames) {
        $key = ConvertTo-Json -InputObject $groupName -Compress
        $resources += @{
            address = "module.azure.data.azuread_group.test_permissions[$key]"; mode = 'data'; type = 'azuread_group'
            values = @{ object_id = $groups[$groupName]; display_name = $groupName; security_enabled = $true; types = @() }
        }
    }
    foreach ($item in @($resources) + @($changes)) {
        $item.address = $item.address.Replace('module.azure.', "$ModuleAddress.")
        if ($item.ContainsKey('previous_address')) {
            $item.previous_address = $item.previous_address.Replace('module.azure.', "$ModuleAddress.")
        }
        $item.provider_name = $item.type -like 'azapi_*' ? 'registry.terraform.io/azure/azapi' : 'registry.terraform.io/hashicorp/azuread'
    }
    if ($NamingMigration) {
        $previous = New-AvmTestBamiPlan -KnownClient -IdentityName $PreviousIdentityName -ModuleAddress $ModuleAddress `
            -ClientId $PreviousClientId -PrincipalId $PreviousPrincipalId -GroupNames $GroupNames `
            -RepositoryOwnerId $RepositoryOwnerId -RepositoryId $RepositoryId -RepositorySyncRepositoryId $RepositorySyncRepositoryId `
            -JobWorkflowPath $JobWorkflowPath -WorkflowRef $WorkflowRef `
            -IncludeMainWorkflow:$IncludeMainWorkflow -IdentityTags $IdentityTags -Environments $Environments -BicepRegistryFederation:$BicepRegistryFederation `
            -OwnerMigration:$OwnerMigration -LegacyMembershipMigration:$LegacyMembershipMigration -RemovedGroup $RemovedGroup
        foreach ($change in $changes) {
            $old = @($previous.resource_changes | Where-Object { $_.address -ceq $change.address })[0]
            $change.change.before = $old.change.before
            if ($null -ne $change.change.after) {
                $change.change.actions = @('delete', 'create')
            }
        }
    }
    return @{
        format_version = '1.2'
        errored = $false
        resource_changes = $changes
        planned_values = @{
            root_module = @{ child_modules = @(@{
                address = $ModuleAddress
                resources = @($resources | Where-Object { $_['mode'] -ceq 'managed' })
            }) }
            outputs = @{ test_identity = @{ value = $identity } }
        }
        prior_state = @{
            values = @{ root_module = @{ child_modules = @(@{
                address = $ModuleAddress
                resources = @($resources | Where-Object { $_['mode'] -ceq 'data' })
            }) } }
        }
    }
}

function New-AvmTestRetiredBicepRegistryFederationChange {
    param(
        [Parameter(Mandatory)] [string] $ModuleAddress,
        [Parameter(Mandatory)] [string] $IdentityName,
        [Parameter(Mandatory)] [string] $IdentityId,
        [string] $RepositoryId = '447791597',
        [string] $RepositoryOwnerId = '6844498',
        [switch] $Legacy
    )

    $name = if ($Legacy) { "$IdentityName-registry-avm-validation" } else { "$IdentityName-fic-r-avm-validation" }
    $properties = @{
        audiences = @('api://AzureADTokenExchange')
        issuer = 'https://token.actions.githubusercontent.com'
    }
    if ($Legacy) {
        $properties['subject'] = "repository_owner_id:${RepositoryOwnerId}:repository_id:${RepositoryId}:environment:avm-validation"
    }
    else {
        $properties['claimsMatchingExpression'] = @{
            languageVersion = 1
            value = Get-AvmBamiFederationExpression `
                -SubjectPattern "repository_owner_id:${RepositoryOwnerId}:repository_id:${RepositoryId}:environment:avm-validation" `
                -RepositoryId $RepositoryId -RepositoryOwnerId $RepositoryOwnerId
        }
    }
    $address = if ($Legacy) {
        "$ModuleAddress.azapi_resource.bicep_registry_federated_credential[0]"
    }
    else {
        "$ModuleAddress.azapi_resource.federated_credentials[`"bicep-registry`"]"
    }
    return @{
        address = $address
        mode = 'managed'
        type = 'azapi_resource'
        provider_name = 'registry.terraform.io/azure/azapi'
        change = @{
            actions = @('delete')
            after = $null
            before = @{
                type = if ($Legacy) {
                    'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials@2023-07-31-preview'
                }
                else {
                    'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials@2025-01-31-preview'
                }
                name = $name
                parent_id = $IdentityId
                id = "$IdentityId/federatedIdentityCredentials/$name"
                body = @{ properties = $properties }
            }
        }
    }
}

function New-AvmTestRepositorySyncPlan {
    param(
        [switch] $KnownClient,
        [switch] $RetireValidation,
        [switch] $OwnerMigration,
        [switch] $LegacyMembershipMigration,
        [switch] $NamingMigration,
        [string] $Repository = 'Azure/terraform-azurerm-avm-ptn-example-repo',
        [string] $IdentityName = 'id-test-terraform-azurerm-avm-ptn-example-repo',
        [string] $PreviousIdentityName = 'Azure-terraform-azurerm-avm-ptn-example-repo',
        [string] $PublishingOnlyModuleId,
        [string] $PublishingOnlyModulePath,
        [string] $PublishingOnlyModuleName = 'Example'
    )

    $plan = New-AvmTestBamiPlan -ModuleAddress 'module.bami[0]' -KnownClient:$KnownClient `
        -RetireValidation:$RetireValidation -OwnerMigration:$OwnerMigration `
        -LegacyMembershipMigration:$LegacyMembershipMigration -NamingMigration:$NamingMigration `
        -IdentityName $IdentityName -PreviousIdentityName $PreviousIdentityName
    $repositoryName = $Repository.Split('/')[1]
    $github = @{
        address = 'module.github.github_repository.this'
        mode = 'managed'
        type = 'github_repository'
        provider_name = 'registry.terraform.io/integrations/github'
        values = @{
            id = $repositoryName; repo_id = 1234
            name = $repositoryName; full_name = $Repository
            description = 'Terraform Azure Verified Pattern Module for Example'
            homepage_url = 'https://registry.terraform.io/modules/Azure/avm-ptn-example-repo'
            has_issues = $true
        }
    }
    if ($PublishingOnlyModulePath) {
        $url = "https://github.com/Azure/avm/tree/main/$PublishingOnlyModulePath"
        $moduleType = $PublishingOnlyModuleId.Split('-')[1]
        $moduleTypeName = $moduleType -ceq 'res' ? 'Resource' : ($moduleType -ceq 'ptn' ? 'Pattern' : 'Utility')
        $description = "Terraform Azure Verified $moduleTypeName Module for $PublishingOnlyModuleName"
        if ($description.Length -gt 350) { $description = $description.Substring(0, 350) }
        $description = $description.Trim()
        $withSource = "$description Source: $url"
        $github.values.description = $withSource.Length -le 350 ? $withSource : $description
        $github.values.homepage_url = "https://registry.terraform.io/modules/Azure/$PublishingOnlyModuleId"
        $github.values.has_issues = $false
    }
    $plan.planned_values.root_module.child_modules += @{
        address = 'module.github'
        resources = @($github)
    }
    $before = $github.values.Clone()
    $actions = @('no-op')
    if ($PublishingOnlyModulePath) {
        $url = "https://github.com/Azure/avm/tree/main/$PublishingOnlyModulePath"
        $before.description = "Moved to $url. This repository only publishes releases to the Terraform Registry."
        $before.homepage_url = $url
        $actions = @('update')
    }
    $plan.resource_changes += @{
        address = $github.address; mode = $github.mode; type = $github.type; provider_name = $github.provider_name
        change = @{ actions = $actions; before = $before; after = $github.values; after_unknown = @{} }
    }
    return $plan
}

function New-AvmTestRetiredIdentityChanges {
    $plan = New-AvmTestBamiPlan -KnownClient -OwnerMigration -LegacyMembershipMigration -GroupNames @() -ModuleAddress 'module.azure[0]' `
        -IdentityName 'Azure-terraform-azurerm-avm-ptn-example-repo' -Environments @('pr-check', 'integration-test', 'examples-test')
    $plan = ($plan | ConvertTo-Json -Depth 100).Replace('10000000-', '20000000-').Replace('rg-bami-test', 'rg-retired-test') |
        ConvertFrom-Json -AsHashtable -Depth 100
    foreach ($change in $plan.resource_changes) {
        if ($change.address -ceq 'module.azure[0].azapi_resource.identity[0]') {
            $change.address = 'module.azure[0].azapi_resource.identity'
        }
        $change.change.actions = @('forget')
        $change.change.after = $null
        $change.change.after_unknown = @{}
        $change.Remove('previous_address')
    }
    return $plan.resource_changes
}
