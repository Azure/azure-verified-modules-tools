resource "github_actions_variable" "copilot_firewall_allow_list" {
  count         = local.publishing_only ? 0 : 1
  variable_name = var.copilot_agent_firewall_allow_list_variable_name
  repository    = github_repository.this.name
  value         = join(",", var.copilot_agent_firewall_allow_list)
}

moved {
  from = github_actions_variable.copilot_firewall_allow_list
  to   = github_actions_variable.copilot_firewall_allow_list[0]
}

resource "github_actions_variable" "arm_tenant_id" {
  count         = local.publish_test_settings ? 1 : 0
  repository    = github_repository.this.name
  variable_name = "ARM_TENANT_ID"
  value         = var.arm_tenant_id
}

resource "github_actions_variable" "arm_client_id" {
  count         = local.publish_test_settings ? 1 : 0
  repository    = github_repository.this.name
  variable_name = "ARM_CLIENT_ID"
  value         = var.arm_client_id
}

resource "github_actions_variable" "test_subscription_ids" {
  count         = local.publish_test_settings ? 1 : 0
  repository    = github_repository.this.name
  variable_name = "TEST_SUBSCRIPTION_IDS"
  value         = jsonencode(var.test_subscription_ids)
}

resource "github_actions_variable" "terraform_monorepo_migration" {
  count         = var.terraform_monorepo_migration_state == null ? 0 : 1
  repository    = github_repository.this.name
  variable_name = "AVM_TERRAFORM_MONOREPO_MIGRATION"
  value         = var.terraform_monorepo_migration_state
}

resource "github_actions_variable" "azure_local_environment_lock" {
  count         = var.azure_local_environment_lock == null ? 0 : 1
  repository    = github_repository.this.name
  variable_name = "AVM_AZURE_LOCAL_ENVIRONMENT_LOCK"
  value         = jsonencode(var.azure_local_environment_lock)
}

resource "github_actions_variable" "azure_local_environment_mode" {
  count         = var.azure_local_environment_mode == null ? 0 : 1
  repository    = github_repository.this.name
  variable_name = "AVM_AZURE_LOCAL_ENVIRONMENT_MODE"
  value         = var.azure_local_environment_mode
}
