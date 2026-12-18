# Keep the historical module address in the Bicep state.
module "bicep" {
  for_each = var.modules
  source   = "../../repository-sync/terraform/modules/azure"

  identity_name                       = local.identity_names[each.key]
  existing_identity                   = try(var.existing_identities[each.key], null)
  bicep_registry_federation_enabled   = !local.terraform_monorepo && try(var.existing_identities[each.key].manage_entra_groups, true)
  validation_federation_enabled       = !local.terraform_monorepo
  github_module_federation_enabled    = false
  identity_resource_group_name        = var.bami_test_settings.identity_resource_group_name
  github_repository_owner             = "Azure"
  github_repository_name              = var.github_repository_name
  github_repository_environment_names = ["avm-validation"]
  github_monorepo_environment_names   = local.terraform_monorepo ? ["avm-validation"] : []
  github_monorepo_repository_id       = local.terraform_monorepo ? var.github_repository_id : null
  github_monorepo_repository_name     = local.terraform_monorepo ? var.github_repository_name : null
  github_organization_id              = var.github_organization_id
  github_repository_id                = var.github_repository_id
  repository_sync_repository_id       = var.repository_sync_repository_id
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
