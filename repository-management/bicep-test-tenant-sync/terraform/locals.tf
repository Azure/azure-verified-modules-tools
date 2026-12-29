locals {
  terraform_monorepo = var.github_repository_name == "avm"
  identity_names = {
    for path in keys(var.modules) :
    path => contains(keys(var.existing_identities), path) ? var.existing_identities[path].name : "id-test-${local.terraform_monorepo ? "terraform" : "bicep"}-${replace(path, "/", "-")}"
  }
}
