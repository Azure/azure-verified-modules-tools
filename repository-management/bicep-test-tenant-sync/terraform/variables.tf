variable "modules" {
  type        = map(set(string))
  description = "Canonical root module paths and their accumulated Entra group display names."

  validation {
    condition = length(var.modules) > 0 && alltrue([
      for path, groups in var.modules :
      var.github_repository_name == "avm" ?
      can(regex("^tf/(res/[a-z0-9]+(-[a-z0-9]+)*/|(ptn|utl)/)[a-z0-9]+(-[a-z0-9]+)*$", path)) && length(path) <= 72 :
      can(regex("^avm/(res|ptn|utl)/[a-z0-9]+(-[a-z0-9]+)*/[a-z0-9]+(-[a-z0-9]+)*$", path)) && length(path) <= 68
    ])
    error_message = "Identity discovery must contain canonical root paths for the selected repository within the identity name limit."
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

  validation {
    condition     = var.github_repository_name != "avm" || length(var.existing_identities) == 0
    error_message = "Terraform monorepo identities must be dedicated to their paths."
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

variable "github_repository_name" {
  type        = string
  description = "Monorepo whose module paths are reconciled in this state."
  default     = "bicep-registry-modules"

  validation {
    condition     = contains(["bicep-registry-modules", "avm"], var.github_repository_name)
    error_message = "Select the Bicep or Terraform AVM monorepo."
  }
}

variable "github_repository_id" {
  type        = string
  description = "Verified immutable ID of the selected monorepo."
}

variable "github_organization_id" {
  type        = string
  description = "Verified immutable ID of the Azure GitHub organization."
}

variable "repository_sync_repository_id" {
  type        = string
  description = "Verified immutable ID of the Tools repository."
}

variable "location" {
  type        = string
  description = "Region for dedicated Bicep module identities."
  default     = "eastus2"
}
