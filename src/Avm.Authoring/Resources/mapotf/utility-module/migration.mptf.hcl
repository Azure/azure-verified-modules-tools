data "module" "utility" {}
data "variable" "utility" {}

variable "target_scope" {
  type    = string
  default = "module"
}

variable "preserve_selections" {
  type    = bool
  default = false
}

variable "apply_utility_migration" {
  type    = bool
  default = true
}

locals {
  utility_versions = {
    "azure/avm-utl-regions/azurerm"  = "0.13.0"
    "azure/avm-utl-interfaces/azure" = "0.9.0"
    "azure/naming/azurerm"           = "0.2.0"
  }
  utility_candidates = {
    for name, call in data.module.utility.result : name => merge(call, {
      source_key = trimprefix(lower(call.source), "registry.terraform.io/")
      version_pin = trimspace(trimprefix(try(call.version, ""), "="))
    })
    if contains(keys(local.utility_versions), trimprefix(lower(call.source), "registry.terraform.io/"))
  }
  utility_review_calls = {
    for name, call in local.utility_candidates : name => call
    if !can(regex("^(0|[1-9][0-9]*)[.](0|[1-9][0-9]*)[.](0|[1-9][0-9]*)$", call.version_pin))
  }
  utility_pinned_calls = {
    for name, call in local.utility_candidates : name => merge(call, {
      version_parts = [for component in regex("^(0|[1-9][0-9]*)[.](0|[1-9][0-9]*)[.](0|[1-9][0-9]*)$", call.version_pin) : tonumber(component)]
      target_version = local.utility_versions[call.source_key]
      target_parts   = [for component in split(".", local.utility_versions[call.source_key]) : tonumber(component)]
      legacy_naming  = call.source_key == "azure/naming/azurerm"
    })
    if !contains(keys(local.utility_review_calls), name)
  }
  utility_selected_calls = {
    for name, call in local.utility_pinned_calls : name => merge(call, {
      upgrade = call.legacy_naming || (
        call.version_parts[0] < call.target_parts[0] ||
        (call.version_parts[0] == call.target_parts[0] && call.version_parts[1] < call.target_parts[1]) ||
        (call.version_parts[0] == call.target_parts[0] && call.version_parts[1] == call.target_parts[1] && call.version_parts[2] < call.target_parts[2])
      )
    })
    if var.apply_utility_migration && !var.preserve_selections && (
      call.legacy_naming ||
      call.version_parts[0] < call.target_parts[0] ||
      (call.version_parts[0] == call.target_parts[0] && call.version_parts[1] < call.target_parts[1]) ||
      (call.version_parts[0] == call.target_parts[0] && call.version_parts[1] == call.target_parts[1] && call.version_parts[2] <= call.target_parts[2])
    )
  }
  utility_update_calls = {
    for name, call in local.utility_selected_calls : name => call
    if call.upgrade || call.legacy_naming
  }
  utility_missing_location_calls = {
    for name, call in local.utility_selected_calls : name => call
    if !call.legacy_naming && !contains(keys(call), "location")
  }
}
transform "update_in_place" "utility_calls" {
  for_each             = local.utility_update_calls
  target_block_address = "module.${each.key}"
  dynamic_block_body = join("\n", compact([
    each.value.upgrade ? "version = \"${each.value.target_version}\"" : "",
    each.value.legacy_naming ? "source = \"Azure/avm-utl-naming/azure\"" : "",
    each.value.legacy_naming && contains(keys(each.value), "legacy_mode") ? "legacy_mode = false" : "",
  ]))
}

transform "update_in_place" "utility_location_calls" {
  for_each             = local.utility_missing_location_calls
  target_block_address = "module.${each.key}"
  asraw {
    location = var.location
  }
}

transform "new_block" "utility_location_required" {
  for_each       = length(local.utility_missing_location_calls) > 0 && !contains(keys(data.variable.utility.result), "location") && var.target_scope != "example" ? toset(["location"]) : toset([])
  new_block_type = "variable"
  labels         = ["location"]
  filename       = "variables.tf"
  asraw {
    type        = string
    description = "The Azure region for this module's resources or telemetry deployment."
    nullable    = false
  }
}

transform "new_block" "utility_location_example" {
  for_each       = length(local.utility_missing_location_calls) > 0 && !contains(keys(data.variable.utility.result), "location") && var.target_scope == "example" ? toset(["location"]) : toset([])
  new_block_type = "variable"
  labels         = ["location"]
  filename       = "variables.tf"
  asraw {
    type        = string
    default     = "eastus"
    description = "The Azure region for this module's resources or telemetry deployment."
    nullable    = false
  }
}
