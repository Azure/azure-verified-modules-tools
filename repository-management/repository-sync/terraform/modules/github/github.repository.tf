locals {
  module_type                      = split("-", var.module_id)[1]
  module_type_name                 = local.module_type == "res" ? "Resource" : (local.module_type == "ptn" ? "Pattern" : "Utility")
  terraform_monorepo_url           = var.terraform_monorepo_module_path == null ? null : "https://github.com/Azure/avm/tree/main/${var.terraform_monorepo_module_path}"
  github_repository_description    = substr("Terraform Azure Verified ${local.module_type_name} Module for ${var.module_name}", 0, 350)
  effective_repository_description = local.publishing_only ? "Moved to ${local.terraform_monorepo_url}. This repository only publishes releases to the Terraform Registry." : local.github_repository_description
}

resource "github_repository" "this" {
  name               = var.github_repository_name
  description        = local.effective_repository_description
  archive_on_destroy = true
  auto_init          = false

  visibility   = "public"
  homepage_url = local.publishing_only ? local.terraform_monorepo_url : "https://registry.terraform.io/modules/Azure/${var.module_id}"

  topics = var.topics

  has_issues             = !local.publishing_only
  has_discussions        = false
  has_projects           = false
  has_wiki               = false
  allow_merge_commit     = false
  allow_squash_merge     = true
  allow_rebase_merge     = false
  allow_auto_merge       = true
  delete_branch_on_merge = true
  allow_update_branch    = true

  security_and_analysis {
    secret_scanning {
      status = "enabled"
    }
    secret_scanning_push_protection {
      status = "enabled"
    }
  }

  lifecycle {
    prevent_destroy = true
    ignore_changes  = [template]
  }
}
