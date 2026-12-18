mock_provider "azapi" {}
mock_provider "azuread" {}
mock_provider "time" {}
mock_provider "github" {}

override_data {
  target = module.github.data.github_organization.this
  values = {
    id = "6844498"
  }
}

override_resource {
  target          = module.github.github_repository.this
  override_during = plan
  values = {
    id        = "terraform-azurerm-avm-ptn-example-repo"
    name      = "terraform-azurerm-avm-ptn-example-repo"
    repo_id   = 1234
    full_name = "Azure/terraform-azurerm-avm-ptn-example-repo"
  }
}

override_data {
  target = module.bami[0].data.azapi_client_config.current
  values = {
    tenant_id       = "10000000-0000-4000-8000-000000000001"
    subscription_id = "10000000-0000-4000-8000-000000000003"
    client_id       = "10000000-0000-4000-8000-000000000002"
  }
}

override_data {
  target = module.bami[0].data.azuread_client_config.current
  values = {
    tenant_id = "10000000-0000-4000-8000-000000000001"
    client_id = "10000000-0000-4000-8000-000000000002"
    object_id = "10000000-0000-4000-8000-000000000011"
  }
}

override_data {
  target = module.bami[0].data.azuread_group.test_permissions["avm-test-entra-readers"]
  values = {
    object_id        = "10000000-0000-4000-8000-000000000008"
    display_name     = "avm-test-entra-readers"
    security_enabled = true
    types            = []
    members          = ["10000000-0000-4000-8000-000000000007"]
  }
}

override_data {
  target = module.bami[0].data.azuread_group.test_permissions["avm-test-management-group-owners"]
  values = {
    object_id        = "10000000-0000-4000-8000-000000000009"
    display_name     = "avm-test-management-group-owners"
    security_enabled = true
    types            = []
    members          = ["10000000-0000-4000-8000-000000000007"]
  }
}

override_data {
  target = module.bami[0].data.azuread_group.test_permissions["avm-test-management-group-iam-admins"]
  values = {
    object_id        = "10000000-0000-4000-8000-000000000010"
    display_name     = "avm-test-management-group-iam-admins"
    security_enabled = true
    types            = []
    members          = ["10000000-0000-4000-8000-000000000007"]
  }
}

override_data {
  target = module.bami[0].data.azuread_group.test_permissions["avm-test-subscription-vending-owners"]
  values = {
    object_id        = "10000000-0000-4000-8000-000000000012"
    display_name     = "avm-test-subscription-vending-owners"
    security_enabled = true
    types            = []
    members          = ["10000000-0000-4000-8000-000000000007"]
  }
}

override_resource {
  target          = module.bami[0].azapi_resource.identity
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

override_resource {
  target = module.bami[0].azapi_resource.federated_credentials["module-pr-check"]
  values = {
    id = "/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-bami-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-test-terraform-azurerm-avm-ptn-example-repo/federatedIdentityCredentials/id-test-terraform-azurerm-avm-ptn-example-repo-fic-m-pr-check"
  }
}

override_resource {
  target = module.bami[0].azapi_resource.federated_credentials["module-integration-test"]
  values = {
    id = "/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-bami-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-test-terraform-azurerm-avm-ptn-example-repo/federatedIdentityCredentials/id-test-terraform-azurerm-avm-ptn-example-repo-fic-m-integration-test"
  }
}

override_resource {
  target = module.bami[0].azapi_resource.federated_credentials["module-examples-test-execution"]
  values = {
    id = "/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-bami-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-test-terraform-azurerm-avm-ptn-example-repo/federatedIdentityCredentials/id-test-terraform-azurerm-avm-ptn-example-repo-fic-m-examples-test-execution"
  }
}

override_resource {
  target = module.bami[0].azapi_resource.federated_credentials["validation"]
  values = {
    id = "/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-bami-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-test-terraform-azurerm-avm-ptn-example-repo/federatedIdentityCredentials/id-test-terraform-azurerm-avm-ptn-example-repo-fic-v-avm-validation"
  }
}

override_resource {
  target = module.bami[0].azuread_group_member.test_permissions["avm-test-entra-readers"]
  values = {
    id = "10000000-0000-4000-8000-000000000008/member/10000000-0000-4000-8000-000000000007"
  }
}

override_resource {
  target = module.bami[0].azuread_group_member.test_permissions["avm-test-management-group-owners"]
  values = {
    id = "10000000-0000-4000-8000-000000000009/member/10000000-0000-4000-8000-000000000007"
  }
}

variables {
  entra_group_names             = ["avm-test-entra-readers", "avm-test-management-group-owners"]
  github_repository_name        = "terraform-azurerm-avm-ptn-example-repo"
  github_teams                  = {}
  module_id                     = "avm-ptn-example-repo"
  module_name                   = "Example"
  github_job_workflow_path      = "Azure/azure-verified-modules-tools/.github/workflows/terraform-module.yml"
  repository_sync_repository_id = "1239632211"
  bami_test_settings = {
    tenant_id                    = "10000000-0000-4000-8000-000000000001"
    management_group_id          = "mg-bami-test"
    identity_resource_group_name = "rg-bami-test"
    controller_client_id         = "10000000-0000-4000-8000-000000000002"
    bicep_client_id              = "10000000-0000-4000-8000-000000000004"
    admin_subscription_id        = "10000000-0000-4000-8000-000000000003"
    persistent_subscription_id   = "10000000-0000-4000-8000-000000000005"
    test_subscription_ids = [for number in range(1, 29) : {
      name = "test-${number}"
      id   = format("00000000-0000-4000-8000-%012d", number)
    }]
  }
}

run "tools_repository_id_is_required" {
  command = plan
  variables {
    repository_sync_repository_id = null
  }
  expect_failures = [var.repository_sync_repository_id]
}

run "tools_repository_id_must_be_positive" {
  command = plan
  variables {
    repository_sync_repository_id = "0"
  }
  expect_failures = [var.repository_sync_repository_id]
}

run "standard_labels_are_read_from_tools_json" {
  command = plan

  assert {
    condition = (
      alltrue([for label in ["major", "minor", "patch"] : contains(keys(local.labels), label)]) &&
      local.labels["PR: Run Required E2E Tests"].name == "PR: Run Required E2E Tests" &&
      local.labels["PR: Run All E2E Tests"].name == "PR: Run All E2E Tests" &&
      local.labels["Needs: Module Owner :mega:"].name == "Needs: Module Owner :mega:" &&
      local.labels["Needs: Module Owner :mega:"].color == "FF0019" &&
      local.labels["Needs: Module Owner :mega:"].description == "This module needs an owner to develop or maintain it"
    )
    error_message = "Terraform must load the release and E2E labels from local JSON and preserve the GitHub-safe description."
  }
}

run "normal_sync_requires_verified_bami_settings" {
  command = plan

  variables {
    bami_test_settings = null
  }
  expect_failures = [var.bami_test_settings]
}

run "repository_creation_remains_independent" {
  command = plan

  variables {
    repository_creation_mode_enabled = true
    repository_sync_repository_id    = null
    bami_test_settings               = null
  }
  assert {
    condition     = local.test_settings.client_id == "" && length(local.test_settings.test_subscription_ids) == 0
    error_message = "Repository creation must not provision test identities or publish test settings."
  }
  assert {
    condition = (
      output.test_settings.client_id == "" &&
      output.test_settings.tenant_id == "" &&
      length(output.test_settings.test_subscription_ids) == 0
    )
    error_message = "Repository creation must not expose a usable test identity."
  }
}

run "unified_plan_binds_the_expected_tenant" {
  command = plan

  variables {
    bami_test_settings = {
      tenant_id                    = "10000000-0000-4000-8000-000000000001"
      management_group_id          = "mg-bami-test"
      identity_resource_group_name = "rg-bami-test"
      controller_client_id         = "10000000-0000-4000-8000-000000000002"
      bicep_client_id              = "10000000-0000-4000-8000-000000000004"
      admin_subscription_id        = "10000000-0000-4000-8000-000000000003"
      persistent_subscription_id   = "10000000-0000-4000-8000-000000000005"
      test_subscription_ids = [for number in range(1, 29) : {
        name = "test-${number}"
        id   = format("00000000-0000-4000-8000-%012d", number)
      }]
    }
  }

  assert {
    condition = (
      local.test_settings.client_id == module.bami[0].client_id &&
      local.test_settings.tenant_id == var.bami_test_settings.tenant_id &&
      jsonencode(local.test_settings.test_subscription_ids) == jsonencode(var.bami_test_settings.test_subscription_ids)
    )
    error_message = "BAMI must replace all three effective settings together."
  }
  assert {
    condition = (
      length(keys(output.test_settings)) == 3 &&
      output.test_settings.client_id == "10000000-0000-4000-8000-000000000006" &&
      output.test_settings.client_id != var.bami_test_settings.controller_client_id &&
      output.test_settings.tenant_id == var.bami_test_settings.tenant_id &&
      jsonencode(output.test_settings.test_subscription_ids) == jsonencode(var.bami_test_settings.test_subscription_ids) &&
      length(output.test_settings.test_subscription_ids) == 28 &&
      alltrue([for subscription in output.test_settings.test_subscription_ids :
        subscription.id != var.bami_test_settings.admin_subscription_id &&
        subscription.id != var.bami_test_settings.persistent_subscription_id
      ])
    )
    error_message = "The plan must expose the BAMI execution identity and only its 28 ephemeral test subscriptions."
  }
  assert {
    condition = (
      output.test_identity.repository_id == "1234" &&
      output.test_identity.repository_owner_id == "6844498" &&
      output.test_identity.client_id == output.test_settings.client_id
    )
    error_message = "One root must bind GitHub federation and consumer settings to its own repository identity."
  }
}

run "subscription_vending_reuses_bootstrap_identity_and_publishes_billing_scope" {
  command = plan

  variables {
    entra_group_names                        = ["avm-test-entra-readers", "avm-test-management-group-owners", "avm-test-subscription-vending-owners", "avm-test-management-group-iam-admins"]
    github_repository_name                   = "terraform-azurerm-avm-ptn-alz-sub-vending"
    module_id                                = "avm-ptn-alz-sub-vending"
    subscription_vending_management_group_id = "avm-subscription-vending"
    subscription_vending_billing_scope       = "/providers/Microsoft.Billing/billingAccounts/account:segment/billingProfiles/profile/invoiceSections/section"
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
    target = module.bami[0].data.azapi_resource.existing_identity[0]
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

  assert {
    condition = (
      output.test_identity.identity_resource_id == var.existing_identity.resource_id &&
      output.test_identity.client_id == var.existing_identity.client_id &&
      output.test_group_contract.expected_identity.externally_managed &&
      !output.test_group_contract.expected_identity.manages_entra_groups &&
      module.github.subscription_vending_contract.billing_scope_secret_name == "TF_VAR_subscription_billing_scope" &&
      module.github.subscription_vending_contract.management_group_secret_name == "TF_VAR_subscription_management_group_id" &&
      module.github.subscription_vending_contract.management_group_variable_name == "TEST_BAMI_SUBSCRIPTION_VENDING_MANAGEMENT_GROUP_ID"
    )
    error_message = "Subscription vending must reuse the bootstrap identity, leave group edges to Bicep, and publish only its billing scope and management group."
  }
}

run "subscription_vending_rejects_non_invoice_billing_scope" {
  command = plan

  variables {
    subscription_vending_billing_scope = "/providers/Microsoft.Billing/billingAccounts/account"
  }

  expect_failures = [var.subscription_vending_billing_scope]
}

run "controller_and_shared_bicep_must_differ" {
  command = plan

  variables {
    bami_test_settings = {
      tenant_id                    = "10000000-0000-4000-8000-000000000001"
      management_group_id          = "mg-bami-test"
      identity_resource_group_name = "rg-bami-test"
      controller_client_id         = "10000000-0000-4000-8000-000000000002"
      bicep_client_id              = "10000000-0000-4000-8000-000000000002"
      admin_subscription_id        = "10000000-0000-4000-8000-000000000003"
      persistent_subscription_id   = "10000000-0000-4000-8000-000000000005"
      test_subscription_ids = [for number in range(1, 29) : {
        name = "test-${number}"
        id   = format("00000000-0000-4000-8000-%012d", number)
      }]
    }
  }
  expect_failures = [var.bami_test_settings]
}

run "incomplete_subscription_pool_is_rejected" {
  command = plan

  variables {
    bami_test_settings = {
      tenant_id                    = "10000000-0000-4000-8000-000000000001"
      management_group_id          = "mg-bami-test"
      identity_resource_group_name = "rg-bami-test"
      controller_client_id         = "10000000-0000-4000-8000-000000000002"
      bicep_client_id              = "10000000-0000-4000-8000-000000000004"
      admin_subscription_id        = "10000000-0000-4000-8000-000000000003"
      persistent_subscription_id   = "10000000-0000-4000-8000-000000000005"
      test_subscription_ids        = []
    }
  }
  expect_failures = [var.bami_test_settings]
}

run "persistent_subscription_is_not_disposable" {
  command = plan

  variables {
    bami_test_settings = {
      tenant_id                    = "10000000-0000-4000-8000-000000000001"
      management_group_id          = "mg-bami-test"
      identity_resource_group_name = "rg-bami-test"
      controller_client_id         = "10000000-0000-4000-8000-000000000002"
      bicep_client_id              = "10000000-0000-4000-8000-000000000004"
      admin_subscription_id        = "10000000-0000-4000-8000-000000000003"
      persistent_subscription_id   = "10000000-0000-4000-8000-000000000005"
      test_subscription_ids = [for number in range(1, 29) : {
        name = "test-${number}"
        id   = number == 1 ? "10000000-0000-4000-8000-000000000005" : format("00000000-0000-4000-8000-%012d", number)
      }]
    }
  }
  expect_failures = [var.bami_test_settings]
}

run "administration_subscription_is_not_disposable" {
  command = plan

  variables {
    bami_test_settings = {
      tenant_id                    = "10000000-0000-4000-8000-000000000001"
      management_group_id          = "mg-bami-test"
      identity_resource_group_name = "rg-bami-test"
      controller_client_id         = "10000000-0000-4000-8000-000000000002"
      bicep_client_id              = "10000000-0000-4000-8000-000000000004"
      admin_subscription_id        = "10000000-0000-4000-8000-000000000003"
      persistent_subscription_id   = "10000000-0000-4000-8000-000000000005"
      test_subscription_ids = [for number in range(1, 29) : {
        name = "test-${number}"
        id   = number == 1 ? "10000000-0000-4000-8000-000000000003" : format("00000000-0000-4000-8000-%012d", number)
      }]
    }
  }
  expect_failures = [var.bami_test_settings]
}

run "administration_and_persistent_subscriptions_must_differ" {
  command = plan

  variables {
    bami_test_settings = {
      tenant_id                    = "10000000-0000-4000-8000-000000000001"
      management_group_id          = "mg-bami-test"
      identity_resource_group_name = "rg-bami-test"
      controller_client_id         = "10000000-0000-4000-8000-000000000002"
      bicep_client_id              = "10000000-0000-4000-8000-000000000004"
      admin_subscription_id        = "10000000-0000-4000-8000-000000000005"
      persistent_subscription_id   = "10000000-0000-4000-8000-000000000005"
      test_subscription_ids = [for number in range(1, 29) : {
        name = "test-${number}"
        id   = format("00000000-0000-4000-8000-%012d", number)
      }]
    }
  }
  expect_failures = [var.bami_test_settings]
}

run "single_apply_populates_identity_and_consumer_settings" {
  command = apply

  assert {
    condition = (
      output.test_identity.client_id == output.test_settings.client_id &&
      output.test_identity.client_id == "10000000-0000-4000-8000-000000000006" &&
      output.test_identity.repository_id == "1234" &&
      length(output.test_group_contract.groups) == 2
    )
    error_message = "A single apply must resolve the identity and GitHub consumer dependencies."
  }
}

run "publishing_only_retires_test_identity" {
  command = plan

  variables {
    terraform_monorepo_migration_state = "publishing-only"
    terraform_monorepo_module_path     = "tf/ptn/example-repo"
  }

  assert {
    condition     = length(module.bami) == 0 && output.test_identity == null && output.test_group_contract == null
    error_message = "Publishing-only repositories must not provision a BAMI test identity."
  }
}

run "tagged_pool_publishes_only_general" {
  command = apply

  variables {
    bami_test_settings = merge(var.bami_test_settings, {
      test_subscription_ids = [
        for index, subscription in var.bami_test_settings.test_subscription_ids :
        index == 0 ? merge(subscription, { tag = "Azure Local" }) :
        index == 1 ? merge(subscription, { tag = "General" }) : subscription
      ]
    })
  }

  assert {
    condition = (
      length(var.bami_test_settings.test_subscription_ids) == 28 &&
      length(output.test_settings.test_subscription_ids) == 27 &&
      output.test_settings.test_subscription_ids[0].id == var.bami_test_settings.test_subscription_ids[1].id &&
      [for subscription in output.test_settings.test_subscription_ids : subscription.id] ==
      slice([for subscription in var.bami_test_settings.test_subscription_ids : subscription.id], 1, 28) &&
      alltrue([for subscription in output.test_settings.test_subscription_ids : length(keys(subscription)) == 2])
    )
    error_message = "Actions and Dependabot consumers must receive only the ordered General projection with the historical name/id shape."
  }
}

run "one_general_subscription_is_sufficient" {
  command = plan

  variables {
    bami_test_settings = merge(var.bami_test_settings, {
      test_subscription_ids = [for index, subscription in var.bami_test_settings.test_subscription_ids :
        merge(subscription, { tag = index == 27 ? "General" : "Azure Local" })
      ]
    })
  }

  assert {
    condition = (
      length(output.test_settings.test_subscription_ids) == 1 &&
      output.test_settings.test_subscription_ids[0].id == var.bami_test_settings.test_subscription_ids[27].id
    )
    error_message = "The default must be the first General entry, never the first unfiltered entry."
  }
}

run "fully_reserved_pool_is_rejected" {
  command = plan

  variables {
    bami_test_settings = merge(var.bami_test_settings, {
      test_subscription_ids = [for subscription in var.bami_test_settings.test_subscription_ids :
        merge(subscription, { tag = "Azure Local" })
      ]
    })
  }
  expect_failures = [var.bami_test_settings]
}

run "general_tag_is_case_sensitive" {
  command = plan

  variables {
    bami_test_settings = merge(var.bami_test_settings, {
      test_subscription_ids = [for subscription in var.bami_test_settings.test_subscription_ids :
        merge(subscription, { tag = "general" })
      ]
    })
  }
  expect_failures = [var.bami_test_settings]
}

run "null_tag_is_not_general" {
  command = plan

  variables {
    bami_test_settings = merge(var.bami_test_settings, {
      test_subscription_ids = [for subscription in var.bami_test_settings.test_subscription_ids :
        merge(subscription, { tag = null })
      ]
    })
  }
  expect_failures = [var.bami_test_settings]
}

run "blank_tag_is_rejected" {
  command = plan

  variables {
    bami_test_settings = merge(var.bami_test_settings, {
      test_subscription_ids = concat(
        [merge(var.bami_test_settings.test_subscription_ids[0], { tag = "" })],
        slice(var.bami_test_settings.test_subscription_ids, 1, 28)
      )
    })
  }
  expect_failures = [var.bami_test_settings]
}

run "untrimmed_tag_is_rejected" {
  command = plan

  variables {
    bami_test_settings = merge(var.bami_test_settings, {
      test_subscription_ids = concat(
        [merge(var.bami_test_settings.test_subscription_ids[0], { tag = "General " })],
        slice(var.bami_test_settings.test_subscription_ids, 1, 28)
      )
    })
  }
  expect_failures = [var.bami_test_settings]
}

run "control_character_tag_is_rejected" {
  command = plan

  variables {
    bami_test_settings = merge(var.bami_test_settings, {
      test_subscription_ids = concat(
        [merge(var.bami_test_settings.test_subscription_ids[0], { tag = "Azure\nLocal" })],
        slice(var.bami_test_settings.test_subscription_ids, 1, 28)
      )
    })
  }
  expect_failures = [var.bami_test_settings]
}

run "non_string_tag_is_rejected" {
  command = plan

  variables {
    bami_test_settings = merge(var.bami_test_settings, {
      test_subscription_ids = concat(
        [merge(var.bami_test_settings.test_subscription_ids[0], { tag = true })],
        slice(var.bami_test_settings.test_subscription_ids, 1, 28)
      )
    })
  }
  expect_failures = [var.bami_test_settings]
}

run "additional_pool_properties_are_rejected" {
  command = plan

  variables {
    bami_test_settings = merge(var.bami_test_settings, {
      test_subscription_ids = concat(
        [merge(var.bami_test_settings.test_subscription_ids[0], { tag = "Azure Local", extra = "unsupported" })],
        slice(var.bami_test_settings.test_subscription_ids, 1, 28)
      )
    })
  }
  expect_failures = [var.bami_test_settings]
}

run "tag_at_64_character_limit_is_accepted" {
  command = plan

  variables {
    bami_test_settings = merge(var.bami_test_settings, {
      test_subscription_ids = concat(
        [merge(var.bami_test_settings.test_subscription_ids[0], { tag = join("", [for i in range(64) : "A"]) })],
        slice(var.bami_test_settings.test_subscription_ids, 1, 28)
      )
    })
  }

  assert {
    condition     = length(output.test_settings.test_subscription_ids) == 27
    error_message = "A valid 64-character reserved tag must be accepted and excluded from the General projection."
  }
}

run "tag_over_64_characters_is_rejected" {
  command = plan

  variables {
    bami_test_settings = merge(var.bami_test_settings, {
      test_subscription_ids = concat(
        [merge(var.bami_test_settings.test_subscription_ids[0], { tag = join("", [for i in range(65) : "A"]) })],
        slice(var.bami_test_settings.test_subscription_ids, 1, 28)
      )
    })
  }
  expect_failures = [var.bami_test_settings]
}

run "invalid_tag_separators_are_rejected" {
  command = plan

  variables {
    bami_test_settings = merge(var.bami_test_settings, {
      test_subscription_ids = concat(
        [merge(var.bami_test_settings.test_subscription_ids[0], { tag = "Azure--Local" })],
        slice(var.bami_test_settings.test_subscription_ids, 1, 28)
      )
    })
  }
  expect_failures = [var.bami_test_settings]
}

run "miscased_tag_property_is_rejected" {
  command = plan

  variables {
    bami_test_settings = merge(var.bami_test_settings, {
      test_subscription_ids = concat(
        [merge(var.bami_test_settings.test_subscription_ids[0], { Tag = "Azure Local" })],
        slice(var.bami_test_settings.test_subscription_ids, 1, 28)
      )
    })
  }
  expect_failures = [var.bami_test_settings]
}
