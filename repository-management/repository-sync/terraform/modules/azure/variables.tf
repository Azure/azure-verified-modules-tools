variable "entra_group_names" {
  type        = set(string)
  description = "Configured group display names to resolve in this identity's tenant."
  default     = []

  validation {
    condition = alltrue([
      for name in var.entra_group_names :
      trimspace(name) != "" && name == trimspace(name) && !can(regex("[\\x00-\\x1f\\x7f]", name))
    ])
    error_message = "Entra group display names must be nonempty, trimmed strings without control characters."
  }
}

variable "expected_identity_context" {
  type = object({
    tenant_id            = string
    subscription_id      = string
    controller_client_id = string
    bicep_client_id      = optional(string)
  })
  description = "Expected BAMI tenant, identity subscription, and provisioning controller."
  nullable    = false

  validation {
    condition = (
      alltrue([
        for id in [
          var.expected_identity_context.tenant_id,
          var.expected_identity_context.subscription_id,
          var.expected_identity_context.controller_client_id
        ] : can(regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$", id)) && lower(id) != "00000000-0000-0000-0000-000000000000"
      ])
    )
    error_message = "BAMI provider context requires nonempty tenant, subscription, and controller GUIDs."
  }
}

variable "identity_resource_group_name" {
  type        = string
  description = "Name of the resource group to create the identities in."
}

variable "identity_name" {
  type        = string
  description = "Optional dedicated Bicep module identity name; Terraform names use id-test-terraform- and the repository stem with reserved windows replaced by w5s."
  default     = null

  validation {
    condition     = var.identity_name == null ? true : can(regex("^[A-Za-z0-9][A-Za-z0-9_-]{2,89}$", var.identity_name))
    error_message = "An explicit identity name must contain 3-90 letters, digits, underscores or hyphens."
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
  description = "Bootstrap-owned identity evidence. When set, the module reads this exact identity and manages only its configured federation and, when selected, individual Entra group edges."
  default     = null

  validation {
    condition     = var.existing_identity == null ? true : can(regex("^[A-Za-z0-9][A-Za-z0-9_-]{2,89}$", var.existing_identity.name))
    error_message = "Existing identity evidence must bind one valid UAMI, nonempty client/principal GUIDs, and federation names no longer than 120 characters."
  }
}

variable "github_workflow_ref" {
  type        = string
  description = "Optional exact trusted-main caller in this repository, matched by bounded repository and complete workflow-path subject clauses."
  default     = null

  validation {
    condition = var.github_workflow_ref == null ? true : (
      can(regex("^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+/\\.github/workflows/[A-Za-z0-9][A-Za-z0-9_.-]*\\.ya?ml@refs/heads/main$", var.github_workflow_ref)) &&
      startswith(var.github_workflow_ref, "${var.github_repository_owner}/${var.github_repository_name}/.github/workflows/") &&
      length("*:workflow_ref:${split("/.github/workflows/", var.github_workflow_ref)[0]}/.github/workflows/*") <= 128 &&
      length("*:workflow_ref:*/.github/workflows/${try(split("/.github/workflows/", var.github_workflow_ref)[1], "")}") <= 128
    )
    error_message = "The caller workflow must be an exact fully qualified trusted-main workflow in this repository; each subject comparand must be at most 128 characters."
  }
}

variable "github_module_federation_enabled" {
  type        = bool
  description = "Create the configured caller's trusted-main module federation credential."
  default     = true
  nullable    = false
}

variable "github_pull_request_numbers" {
  type        = set(string)
  description = "Same-repository pull request numbers allowed to call the exact module workflow."
  default     = []

  validation {
    condition = length(var.github_pull_request_numbers) == 0 || (
      var.bicep_registry_federation_enabled &&
      var.github_repository_owner == "Azure" &&
      var.github_repository_name == "bicep-registry-modules" &&
      var.github_repository_environment_names == toset(["avm-validation"]) &&
      !var.github_module_federation_enabled &&
      var.github_workflow_ref != null &&
      alltrue([
        for number in var.github_pull_request_numbers :
        can(regex("^[1-9][0-9]{0,9}$", number)) &&
        length("${local.federation_identity_name}-fic-m-avm-validation-pr-${number}") <= 120 &&
        length("*:workflow_ref:*/${replace(try(split("/.github/workflows/", var.github_workflow_ref)[1], ""), "@refs/heads/main", "@refs/pull/${number}/merge")}") <= 128
      ])
    )
    error_message = "Pull request federation is limited to the Bicep Registry avm-validation environment and exact workflow paths, with bounded PR IDs and Azure credential names."
  }
}

variable "bicep_registry_federation_enabled" {
  type        = bool
  description = "Add the registry's owner/repository/environment subject while retaining staged workflow-bound credentials."
  default     = false
  nullable    = false

  validation {
    condition = !var.bicep_registry_federation_enabled || (
      var.identity_name != null &&
      var.github_repository_owner == "Azure" &&
      var.github_repository_name == "bicep-registry-modules" &&
      var.github_repository_environment_names == toset(["avm-validation"]) &&
      can(regex("^[A-Za-z0-9][A-Za-z0-9_-]{2,119}$", "${local.owner_repo_name}-fic-r-avm-validation"))
    )
    error_message = "Registry federation requires a named Azure/bicep-registry-modules identity, only avm-validation, and a canonical credential name within 120 characters."
  }
}

variable "github_repository_owner" {
  type        = string
  description = "Owner of the GitHub repositories."
}

variable "github_repository_name" {
  type        = string
  description = "Name of the GitHub repository."

  validation {
    condition = var.identity_name != null ? true : (
      length("id-test-terraform-${replace(trimprefix(lower(var.github_repository_name), "terraform-"), "windows", "w5s")}") <= 90 &&
      can(regex("^terraform-(azure|azurerm|azapi)-avm-(res|ptn|utl)-[a-z0-9]+(-[a-z0-9]+)*$", lower(var.github_repository_name)))
    )
    error_message = "Default test identity naming requires an AVM Terraform repository whose complete identity name fits the repository's 90-character limit."
  }
}

variable "github_repository_environment_names" {
  type        = set(string)
  description = "Names of the GitHub environments to create federated identity credentials for. The OIDC subject claim uses the `context` claim, which expands to `environment:<name>` for env-gated jobs, so one credential is created per environment."

  validation {
    condition = alltrue([
      for name in var.github_repository_environment_names :
      can(regex("^[A-Za-z0-9][A-Za-z0-9_-]{2,119}$",
        "${local.owner_repo_name}-fic-m-${name}"
      )) &&
      length("repository_owner_id:${var.github_organization_id}:repository_id:${var.github_repository_id}:environment:${name}:*") <= 128
    ])
    error_message = "Environment suffixes must keep canonical federated credential names within 120 characters and subject comparands within 128 characters."
  }
}

variable "github_monorepo_repository_id" {
  type        = string
  description = "Optional Azure/avm numeric repository ID for module federation."
  default     = null
  nullable    = true
}

variable "github_monorepo_repository_name" {
  type        = string
  description = "Case-sensitive monorepo repository name for the immutable GitHub OIDC subject."
  default     = null

  validation {
    condition     = var.github_monorepo_repository_name == null || can(regex("^[A-Za-z0-9_.-]+$", var.github_monorepo_repository_name))
    error_message = "The monorepo repository name must be an unqualified GitHub repository name."
  }
}

variable "github_monorepo_environment_names" {
  type        = set(string)
  description = "Stable credential suffixes (formerly environment names) for the shared Azure/avm validation environment."
  default     = []

  validation {
    condition = (
      length(var.github_monorepo_environment_names) == 0 ?
      var.github_monorepo_repository_id == null && var.github_monorepo_repository_name == null :
      var.github_monorepo_repository_id != null && var.github_monorepo_repository_name != null
    )
    error_message = "Supply the monorepo repository name and ID together with at least one credential suffix, or omit all three."
  }

  validation {
    condition = alltrue([
      for name in var.github_monorepo_environment_names :
      can(regex("^[A-Za-z0-9][A-Za-z0-9_-]{2,119}$",
        "${local.owner_repo_name}-fic-mm-${name}"
      )) &&
      try(length("${local.monorepo_subject_prefix}:environment:avm-validation") <= 128, false)
    ])
    error_message = "Monorepo credential suffixes must keep canonical federated credential names and subject comparands within platform limits."
  }
}

variable "location" {
  type        = string
  description = "Location of the resources."
}

variable "is_protected_repo" {
  type        = bool
  description = "Whether the repository is protected and requires pull request approval."
}

variable "github_job_workflow_path" {
  type        = string
  description = "Configured reusable workflow path, excluding its mutable Git reference, used for module federation."

  validation {
    condition = (
      can(regex("^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+/\\.github/workflows/[A-Za-z0-9][A-Za-z0-9_.-]*\\.ya?ml$", var.github_job_workflow_path)) &&
      length("${var.github_job_workflow_path}@*") <= 128
    )
    error_message = "The reusable workflow path must be owner/repository/.github/workflows/name.yml with no Git ref, expression, tag, or commit SHA, and its claims expression comparand must be at most 128 characters."
  }
}

variable "github_organization_id" {
  type        = string
  description = "ID of the GitHub organization."
}

variable "github_repository_id" {
  type        = string
  description = "ID of the GitHub repository."
}

variable "repository_sync_repository_id" {
  type        = string
  description = "Verified numeric ID of the tools repository running repository sync."

  validation {
    condition     = can(regex("^[1-9][0-9]*$", var.repository_sync_repository_id))
    error_message = "repository_sync_repository_id must be a positive decimal GitHub repository ID."
  }
}
