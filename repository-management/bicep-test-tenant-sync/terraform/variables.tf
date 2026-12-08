variable "modules" {
  type        = map(set(string))
  description = "Canonical root module paths and their accumulated Entra group display names."

  validation {
    condition = length(var.modules) > 0 && alltrue([
      for path, groups in var.modules :
      can(regex("^avm/(res|ptn|utl)/[a-z0-9]+(-[a-z0-9]+)*/[a-z0-9]+(-[a-z0-9]+)*$", path)) && length(path) <= 68
    ])
    error_message = "Identity discovery must contain canonical root Bicep module paths of at most 68 characters."
  }

  validation {
    condition     = length(distinct([for path in keys(var.modules) : replace(path, "/", "-")])) == length(var.modules)
    error_message = "Root module paths must produce unique identity names; ambiguous flattened paths cannot be provisioned."
  }
}

variable "existing_identities" {
  type = map(object({
    name                = string
    resource_id         = string
    client_id           = string
    principal_id        = string
    federation_name_key = string
    manage_entra_groups = bool
  }))
  description = "Bootstrap-owned identity evidence keyed by canonical Bicep root module path."
  default     = {}
}

variable "additional_federated_modules" {
  type        = map(string)
  description = "Additional trusted-main Bicep modules keyed by consumer path, with their bootstrap identity owner path as the value."
  default     = {}

  validation {
    condition = alltrue([
      for consumer, owner in var.additional_federated_modules :
      contains(keys(var.modules), consumer) &&
      contains(keys(var.modules), owner) &&
      !contains(keys(var.pull_request_numbers), owner) &&
      !contains(keys(var.pull_request_numbers), consumer) &&
      !contains(keys(var.existing_identities), consumer) &&
      try(var.existing_identities[owner].manage_entra_groups, false)
    ])
    error_message = "Additional federation connects only previously unbound main modules to a configured existing identity group owner."
  }
}

variable "pull_request_numbers" {
  type        = map(set(string))
  description = "Open same-repository pull requests that add each preview module."
  default     = {}

  validation {
    condition = alltrue([
      for path, numbers in var.pull_request_numbers :
      contains(keys(var.modules), path) &&
      length(numbers) > 0 &&
      alltrue([for number in numbers : can(regex("^[1-9][0-9]{0,9}$", number))])
    ])
    error_message = "Preview module metadata must reference configured modules and contain valid open pull request numbers."
  }
}

variable "bami_test_settings" {
  type = object({
    tenant_id                    = string
    controller_client_id         = string
    bicep_client_id              = string
    admin_subscription_id        = string
    identity_resource_group_name = string
  })
  description = "Validated BAMI provisioning context, including the retained shared Bicep identity."
}

variable "github_repository_id" {
  type        = string
  description = "Verified immutable ID of Azure/bicep-registry-modules."
}

variable "github_organization_id" {
  type        = string
  description = "Verified immutable ID of the Azure GitHub organization."
}

variable "repository_sync_repository_id" {
  type        = string
  description = "Verified immutable ID of the Tools repository."
}

variable "github_job_workflow_path" {
  type        = string
  description = "Configured Bicep reusable workflow path, excluding its mutable Git reference."

  validation {
    condition     = can(regex("^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+/\\.github/workflows/[A-Za-z0-9][A-Za-z0-9_.-]*\\.ya?ml$", var.github_job_workflow_path))
    error_message = "The Bicep reusable workflow path must be owner/repository/.github/workflows/name.yml with no Git ref."
  }
}

variable "location" {
  type        = string
  description = "Region for dedicated Bicep module identities."
  default     = "eastus2"
}
