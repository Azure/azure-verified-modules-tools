module "bicep" {
  for_each = var.modules
  source   = "../../repository-sync/terraform/modules/azure"

  identity_name                       = local.identity_names[each.key]
  existing_identity                   = try(var.existing_identities[each.key], null)
  bicep_registry_federation_enabled   = true
  github_module_federation_enabled    = !contains(keys(var.pull_request_numbers), each.key)
  identity_resource_group_name        = var.bami_test_settings.identity_resource_group_name
  github_repository_owner             = "Azure"
  github_repository_name              = "bicep-registry-modules"
  github_repository_environment_names = ["avm-validation"]
  github_organization_id              = var.github_organization_id
  github_repository_id                = var.github_repository_id
  repository_sync_repository_id       = var.repository_sync_repository_id
  github_job_workflow_path            = var.github_job_workflow_path
  github_workflow_ref                 = "Azure/bicep-registry-modules/.github/workflows/${replace(each.key, "/", ".")}.yml@refs/heads/main"
  github_pull_request_numbers         = lookup(var.pull_request_numbers, each.key, [])
  location                            = var.location
  is_protected_repo                   = true
  entra_group_names                   = each.value
  expected_identity_context = {
    tenant_id            = var.bami_test_settings.tenant_id
    subscription_id      = var.bami_test_settings.admin_subscription_id
    controller_client_id = var.bami_test_settings.controller_client_id
    bicep_client_id      = var.bami_test_settings.bicep_client_id
  }
}

module "bicep_federation" {
  for_each = var.additional_federated_modules
  source   = "../../repository-sync/terraform/modules/azure"

  identity_name                = local.identity_names[each.value]
  identity_resource_group_name = var.bami_test_settings.identity_resource_group_name
  existing_identity = merge(var.existing_identities[each.value], {
    federation_name_key = "bicep-${substr(sha256(each.key), 0, 24)}"
    manage_entra_groups = false
  })
  github_repository_owner             = "Azure"
  github_repository_name              = "bicep-registry-modules"
  github_repository_environment_names = ["avm-validation"]
  github_organization_id              = var.github_organization_id
  github_repository_id                = var.github_repository_id
  repository_sync_repository_id       = var.repository_sync_repository_id
  github_job_workflow_path            = var.github_job_workflow_path
  github_workflow_ref                 = "Azure/bicep-registry-modules/.github/workflows/${replace(each.key, "/", ".")}.yml@refs/heads/main"
  location                            = var.location
  is_protected_repo                   = true
  entra_group_names                   = var.modules[each.key]
  expected_identity_context = {
    tenant_id            = var.bami_test_settings.tenant_id
    subscription_id      = var.bami_test_settings.admin_subscription_id
    controller_client_id = var.bami_test_settings.controller_client_id
    bicep_client_id      = var.bami_test_settings.bicep_client_id
  }
}
