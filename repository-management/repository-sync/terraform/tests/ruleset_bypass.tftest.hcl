mock_provider "github" {}

override_data {
  target = data.github_organization.this
  values = {
    id = "6844498"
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
  labels                                                     = {}
  is_protected_repo                                          = true
  bypass_ruleset_for_approval_enabled                        = true
  github_avm_app_id                                          = "1049636"
  copilot_agent_firewall_allow_list_variable_name            = "COPILOT_AGENT_FIREWALL_ALLOW_LIST_ADDITIONS"
  copilot_agent_firewall_allow_list                          = []
}

run "default_bypass_remains_app_only" {
  command = plan

  module {
    source = "./modules/github"
  }

  variables {
    github_teams              = {}
    pull_request_bypass_teams = []
  }

  assert {
    condition = (
      length(github_repository_ruleset.main[0].bypass_actors) == 1 &&
      github_repository_ruleset.main[0].bypass_actors[0].actor_type == "Integration" &&
      github_repository_ruleset.main[0].bypass_actors[0].actor_id == tonumber(var.github_avm_app_id) &&
      github_repository_ruleset.main[0].bypass_actors[0].bypass_mode == "pull_request"
    )
    error_message = "Without configured teams, only the App may bypass the main ruleset on pull requests."
  }

  assert {
    condition = (
      !github_repository_ruleset.main[0].rules[0].update &&
      length(github_repository_ruleset.publishing_default_history) == 0 &&
      length(github_repository_ruleset.publishing_staging) == 0 &&
      toset(github_repository_ruleset.main[0].conditions[0].ref_name[0].include) == toset(["~DEFAULT_BRANCH"]) &&
      github_repository_ruleset.main[0].rules[0].pull_request[0].require_code_owner_review &&
      one(github_repository_ruleset.main[0].rules[0].required_status_checks[0].required_check).context == "run managed workflow / Report check status"
    )
    error_message = "Unmigrated repositories must still use the managed PR and required-check rules, not App-only writes."
  }
}

run "configured_teams_bypass_pull_requests_only" {
  command = plan

  module {
    source = "./modules/github"
  }

  variables {
    github_teams = {
      "azure-verified-modules-engineering-owners" = {
        slug                         = "azure-verified-modules-engineering-owners"
        repository_access_permission = "push"
      }
      "another-owners" = {
        slug                         = "another-owners"
        repository_access_permission = "push"
      }
      "maintainers" = {
        slug                         = "maintainers"
        repository_access_permission = "maintain"
      }
      "admins" = {
        slug                         = "admins"
        repository_access_permission = "admin"
      }
      "readers" = {
        slug                         = "readers"
        repository_access_permission = "pull"
      }
    }
    pull_request_bypass_teams = ["azure-verified-modules-engineering-owners", "another-owners"]
  }

  override_data {
    target = data.github_team.this["azure-verified-modules-engineering-owners"]
    values = {
      id = "501"
    }
  }

  override_data {
    target = data.github_team.this["another-owners"]
    values = {
      id = "502"
    }
  }

  assert {
    condition = (
      github_team_repository.this["azure-verified-modules-engineering-owners"].permission == "push" &&
      github_team_repository.this["maintainers"].permission == "maintain" &&
      github_team_repository.this["admins"].permission == "admin" &&
      github_team_repository.this["readers"].permission == "pull"
    )
    error_message = "The legacy module retains its configured team access."
  }

  assert {
    condition = (
      length(github_repository_ruleset.main[0].bypass_actors) == 3 &&
      length([for actor in github_repository_ruleset.main[0].bypass_actors : actor if actor.actor_type == "Integration" && actor.actor_id == tonumber(var.github_avm_app_id)]) == 1 &&
      length([for actor in github_repository_ruleset.main[0].bypass_actors : actor if actor.actor_type == "Team"]) == 2 &&
      contains([for actor in github_repository_ruleset.main[0].bypass_actors : actor.actor_id if actor.actor_type == "Team"], 501) &&
      contains([for actor in github_repository_ruleset.main[0].bypass_actors : actor.actor_id if actor.actor_type == "Team"], 502) &&
      alltrue([for actor in github_repository_ruleset.main[0].bypass_actors : actor.bypass_mode == "pull_request"])
    )
    error_message = "Only the App and the two configured team IDs may bypass the main ruleset, and only on pull requests."
  }

  assert {
    condition = (
      length(github_repository_ruleset.tag_prevent_v1_plus[0].bypass_actors) == 1 &&
      github_repository_ruleset.tag_prevent_v1_plus[0].bypass_actors[0].actor_type == "Team" &&
      github_repository_ruleset.tag_prevent_v1_plus[0].bypass_actors[0].actor_id == 501 &&
      github_repository_ruleset.tag_prevent_v1_plus[0].bypass_actors[0].bypass_mode == "always" &&
      length(github_repository_ruleset.tag_deny_non_v[0].bypass_actors) == 0 &&
      length(github_repository_ruleset.tag_prevent_delete_version_tags[0].bypass_actors) == 0
    )
    error_message = "Only engineering owners may bypass v1+ tag creation; neither other teams nor the App may bypass it, and tag-format and immutability rules must have no bypass."
  }
}

run "publishing_only_restricts_branch_and_tag_writes_and_preserves_immutability" {
  command = plan

  module {
    source = "./modules/github"
  }

  variables {
    terraform_monorepo_migration_state  = "publishing-only"
    bypass_ruleset_for_approval_enabled = false
    github_teams = {
      "azure-verified-modules-engineering-owners" = {
        slug                         = "azure-verified-modules-engineering-owners"
        repository_access_permission = "push"
      }
      "maintainers" = {
        slug                         = "maintainers"
        repository_access_permission = "maintain"
      }
      "admins" = {
        slug                         = "admins"
        repository_access_permission = "admin"
      }
      "readers" = {
        slug                         = "readers"
        repository_access_permission = "pull"
      }
    }
    pull_request_bypass_teams = ["azure-verified-modules-engineering-owners"]
  }

  override_data {
    target = data.github_team.this["azure-verified-modules-engineering-owners"]
    values = {
      id = "501"
    }
  }

  assert {
    condition = (
      github_team_repository.this["azure-verified-modules-engineering-owners"].permission == "triage" &&
      github_team_repository.this["maintainers"].permission == "triage" &&
      github_team_repository.this["admins"].permission == "triage" &&
      github_team_repository.this["readers"].permission == "pull"
    )
    error_message = "Publishing-only mode must downgrade legacy writer roles to triage without promoting read access."
  }

  assert {
    condition = (
      length(github_repository_ruleset.main[0].bypass_actors) == 1 &&
      github_repository_ruleset.main[0].bypass_actors[0].actor_type == "Integration" &&
      github_repository_ruleset.main[0].bypass_actors[0].actor_id == tonumber(var.github_avm_app_id) &&
      github_repository_ruleset.main[0].bypass_actors[0].bypass_mode == "always" &&
      toset(github_repository_ruleset.main[0].conditions[0].ref_name[0].include) == toset(["~ALL"]) &&
      github_repository_ruleset.main[0].rules[0].creation &&
      github_repository_ruleset.main[0].rules[0].update &&
      github_repository_ruleset.main[0].rules[0].deletion &&
      length(github_repository_ruleset.main[0].rules[0].pull_request) == 0 &&
      length(github_repository_ruleset.main[0].rules[0].required_status_checks) == 0
    )
    error_message = "Publishing-only mode must grant direct bypass only to the App and remove legacy team bypasses."
  }

  assert {
    condition = (
      one(github_repository_ruleset.publishing_default_history).enforcement == "active" &&
      length(one(github_repository_ruleset.publishing_default_history).bypass_actors) == 0 &&
      toset(one(github_repository_ruleset.publishing_default_history).conditions[0].ref_name[0].include) == toset(["~DEFAULT_BRANCH"]) &&
      one(github_repository_ruleset.publishing_default_history).rules[0].deletion &&
      one(github_repository_ruleset.publishing_default_history).rules[0].non_fast_forward &&
      !coalesce(one(github_repository_ruleset.publishing_default_history).rules[0].update, false) &&
      one(github_repository_ruleset.publishing_staging).enforcement == "active" &&
      length(one(github_repository_ruleset.publishing_staging).bypass_actors) == 0 &&
      toset(one(github_repository_ruleset.publishing_staging).conditions[0].ref_name[0].include) == toset(["refs/heads/avm-publisher/staging/*"]) &&
      one(github_repository_ruleset.publishing_staging).rules[0].update &&
      !coalesce(one(github_repository_ruleset.publishing_staging).rules[0].creation, false) &&
      !coalesce(one(github_repository_ruleset.publishing_staging).rules[0].deletion, false)
    )
    error_message = "Even the App must not rewind or delete default, or update a staging ref; App creation, staging cleanup and default fast-forwards must remain possible."
  }

  assert {
    condition = (
      length(github_repository_ruleset.tag_prevent_v1_plus[0].bypass_actors) == 1 &&
      github_repository_ruleset.tag_prevent_v1_plus[0].bypass_actors[0].actor_type == "Integration" &&
      github_repository_ruleset.tag_prevent_v1_plus[0].bypass_actors[0].actor_id == tonumber(var.github_avm_app_id) &&
      github_repository_ruleset.tag_prevent_v1_plus[0].bypass_actors[0].bypass_mode == "always" &&
      github_repository_ruleset.tag_prevent_v1_plus[0].rules[0].creation &&
      toset(github_repository_ruleset.tag_prevent_v1_plus[0].conditions[0].ref_name[0].include) == toset(["refs/tags/v[0-9]*.[0-9]*.[0-9]*"]) &&
      length(github_repository_ruleset.tag_prevent_v1_plus[0].conditions[0].ref_name[0].exclude) == 0 &&
      length(github_repository_ruleset.tag_deny_non_v[0].bypass_actors) == 0
    )
    error_message = "Only the App can create version tags, including v0, and no one can create non-version tags."
  }

  assert {
    condition = (
      github_repository_ruleset.tag_prevent_delete_version_tags[0].rules[0].update &&
      github_repository_ruleset.tag_prevent_delete_version_tags[0].rules[0].deletion &&
      toset(github_repository_ruleset.tag_prevent_delete_version_tags[0].conditions[0].ref_name[0].include) == toset(["~ALL"]) &&
      length(github_repository_ruleset.tag_prevent_delete_version_tags[0].bypass_actors) == 0
    )
    error_message = "No actor can update or delete any existing tag in publishing-only mode."
  }
}

run "version_tags_remain_pre_v1_and_immutable" {
  command = plan

  module {
    source = "./modules/github"
  }

  variables {
    github_teams              = {}
    pull_request_bypass_teams = []
  }

  assert {
    condition = (
      github_repository_ruleset.tag_deny_non_v[0].target == "tag" &&
      github_repository_ruleset.tag_deny_non_v[0].enforcement == "active" &&
      github_repository_ruleset.tag_deny_non_v[0].rules[0].creation &&
      github_repository_ruleset.tag_deny_non_v[0].rules[0].update &&
      toset(github_repository_ruleset.tag_deny_non_v[0].conditions[0].ref_name[0].include) == toset(["~ALL"]) &&
      toset(github_repository_ruleset.tag_deny_non_v[0].conditions[0].ref_name[0].exclude) == toset(["refs/tags/v[0-9]*.[0-9]*.[0-9]*"]) &&
      length(github_repository_ruleset.tag_deny_non_v[0].bypass_actors) == 0
    )
    error_message = "Non-version tag creation and updates must remain denied without bypass."
  }

  assert {
    condition = (
      github_repository_ruleset.tag_prevent_v1_plus[0].target == "tag" &&
      github_repository_ruleset.tag_prevent_v1_plus[0].enforcement == "active" &&
      github_repository_ruleset.tag_prevent_v1_plus[0].rules[0].creation &&
      toset(github_repository_ruleset.tag_prevent_v1_plus[0].conditions[0].ref_name[0].include) == toset(["refs/tags/v[0-9]*.[0-9]*.[0-9]*"]) &&
      toset(github_repository_ruleset.tag_prevent_v1_plus[0].conditions[0].ref_name[0].exclude) == toset(["refs/tags/v0.[0-9]*.[0-9]*"]) &&
      length(github_repository_ruleset.tag_prevent_v1_plus[0].bypass_actors) == 0
    )
    error_message = "Without engineering owners configured, v1+ tag creation must be denied without bypass while v0 tags remain allowed."
  }

  assert {
    condition = (
      github_repository_ruleset.tag_prevent_delete_version_tags[0].target == "tag" &&
      github_repository_ruleset.tag_prevent_delete_version_tags[0].enforcement == "active" &&
      github_repository_ruleset.tag_prevent_delete_version_tags[0].rules[0].update &&
      github_repository_ruleset.tag_prevent_delete_version_tags[0].rules[0].deletion &&
      github_repository_ruleset.tag_prevent_delete_version_tags[0].rules[0].non_fast_forward &&
      toset(github_repository_ruleset.tag_prevent_delete_version_tags[0].conditions[0].ref_name[0].include) == toset(["refs/tags/v[0-9]*.[0-9]*.[0-9]*"]) &&
      length(github_repository_ruleset.tag_prevent_delete_version_tags[0].conditions[0].ref_name[0].exclude) == 0 &&
      length(github_repository_ruleset.tag_prevent_delete_version_tags[0].bypass_actors) == 0
    )
    error_message = "All existing version tags, including v1 and later tags, must remain protected against updates and deletion without bypass."
  }
}

run "creation_mode_omits_tag_rulesets" {
  command = plan

  module {
    source = "./modules/github"
  }

  variables {
    repository_creation_mode_enabled = true
    github_teams                     = {}
    pull_request_bypass_teams        = []
  }

  assert {
    condition = (
      length(github_repository_ruleset.tag_deny_non_v) == 0 &&
      length(github_repository_ruleset.tag_prevent_v1_plus) == 0 &&
      length(github_repository_ruleset.tag_prevent_delete_version_tags) == 0
    )
    error_message = "Repository creation mode must continue to omit tag rulesets."
  }
}
