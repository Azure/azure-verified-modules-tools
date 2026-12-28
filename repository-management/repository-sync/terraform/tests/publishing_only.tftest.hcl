mock_provider "github" {}

override_data {
  target = data.github_organization.this
  values = {
    id = "6844498"
  }
}

override_data {
  target = data.github_team.this["azure-verified-modules-engineering-owners"]
  values = {
    id = "501"
  }
}

override_resource {
  target = github_repository.this
  values = {
    id      = "terraform-azurerm-avm-ptn-example-repo"
    name    = "terraform-azurerm-avm-ptn-example-repo"
    repo_id = 1234
  }
}

variables {
  repository_creation_mode_enabled                           = false
  arm_client_id                                              = "20000000-0000-4000-8000-000000000001"
  arm_tenant_id                                              = "20000000-0000-4000-8000-000000000002"
  test_subscription_ids                                      = []
  github_repository_owner                                    = "Azure"
  github_repository_name                                     = "terraform-azurerm-avm-ptn-example-repo"
  module_id                                                  = "avm-ptn-example-repo"
  module_name                                                = "Example"
  github_repository_pr_check_environment_name                = "pr-check"
  github_repository_integration_test_environment_name        = "integration-test"
  github_repository_examples_test_environment_name           = "examples-test"
  github_repository_examples_test_execution_environment_name = "examples-test-execution"
  github_repository_no_approval_environment_name             = "no-approval"
  pull_request_bypass_teams                                  = []
  is_protected_repo                                          = true
  bypass_ruleset_for_approval_enabled                        = true
  github_avm_app_id                                          = "1049636"
  copilot_agent_firewall_allow_list_variable_name            = "COPILOT_AGENT_FIREWALL_ALLOW_LIST_ADDITIONS"
  copilot_agent_firewall_allow_list                          = ["copilot-proxy.example.invalid"]
  labels = {
    bug = {
      name        = "bug"
      color       = "d73a4a"
      description = "Something is not working"
    }
  }
  github_teams = {
    "azure-verified-modules-engineering-owners" = {
      slug                         = "azure-verified-modules-engineering-owners"
      repository_access_permission = "push"
    }
    module-owners = {
      slug                         = "module-owners"
      repository_access_permission = "maintain"
    }
    module-contributors = {
      slug                         = "module-contributors"
      repository_access_permission = "push"
    }
    module-readers = {
      slug                         = "module-readers"
      repository_access_permission = "pull"
    }
  }
}

run "legacy_configuration_is_unchanged" {
  command = plan

  module {
    source = "./modules/github"
  }

  assert {
    condition = (
      github_repository.this.has_issues &&
      github_repository.this.description == "Terraform Azure Verified Pattern Module for Example" &&
      github_repository.this.homepage_url == "https://registry.terraform.io/modules/Azure/avm-ptn-example-repo" &&
      length(github_repository_environment.approval) == 4 &&
      length(github_repository_environment.no_approval) == 1 &&
      length(github_actions_variable.copilot_firewall_allow_list) == 1 &&
      length(github_actions_repository_oidc_subject_claim_customization_template.this) == 1 &&
      length(github_repository_dependabot_security_updates.this) == 1 &&
      length(github_repository_vulnerability_alerts.this) == 1 &&
      length(github_issue_label.this) == 1 &&
      length(github_team_repository.this) == 4
    )
    error_message = "Non-publishing-only repositories must retain their current settings and managed resources."
  }

  assert {
    condition = (
      length(github_repository_ruleset.main) == 1 &&
      length(github_repository_ruleset.publishing_default_history) == 0 &&
      length(github_repository_ruleset.tag_deny_non_v) == 1 &&
      length(github_repository_ruleset.tag_prevent_v1_plus) == 1 &&
      length(github_repository_ruleset.tag_prevent_delete_version_tags) == 1
    )
    error_message = "Non-publishing-only repositories must retain the existing four rulesets."
  }
}

run "publishing_only_retires_nonpublication_resources" {
  command = plan

  module {
    source = "./modules/github"
  }

  variables {
    module_name                        = "Example "
    terraform_monorepo_migration_state = "publishing-only"
    terraform_monorepo_module_path     = "tf/ptn/example-repo"
  }

  assert {
    condition = (
      !github_repository.this.has_issues &&
      github_repository.this.description == "Terraform Azure Verified Pattern Module for Example Source: https://github.com/Azure/avm/tree/main/tf/ptn/example-repo" &&
      github_repository.this.homepage_url == "https://registry.terraform.io/modules/Azure/avm-ptn-example-repo" &&
      length(github_repository_environment.approval) == 0 &&
      length(github_repository_environment.no_approval) == 0 &&
      length(github_actions_variable.copilot_firewall_allow_list) == 0 &&
      length(github_actions_repository_oidc_subject_claim_customization_template.this) == 0 &&
      length(github_repository_dependabot_security_updates.this) == 0 &&
      length(github_repository_vulnerability_alerts.this) == 1 &&
      length(github_issue_label.this) == 0 &&
      length(github_team_repository.this) == 1 &&
      contains(keys(github_team_repository.this), "azure-verified-modules-engineering-owners")
    )
    error_message = "Publishing-only mode must retain only publication identity, controls, vulnerability alerts, and engineering-owner access."
  }

  assert {
    condition = (
      length(github_repository_ruleset.main) == 1 &&
      length(github_repository_ruleset.publishing_default_history) == 1 &&
      length(github_repository_ruleset.tag_deny_non_v) == 0 &&
      length(github_repository_ruleset.tag_prevent_v1_plus) == 1 &&
      length(github_repository_ruleset.tag_prevent_delete_version_tags) == 1 &&
      length(github_actions_variable.terraform_monorepo_migration) == 1 &&
      github_actions_variable.terraform_monorepo_migration[0].value == "publishing-only"
    )
    error_message = "Publishing-only mode must leave exactly four publication rulesets and its migration marker."
  }
}

run "publishing_only_keeps_the_old_description_when_source_exceeds_the_cap" {
  command = plan

  module {
    source = "./modules/github"
  }

  variables {
    module_name                        = join("", [for i in range(400) : "x"])
    terraform_monorepo_migration_state = "publishing-only"
    terraform_monorepo_module_path     = "tf/ptn/example-repo"
  }

  assert {
    condition = (
      length(github_repository.this.description) == 350 &&
      github_repository.this.description ==
      substr("Terraform Azure Verified Pattern Module for ${var.module_name}", 0, 350) &&
      !strcontains(github_repository.this.description, " Source:")
    )
    error_message = "Publishing-only mode must retain the capped legacy description when the source suffix exceeds 350 characters."
  }
}
