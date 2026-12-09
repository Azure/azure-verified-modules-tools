variable "repository_creation_mode_enabled" {
  type        = bool
  description = "Whether we are running in repository creation mode."
  default     = false
}

variable "bami_test_settings" {
  type = object({
    tenant_id                    = string
    controller_client_id         = string
    bicep_client_id              = string
    admin_subscription_id        = string
    persistent_subscription_id   = string
    management_group_id          = string
    identity_resource_group_name = string
    test_subscription_ids        = any
  })
  description = "Complete BAMI configuration; the repository execution client ID is produced by this root, not supplied."
  default     = null

  validation {
    condition     = var.repository_creation_mode_enabled || var.bami_test_settings != null
    error_message = "Normal repository sync requires verified BAMI test settings. The legacy tenant is retired."
  }

  validation {
    condition = var.bami_test_settings == null ? true : try(
      alltrue([
        for id in [
          var.bami_test_settings.tenant_id,
          var.bami_test_settings.controller_client_id, var.bami_test_settings.bicep_client_id,
          var.bami_test_settings.admin_subscription_id, var.bami_test_settings.persistent_subscription_id
        ] : can(regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$", id)) && lower(id) != "00000000-0000-0000-0000-000000000000"
      ]) &&
      lower(var.bami_test_settings.controller_client_id) != lower(var.bami_test_settings.bicep_client_id) &&
      can(regex("^[a-zA-Z0-9-]{1,90}$", var.bami_test_settings.management_group_id)) &&
      can(regex("^[a-zA-Z0-9_.()-]{1,90}$", var.bami_test_settings.identity_resource_group_name)) &&
      !endswith(var.bami_test_settings.identity_resource_group_name, ".") &&
      lower(var.bami_test_settings.admin_subscription_id) != lower(var.bami_test_settings.persistent_subscription_id) &&
      !contains([for subscription in var.bami_test_settings.test_subscription_ids : lower(subscription.id)], lower(var.bami_test_settings.admin_subscription_id)) &&
      !contains([for subscription in var.bami_test_settings.test_subscription_ids : lower(subscription.id)], lower(var.bami_test_settings.persistent_subscription_id)) &&
      can(tolist(var.bami_test_settings.test_subscription_ids)) &&
      length(var.bami_test_settings.test_subscription_ids) == 28 &&
      length(distinct([for subscription in var.bami_test_settings.test_subscription_ids : lower(subscription.id)])) == 28 &&
      length(distinct([for subscription in var.bami_test_settings.test_subscription_ids : lower(subscription.name)])) == 28 &&
      alltrue([
        for subscription in var.bami_test_settings.test_subscription_ids :
        alltrue([for key in keys(subscription) : contains(["name", "id", "tag"], key)]) &&
        trimspace(subscription.name) != "" &&
        can(regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$", subscription.id)) &&
        lower(subscription.id) != "00000000-0000-0000-0000-000000000000" &&
        (!contains(keys(subscription), "tag") || try(
          subscription.tag == tostring(subscription.tag) &&
          length(subscription.tag) <= 64 &&
          can(regex("\\A[A-Za-z0-9]+(?:[ -][A-Za-z0-9]+)*\\z", subscription.tag)),
          false
        ))
      ]),
      false
    )
    error_message = "BAMI requires complete GUID settings, separate execution/controller identities, and 28 unique test subscriptions excluding the distinct administration and Persistent subscriptions. An optional string tag permits at most 64 alphanumeric characters separated by single spaces or hyphens."
  }

  validation {
    condition = var.bami_test_settings == null ? true : try(
      length([for subscription in var.bami_test_settings.test_subscription_ids : subscription if try(subscription.tag, "General") == "General"]) > 0,
      false
    )
    error_message = "The BAMI test pool must contain at least one General subscription for ordinary Terraform tests."
  }
}

variable "entra_group_names" {
  type        = set(string)
  description = "Accumulated configured Entra security group names for the dedicated repository identity."
  default     = []
}

variable "azure_local_environment_lock" {
  type = object({
    schemaVersion            = number
    storageAccountResourceId = string
    containerName            = string
    blobName                 = string
    fixtureResourceGroupId   = string
  })
  description = "Verified BRM Azure Local lock target. Present only for configured HCI/Azure Local repositories."
  default     = null
  nullable    = true

  validation {
    condition = var.azure_local_environment_lock == null ? true : (
      var.azure_local_environment_lock.schemaVersion == 1 &&
      can(regex(
        "^/subscriptions/[0-9a-fA-F-]{36}/resourceGroups/[^/]+/providers/Microsoft\\.Storage/storageAccounts/[a-z0-9]{3,24}$",
        var.azure_local_environment_lock.storageAccountResourceId
      )) &&
      can(regex(
        "^/subscriptions/[0-9a-fA-F-]{36}/resourceGroups/[^/]+$",
        var.azure_local_environment_lock.fixtureResourceGroupId
      )) &&
      can(regex("^[a-z0-9](?:[a-z0-9-]{1,61}[a-z0-9])$", var.azure_local_environment_lock.containerName)) &&
      !strcontains(var.azure_local_environment_lock.containerName, "--") &&
      var.azure_local_environment_lock.blobName == try(
        "avm-hci-${sha256(lower(regex(
          "^/subscriptions/([0-9a-fA-F-]{36})/resourceGroups/",
          var.azure_local_environment_lock.fixtureResourceGroupId
        )[0]))}",
        ""
      )
    )
    error_message = "The Azure Local lock must contain the exact BRM schema and canonical fixture subscription digest."
  }
}

variable "azure_local_environment_mode" {
  type        = string
  description = "Azure Local repository role. Consumer is implemented; lifecycle and migration retain the existing path pending module contracts."
  default     = null
  nullable    = true

  validation {
    condition = var.azure_local_environment_mode == null ? true : contains(
      ["consumer", "lifecycle", "migration"],
      var.azure_local_environment_mode
    )
    error_message = "The Azure Local environment mode must be consumer, lifecycle, or migration."
  }

  validation {
    condition     = (var.azure_local_environment_mode == null) == (var.azure_local_environment_lock == null)
    error_message = "The Azure Local lock and mode must be supplied together."
  }
}

variable "existing_identity" {
  type = object({
    name                = string
    resource_id         = string
    client_id           = string
    principal_id        = string
    federation_name_key = string
    manage_entra_groups = bool
  })
  description = "Optional bootstrap-owned test identity. Its resource, client, and principal evidence is supplied by BAMI rather than created by repository sync."
  default     = null
  nullable    = true
}

variable "subscription_vending_management_group_id" {
  type        = string
  description = "Optional subscription-vending management group injected only into the selected repository."
  default     = null
  nullable    = true

  validation {
    condition = var.subscription_vending_management_group_id == null ? true : (
      can(regex("^[a-zA-Z0-9_().-]{1,90}$", var.subscription_vending_management_group_id)) &&
      !endswith(var.subscription_vending_management_group_id, ".") &&
      var.subscription_vending_management_group_id != var.bami_test_settings.management_group_id
    )
    error_message = "The subscription-vending management group must be a distinct valid management-group name."
  }
}

variable "subscription_vending_billing_scope" {
  type        = string
  description = "Optional invoice-section billing scope injected only into the selected subscription-vending repository."
  default     = null
  nullable    = true

  validation {
    condition = var.subscription_vending_billing_scope == null ? true : can(
      regex("^/providers/Microsoft\\.Billing/billingAccounts/[A-Za-z0-9:_-]+/billingProfiles/[A-Za-z0-9_-]+/invoiceSections/[A-Za-z0-9_-]+$", var.subscription_vending_billing_scope)
    )
    error_message = "The subscription-vending billing scope must be an invoice-section resource ID."
  }
}

variable "github_repository_owner" {
  type        = string
  description = "Owner of the GitHub repositories."
  default     = "Azure"
}

variable "github_repository_name" {
  type        = string
  description = "Name of the GitHub repository."
}

variable "module_id" {
  type        = string
  description = "ID of the AVM (e.g. avm-ptn-alz-managment)"
}

variable "module_name" {
  type        = string
  description = "Description of the AVM (e.g. Azure Landing Zones Management Resources)"
}

variable "github_repository_pr_check_environment_name" {
  type        = string
  description = "Name of the environment used by the PR check job for OIDC, without required reviewers."
  default     = "pr-check"
}

variable "github_repository_integration_test_environment_name" {
  type        = string
  description = "Name of the approval-gated environment used by the integration test job."
  default     = "integration-test"
}

variable "github_repository_examples_test_environment_name" {
  type        = string
  description = "Name of the approval-gated e2e discovery environment, retained for legacy example test jobs."
  default     = "examples-test"
}

variable "github_repository_examples_test_execution_environment_name" {
  type        = string
  description = "Name of the approval-free e2e execution environment used after protected example discovery."
  default     = "examples-test-execution"
}

variable "github_repository_no_approval_environment_name" {
  type        = string
  description = "Name of the environment used by jobs that do not require approval (still required to satisfy the OIDC subject claim)."
  default     = "no-approval"
}

variable "terraform_monorepo_migration_state" {
  type        = string
  description = "Persistent publishing-only marker for repositories migrated to the Terraform monorepo."
  default     = null
  nullable    = true

  validation {
    condition     = var.terraform_monorepo_migration_state == null || var.terraform_monorepo_migration_state == "publishing-only"
    error_message = "The Terraform monorepo migration state must be null or publishing-only."
  }
}

variable "github_teams" {
  type = map(object({
    slug                         = string
    description                  = optional(string, "")
    repository_access_permission = optional(string, "none")
  }))
  description = <<DESCRIPTION
Map of GitHub teams to be created or managed.

- `slug`: The slug of the team.
- `repository_access_level`: The access level for the team on the repository, can be `push` or `maintain` (default is "none").
DESCRIPTION
}

variable "pull_request_bypass_teams" {
  type        = list(string)
  description = "GitHub team slugs allowed to bypass the main ruleset on pull requests."
  default     = []
}

variable "location" {
  type        = string
  description = "Location of the resources."
  default     = "eastus2"
}

variable "github_labels_source_path" {
  type        = string
  description = "Path to the standard GitHub labels JSON in the tools repository."
  default     = "../../labels/avm-standard-github-labels.json"
}

variable "is_protected_repo" {
  type        = bool
  description = "Whether the repository is protected and requires pull request approval."
  default     = true
}

variable "repository_sync_repository_id" {
  type        = string
  description = "Verified GitHub Actions repository ID for the tools repository; unused in repository creation mode."
  default     = null

  validation {
    condition     = var.repository_creation_mode_enabled || can(regex("^[1-9][0-9]*$", var.repository_sync_repository_id))
    error_message = "Normal sync requires the verified positive decimal GitHub ID of the tools repository."
  }
}

variable "github_job_workflow_path" {
  type        = string
  description = "Configured reusable workflow path, excluding its mutable Git reference, for module federation."
  default     = null

  validation {
    condition = (
      var.repository_creation_mode_enabled ||
      var.bami_test_settings == null ||
      can(regex("^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+/\\.github/workflows/[A-Za-z0-9][A-Za-z0-9_.-]*\\.ya?ml$", var.github_job_workflow_path))
    )
    error_message = "Normal repository sync requires a configured owner/repository/.github/workflows/name.yml reusable workflow path without a Git ref."
  }
}

variable "github_monorepo_repository_id" {
  type        = string
  description = "Optional Azure/avm numeric repository ID for module federation from the monorepo."
  default     = null
  nullable    = true

  validation {
    condition     = var.github_monorepo_repository_id == null || can(regex("^[1-9][0-9]*$", var.github_monorepo_repository_id))
    error_message = "The Azure/avm repository ID must be a positive decimal string."
  }
}

variable "github_monorepo_environment_names" {
  type        = set(string)
  description = "Azure/avm deployment environments that may execute this module identity through the Tools workflow."
  default     = []

  validation {
    condition = (
      length(var.github_monorepo_environment_names) == 0 ?
      var.github_monorepo_repository_id == null && var.github_monorepo_repository_name == null :
      var.github_monorepo_repository_id != null && var.github_monorepo_repository_name != null
    )
    error_message = "Supply the monorepo repository name and ID together with at least one environment, or omit all three."
  }
}

variable "github_monorepo_repository_name" {
  type        = string
  description = "Case-sensitive monorepo repository name for the immutable GitHub OIDC subject."
  default     = null
}

variable "github_avm_app_id" {
  type        = string
  description = "The GitHub App ID for the AVM."
  default     = "1049636"
}

variable "github_copilot_agent_firewall_allow_list_variable_name" {
  type        = string
  description = "The name of the variable in the GitHub repository that contains the Copilot Agent firewall allow list."
  default     = "COPILOT_AGENT_FIREWALL_ALLOW_LIST_ADDITIONS"
}

variable "github_copilot_agent_firewall_allow_list" {
  type        = list(string)
  description = "List of domains to allow for GitHub Copilot Agent firewall rules."
  default = [
    "hashicorp.com",
    "registry.opentofu.org",
    "registry.terraform.io",
  ]
}

variable "topics" {
  type        = list(string)
  description = <<DESCRIPTION
List of GitHub repository topics to apply to the repository. The list is set
authoritatively, so any topics not in this list will be removed from the
repository. The caller is expected to merge the global default topics with
any tier-specific topics before passing them in.
DESCRIPTION
  default     = []
}
