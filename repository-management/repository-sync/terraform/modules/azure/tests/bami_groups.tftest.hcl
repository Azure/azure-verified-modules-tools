mock_provider "azapi" {}
mock_provider "azuread" {}
mock_provider "time" {}

override_data {
  target = data.azapi_client_config.current
  values = {
    tenant_id       = "10000000-0000-4000-8000-000000000001"
    subscription_id = "10000000-0000-4000-8000-000000000003"
  }
}

override_data {
  target = data.azuread_client_config.current
  values = {
    tenant_id = "10000000-0000-4000-8000-000000000001"
    client_id = "10000000-0000-4000-8000-000000000002"
    object_id = "10000000-0000-4000-8000-000000000011"
  }
}

override_data {
  target = data.azuread_group.test_permissions["repository-readers"]
  values = {
    object_id        = "10000000-0000-4000-8000-000000000008"
    display_name     = "repository-readers"
    security_enabled = true
    types            = []
    members          = ["10000000-0000-4000-8000-000000000007"]
  }
}

override_data {
  target = data.azuread_group.test_permissions["repository-owners"]
  values = {
    object_id        = "10000000-0000-4000-8000-000000000009"
    display_name     = "repository-owners"
    security_enabled = true
    types            = []
    members          = ["10000000-0000-4000-8000-000000000007"]
  }
}

override_data {
  target = data.azuread_group.test_permissions["avm-test-management-group-iam-admins"]
  values = {
    object_id        = "10000000-0000-4000-8000-000000000010"
    display_name     = "avm-test-management-group-iam-admins"
    security_enabled = true
    types            = []
    members          = ["10000000-0000-4000-8000-000000000007"]
  }
}

override_data {
  target = data.azapi_resource.existing_identity[0]
  values = {
    id = "/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-avm-managed-identities/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-avm-subscription-vending"
    output = {
      properties = {
        principalId = "10000000-0000-4000-8000-000000000007"
        clientId    = "10000000-0000-4000-8000-000000000006"
        tenantId    = "10000000-0000-4000-8000-000000000001"
      }
    }
  }
}

override_data {
  target = data.azuread_group.test_permissions["analytics-admins"]
  values = {
    object_id        = "10000000-0000-4000-8000-000000000010"
    display_name     = "analytics-admins"
    security_enabled = true
    types            = []
  }
}

override_resource {
  target          = azapi_resource.identity[0]
  override_during = plan
  values = {
    id = "/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-bami-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-test-terraform-azurerm-avm-ptn-example-repo"
    output = {
      properties = {
        principalId = "10000000-0000-4000-8000-000000000007"
        clientId    = "10000000-0000-4000-8000-000000000006"
        tenantId    = "10000000-0000-4000-8000-000000000001"
      }
    }
  }
}

variables {
  identity_resource_group_name        = "rg-bami-test"
  github_repository_owner             = "Azure"
  github_repository_name              = "terraform-azurerm-avm-ptn-example-repo"
  github_repository_environment_names = ["pr-check", "integration-test", "examples-test-execution"]
  location                            = "eastus2"
  is_protected_repo                   = true
  github_job_workflow_path            = "Azure/azure-verified-modules-tools/.github/workflows/terraform-module.yml"
  github_organization_id              = "6844498"
  github_repository_id                = "1234"
  repository_sync_repository_id       = "1239632211"
  entra_group_names                   = ["repository-readers", "repository-owners"]
  expected_identity_context = {
    tenant_id            = "10000000-0000-4000-8000-000000000001"
    subscription_id      = "10000000-0000-4000-8000-000000000003"
    controller_client_id = "10000000-0000-4000-8000-000000000002"
    bicep_client_id      = "10000000-0000-4000-8000-000000000004"
  }
}

run "configured_names_create_only_individual_group_edges" {
  command = plan

  assert {
    condition = (
      length(time_sleep.identity_propagation) == 1 &&
      time_sleep.identity_propagation[0].create_duration == "60s"
    )
    error_message = "The propagation delay must run once for the managed identity principal."
  }

  assert {
    condition     = !contains(keys(azapi_resource.federated_credentials), "bicep-registry")
    error_message = "Terraform repository identities must not gain the registry-only federation subject."
  }

  assert {
    condition = (
      toset(keys(azuread_group_member.test_permissions)) == var.entra_group_names &&
      alltrue([for name, membership in azuread_group_member.test_permissions :
        membership.group_object_id == data.azuread_group.test_permissions[name].object_id &&
        membership.member_object_id == azapi_resource.identity[0].output.properties.principalId
      ])
    )
    error_message = "Configured names must create only this repository's resolved membership edges, never a direct BAMI Owner assignment."
  }

  assert {
    condition = (
      output.test_group_contract.azure_context.tenant_id == var.expected_identity_context.tenant_id &&
      output.test_group_contract.graph_context.client_id == var.expected_identity_context.controller_client_id &&
      length(keys(output.test_group_contract.groups)) == 2 &&
      alltrue([for group in output.test_group_contract.groups : length(keys(group)) == 3])
    )
    error_message = "Observed evidence must contain only provider identifiers and allow-listed group metadata."
  }
}

run "external_identity_requires_existing_iam_admin_membership" {
  command = plan

  variables {
    github_repository_name = "terraform-azurerm-avm-ptn-alz-sub-vending"
    entra_group_names      = ["repository-readers", "repository-owners", "avm-test-management-group-iam-admins"]
    existing_identity = {
      name                = "id-avm-subscription-vending"
      resource_id         = "/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-avm-managed-identities/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-avm-subscription-vending"
      client_id           = "10000000-0000-4000-8000-000000000006"
      principal_id        = "10000000-0000-4000-8000-000000000007"
      federation_name_key = "terraform-sub-vending"
      manage_entra_groups = false
    }
  }

  override_data {
    target = data.azuread_group.test_permissions["avm-test-management-group-iam-admins"]
    values = {
      object_id        = "10000000-0000-4000-8000-000000000010"
      display_name     = "avm-test-management-group-iam-admins"
      security_enabled = true
      types            = []
      members          = []
    }
  }

  expect_failures = [data.azuread_group.test_permissions["avm-test-management-group-iam-admins"]]
}

run "shared_identity_validation_credential_has_one_owner" {
  command = plan

  variables {
    github_repository_name = "terraform-azurerm-avm-ptn-alz-sub-vending"
    entra_group_names      = []
    existing_identity = {
      name                = "id-avm-subscription-vending"
      resource_id         = "/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-avm-managed-identities/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-avm-subscription-vending"
      client_id           = "10000000-0000-4000-8000-000000000006"
      principal_id        = "10000000-0000-4000-8000-000000000007"
      federation_name_key = "terraform-sub-vending"
      manage_entra_groups = false
    }
  }

  assert {
    condition = (
      length(time_sleep.identity_propagation) == 0 &&
      !contains(keys(azapi_resource.federated_credentials), "validation")
    )
    error_message = "Externally managed identities need no propagation delay; only the group-edge owner manages validation."
  }
}
run "registry_environment_federation_rejects_terraform_repositories" {
  command = plan

  variables {
    bicep_registry_federation_enabled = true
  }

  expect_failures = [var.bicep_registry_federation_enabled]
}

run "additional_configured_name_accumulates_an_edge" {
  command = plan

  variables {
    entra_group_names = ["repository-readers", "repository-owners", "analytics-admins"]
  }

  assert {
    condition = (
      length(azuread_group_member.test_permissions) == 3 &&
      azuread_group_member.test_permissions["analytics-admins"].group_object_id == "10000000-0000-4000-8000-000000000010"
    )
    error_message = "An additional configured name must not replace default memberships."
  }
}

run "recreated_group_uses_its_new_resolved_object_id" {
  command = plan

  override_data {
    target = data.azuread_group.test_permissions["repository-readers"]
    values = {
      object_id        = "90000000-0000-4000-8000-000000000008"
      display_name     = "repository-readers"
      security_enabled = true
      types            = []
    }
  }

  assert {
    condition     = azuread_group_member.test_permissions["repository-readers"].group_object_id == "90000000-0000-4000-8000-000000000008"
    error_message = "Membership must follow the current target-tenant lookup, not a pinned historical ID."
  }
}

run "wrong_graph_tenant_is_rejected_before_membership" {
  command = plan

  override_data {
    target = data.azuread_client_config.current
    values = {
      tenant_id = "90000000-0000-4000-8000-000000000001"
      client_id = "10000000-0000-4000-8000-000000000002"
      object_id = "10000000-0000-4000-8000-000000000011"
    }
  }

  expect_failures = [data.azuread_client_config.current]
}

run "wrong_azure_subscription_is_rejected_before_membership" {
  command = plan

  override_data {
    target = data.azapi_client_config.current
    values = {
      tenant_id       = "10000000-0000-4000-8000-000000000001"
      subscription_id = "90000000-0000-4000-8000-000000000003"
    }
  }

  expect_failures = [data.azapi_client_config.current]
}

run "lookup_uses_the_configured_name" {
  command = plan

  assert {
    condition     = data.azuread_group.test_permissions["repository-owners"].display_name == "repository-owners"
    error_message = "Group lookups must use the exact configured display name."
  }
}

run "directory_dynamic_membership_is_not_manually_managed" {
  command = plan

  override_data {
    target = data.azuread_group.test_permissions["repository-owners"]
    values = {
      object_id        = "10000000-0000-4000-8000-000000000009"
      display_name     = "repository-owners"
      security_enabled = true
      types            = ["DynamicMembership"]
    }
  }

  expect_failures = [data.azuread_group.test_permissions]
}

run "controller_cannot_receive_repository_group_edges" {
  command = plan

  override_resource {
    target          = azapi_resource.identity[0]
    override_during = plan
    values = {
      id = "/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-bami-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-test-terraform-azurerm-avm-ptn-example-repo"
      output = {
        properties = {
          principalId = "10000000-0000-4000-8000-000000000011"
          clientId    = "10000000-0000-4000-8000-000000000002"
          tenantId    = "10000000-0000-4000-8000-000000000001"
        }
      }
    }
  }

  expect_failures = [azuread_group_member.test_permissions, output.client_id]
}

run "shared_bicep_client_is_rejected_even_without_group_edges" {
  command = plan

  variables {
    entra_group_names = []
  }

  override_resource {
    target          = azapi_resource.identity[0]
    override_during = plan
    values = {
      id = "/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-bami-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-test-terraform-azurerm-avm-ptn-example-repo"
      output = {
        properties = {
          principalId = "10000000-0000-4000-8000-000000000007"
          clientId    = "10000000-0000-4000-8000-000000000004"
          tenantId    = "10000000-0000-4000-8000-000000000001"
        }
      }
    }
  }

  expect_failures = [output.client_id]
}

run "seed_legacy_terraform_identity" {
  command   = apply
  state_key = "terraform-name-migration"

  variables {
    identity_name                       = "Azure-terraform-azurerm-avm-ptn-azuremonitorw5sagent"
    github_repository_name              = "terraform-azurerm-avm-ptn-azuremonitorwindowsagent"
    github_repository_environment_names = ["pr-check", "integration-test", "examples-test-execution"]
  }

  override_resource {
    target          = azapi_resource.identity[0]
    override_during = plan
    values = {
      id = "/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-bami-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/Azure-terraform-azurerm-avm-ptn-azuremonitorw5sagent"
      output = {
        properties = {
          principalId = "10000000-0000-4000-8000-000000000107"
          clientId    = "10000000-0000-4000-8000-000000000106"
          tenantId    = "10000000-0000-4000-8000-000000000001"
        }
      }
    }
  }

  override_resource {
    target = azapi_resource.federated_credentials["module-pr-check"]
    values = {
      name = "Azure-terraform-azurerm-avm-ptn-azuremonitorw5sagent-pr-check"
      id   = "/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-bami-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/Azure-terraform-azurerm-avm-ptn-azuremonitorw5sagent/federatedIdentityCredentials/Azure-terraform-azurerm-avm-ptn-azuremonitorw5sagent-pr-check"
    }
  }
  override_resource {
    target = azapi_resource.federated_credentials["module-integration-test"]
    values = {
      name = "Azure-terraform-azurerm-avm-ptn-azuremonitorw5sagent-integration-test"
      id   = "/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-bami-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/Azure-terraform-azurerm-avm-ptn-azuremonitorw5sagent/federatedIdentityCredentials/Azure-terraform-azurerm-avm-ptn-azuremonitorw5sagent-integration-test"
    }
  }
  override_resource {
    target = azapi_resource.federated_credentials["module-examples-test-execution"]
    values = {
      name = "Azure-terraform-azurerm-avm-ptn-azuremonitorw5sagent-examples-test-execution"
      id   = "/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-bami-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/Azure-terraform-azurerm-avm-ptn-azuremonitorw5sagent/federatedIdentityCredentials/Azure-terraform-azurerm-avm-ptn-azuremonitorw5sagent-examples-test-execution"
    }
  }
  override_resource {
    target = azapi_resource.federated_credentials["validation"]
    values = {
      name = "Azure-terraform-azurerm-avm-ptn-azuremonitorw5sagent-avm-validation"
      id   = "/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-bami-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/Azure-terraform-azurerm-avm-ptn-azuremonitorw5sagent/federatedIdentityCredentials/Azure-terraform-azurerm-avm-ptn-azuremonitorw5sagent-avm-validation"
    }
  }
}

run "rename_legacy_terraform_identity" {
  command   = plan
  state_key = "terraform-name-migration"

  variables {
    github_repository_name = "terraform-azurerm-avm-ptn-azuremonitorwindowsagent"
  }

  override_resource {
    target          = azapi_resource.identity[0]
    override_during = plan
    values = {
      id = "/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-bami-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-test-terraform-azurerm-avm-ptn-azuremonitorw5sagent"
      output = {
        properties = {
          principalId = "10000000-0000-4000-8000-000000000007"
          clientId    = "10000000-0000-4000-8000-000000000006"
          tenantId    = "10000000-0000-4000-8000-000000000001"
        }
      }
    }
  }

  # Mock providers do not execute AzAPI's replacement planning.
  plan_options {
    replace = [
      azapi_resource.identity[0],
      azapi_resource.federated_credentials["module-pr-check"],
      azapi_resource.federated_credentials["module-integration-test"],
      azapi_resource.federated_credentials["module-examples-test-execution"],
      azapi_resource.federated_credentials["validation"],
      azuread_group_member.test_permissions["repository-readers"],
      azuread_group_member.test_permissions["repository-owners"]
    ]
  }

  assert {
    condition = (
      azapi_resource.identity[0].name == "id-test-terraform-azurerm-avm-ptn-azuremonitorw5sagent" &&
      output.client_id == "10000000-0000-4000-8000-000000000006" &&
      alltrue([for edge in azuread_group_member.test_permissions :
        edge.member_object_id == "10000000-0000-4000-8000-000000000007"
      ])
    )
    error_message = "The legacy identity and its individual memberships must change together to the new dedicated principal."
  }
}

run "recreate_windows_identity_after_its_legacy_resources_were_deleted" {
  command   = plan
  state_key = "windows-identity-absent"

  variables {
    github_repository_name = "terraform-azurerm-avm-ptn-azuremonitorwindowsagent"
  }

  override_resource {
    target          = azapi_resource.identity[0]
    override_during = plan
    values = {
      id = "/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-bami-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-test-terraform-azurerm-avm-ptn-azuremonitorw5sagent"
      output = {
        properties = {
          principalId = "10000000-0000-4000-8000-000000000007"
          clientId    = "10000000-0000-4000-8000-000000000006"
          tenantId    = "10000000-0000-4000-8000-000000000001"
        }
      }
    }
  }

  assert {
    condition = (
      azapi_resource.identity[0].name == "id-test-terraform-azurerm-avm-ptn-azuremonitorw5sagent" &&
      alltrue([for environment, credential in azapi_resource.federated_credentials :
        credential.name == "id-test-terraform-azurerm-avm-ptn-azuremonitorw5sagent-fic-m-${trimprefix(environment, "module-")}" &&
        credential.parent_id == azapi_resource.identity[0].id
        if startswith(environment, "module-")
      ])
    )
    error_message = "A fresh plan after legacy deletion must recreate only the corrected identity and its bound credentials."
  }
}

run "seed_legacy_bicep_identity" {
  command   = apply
  state_key = "bicep-name-migration"

  variables {
    identity_name                       = "id-avm-bicep-avm-res-fabric-capacity-32f81a9a"
    github_repository_name              = "bicep-registry-modules"
    github_repository_id                = "447791597"
    github_repository_environment_names = ["avm-validation"]
    github_module_federation_enabled    = false
    bicep_registry_federation_enabled   = true
  }

  override_resource {
    target          = azapi_resource.identity[0]
    override_during = plan
    values = {
      id = "/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-bami-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-avm-bicep-avm-res-fabric-capacity-32f81a9a"
      output = {
        properties = {
          principalId = "10000000-0000-4000-8000-000000000107"
          clientId    = "10000000-0000-4000-8000-000000000106"
          tenantId    = "10000000-0000-4000-8000-000000000001"
        }
      }
    }
  }
  override_resource {
    target = azapi_resource.federated_credentials["bicep-registry"]
    values = {
      id = "/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-bami-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-avm-bicep-avm-res-fabric-capacity-32f81a9a/federatedIdentityCredentials/id-avm-bicep-avm-res-fabric-capacity-32f81a9a-fic-r-avm-validation"
    }
  }
  override_resource {
    target = azapi_resource.federated_credentials["bicep-registry-workflow"]
    values = {
      id = "/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-bami-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-avm-bicep-avm-res-fabric-capacity-32f81a9a/federatedIdentityCredentials/id-avm-bicep-avm-res-fabric-capacity-32f81a9a-fic-rw-avm-validation"
    }
  }
  override_resource {
    target = azapi_resource.federated_credentials["validation"]
    values = {
      name = "id-avm-bicep-avm-res-fabric-capacity-32f81a9a-avm-validation"
      id   = "/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-bami-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-avm-bicep-avm-res-fabric-capacity-32f81a9a/federatedIdentityCredentials/id-avm-bicep-avm-res-fabric-capacity-32f81a9a-avm-validation"
    }
  }
}

run "rename_legacy_bicep_identity" {
  command   = plan
  state_key = "bicep-name-migration"

  variables {
    identity_name                       = "id-test-bicep-avm-res-fabric-capacity"
    bicep_registry_federation_enabled   = true
    github_repository_name              = "bicep-registry-modules"
    github_repository_id                = "447791597"
    github_repository_environment_names = ["avm-validation"]
    github_module_federation_enabled    = false
  }

  plan_options {
    replace = [
      azapi_resource.identity[0],
      azapi_resource.federated_credentials["bicep-registry"],
      azapi_resource.federated_credentials["bicep-registry-workflow"],
      azapi_resource.federated_credentials["validation"],
      azuread_group_member.test_permissions["repository-readers"],
      azuread_group_member.test_permissions["repository-owners"]
    ]
  }

  override_resource {
    target          = azapi_resource.identity[0]
    override_during = plan
    values = {
      id = "/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-bami-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-test-bicep-avm-res-fabric-capacity"
      output = {
        properties = {
          principalId = "10000000-0000-4000-8000-000000000007"
          clientId    = "10000000-0000-4000-8000-000000000006"
          tenantId    = "10000000-0000-4000-8000-000000000001"
        }
      }
    }
  }

  assert {
    condition = (
      azapi_resource.identity[0].name == "id-test-bicep-avm-res-fabric-capacity" &&
      output.client_id == "10000000-0000-4000-8000-000000000006" &&
      azapi_resource.federated_credentials["bicep-registry-workflow"].name ==
      "id-test-bicep-avm-res-fabric-capacity-fic-rw-avm-validation" &&
      azapi_resource.federated_credentials["bicep-registry"].body.properties.claimsMatchingExpression.value ==
      "claims['sub'] matches 'repository_owner_id:6844498:repository_id:447791597:environment:avm-validation' and claims['repository_id'] eq '447791597' and claims['repository_owner_id'] eq '6844498'"
    )
    error_message = "Renaming must preserve the broad and restricted registry credentials on the new identity."
  }
}
