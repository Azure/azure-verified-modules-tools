module "bami" {
  count  = var.repository_creation_mode_enabled || var.bami_test_settings == null ? 0 : 1
  source = "./modules/azure"

  providers = {
    azapi   = azapi
    azuread = azuread
  }

  github_repository_owner      = var.github_repository_owner
  github_repository_name       = var.github_repository_name
  github_organization_id       = module.github.organization_id
  github_repository_id         = module.github.repository_id
  identity_resource_group_name = var.bami_test_settings.identity_resource_group_name
  github_repository_environment_names = [
    var.github_repository_pr_check_environment_name,
    var.github_repository_integration_test_environment_name,
    var.github_repository_examples_test_execution_environment_name,
  ]
  github_monorepo_repository_id     = var.github_monorepo_repository_id
  github_monorepo_environment_names = var.github_monorepo_environment_names
  location                          = var.location
  github_job_workflow_path          = var.github_job_workflow_path
  repository_sync_repository_id     = var.repository_sync_repository_id
  is_protected_repo                 = var.is_protected_repo
  entra_group_names                 = var.entra_group_names
  existing_identity                 = var.existing_identity
  expected_identity_context = {
    tenant_id            = var.bami_test_settings.tenant_id
    subscription_id      = var.bami_test_settings.admin_subscription_id
    controller_client_id = var.bami_test_settings.controller_client_id
    bicep_client_id      = var.bami_test_settings.bicep_client_id
  }
}

module "github" {
  source = "./modules/github"

  repository_creation_mode_enabled                           = var.repository_creation_mode_enabled
  github_repository_owner                                    = var.github_repository_owner
  github_repository_name                                     = var.github_repository_name
  github_repository_pr_check_environment_name                = var.github_repository_pr_check_environment_name
  github_repository_integration_test_environment_name        = var.github_repository_integration_test_environment_name
  github_repository_examples_test_environment_name           = var.github_repository_examples_test_environment_name
  github_repository_examples_test_execution_environment_name = var.github_repository_examples_test_execution_environment_name
  github_repository_no_approval_environment_name             = var.github_repository_no_approval_environment_name
  terraform_monorepo_migration_state                         = var.terraform_monorepo_migration_state
  is_protected_repo                                          = var.is_protected_repo
  bypass_ruleset_for_approval_enabled                        = true
  github_teams                                               = var.github_teams
  pull_request_bypass_teams                                  = var.pull_request_bypass_teams
  github_avm_app_id                                          = var.github_avm_app_id
  labels                                                     = local.labels
  arm_client_id                                              = local.test_settings.client_id
  arm_tenant_id                                              = local.test_settings.tenant_id
  test_subscription_ids                                      = local.test_settings.test_subscription_ids
  azure_local_environment_lock                               = var.azure_local_environment_lock
  azure_local_environment_mode                               = var.azure_local_environment_mode
  module_id                                                  = var.module_id
  module_name                                                = var.module_name
  copilot_agent_firewall_allow_list                          = var.github_copilot_agent_firewall_allow_list
  copilot_agent_firewall_allow_list_variable_name            = var.github_copilot_agent_firewall_allow_list_variable_name
  topics                                                     = var.topics
  subscription_vending_management_group_id                   = var.subscription_vending_management_group_id
  subscription_vending_billing_scope                         = var.subscription_vending_billing_scope
}

import {
  id = var.github_repository_name
  to = module.github.github_repository.this
}

import {
  for_each = (
    var.module_id == "avm-ptn-example-repo" &&
    var.github_repository_owner == "Azure" &&
    var.github_repository_name == "terraform-azurerm-avm-ptn-example-repo" &&
    var.terraform_monorepo_migration_state == "publishing-only" &&
    var.github_monorepo_repository_id == "1480483029" &&
    toset(var.github_monorepo_environment_names) == toset(["tf-avm-ptn-example-repo"]) &&
    !var.repository_creation_mode_enabled && var.bami_test_settings != null && var.existing_identity == null
  ) ? var.example_cutover_federation_imports : {}
  id = each.value
  to = module.bami[0].azapi_resource.federated_credentials[each.key]
}
