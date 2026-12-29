mock_provider "azapi" {}
mock_provider "azuread" {}

override_data {
  target = data.azapi_client_config.current
  values = {
    tenant_id       = "10000000-0000-4000-8000-000000000001"
    subscription_id = "10000000-0000-4000-8000-000000000003"
  }
}

override_data {
  target = data.azuread_client_config.current
  values = {
    tenant_id = "10000000-0000-4000-8000-000000000001"
    client_id = "10000000-0000-4000-8000-000000000002"
    object_id = "10000000-0000-4000-8000-000000000011"
  }
}

override_resource {
  target          = azapi_resource.identity[0]
  override_during = plan
  values = {
    id = "/subscriptions/10000000-0000-4000-8000-000000000003/resourceGroups/rg-bami-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-test-terraform-azurerm-avm-ptn-example-repo"
    output = {
      properties = {
        principalId = "10000000-0000-4000-8000-000000000008"
        clientId    = "10000000-0000-4000-8000-000000000006"
        tenantId    = "10000000-0000-4000-8000-000000000001"
      }
    }
  }
}

variables {
  identity_resource_group_name        = "rg-bami-test"
  github_repository_owner             = "Azure"
  github_repository_name              = "terraform-azurerm-avm-ptn-example-repo"
  github_repository_environment_names = ["pr-check", "integration-test", "examples-test-execution"]
  location                            = "eastus2"
  is_protected_repo                   = true
  github_job_workflow_path            = "Azure/azure-verified-modules-tools/.github/workflows/terraform-module.yml"
  github_organization_id              = "6844498"
  github_repository_id                = "1234"
  expected_identity_context = {
    tenant_id            = "10000000-0000-4000-8000-000000000001"
    subscription_id      = "10000000-0000-4000-8000-000000000003"
    controller_client_id = "10000000-0000-4000-8000-000000000002"
  }
}

run "execution_federation_uses_the_configured_workflow_path" {
  command = plan

  assert {
    condition = (
      toset(keys(azapi_resource.federated_credentials)) == toset(["module-pr-check", "module-integration-test", "module-examples-test-execution"]) &&
      alltrue([for environment in var.github_repository_environment_names :
        azapi_resource.federated_credentials["module-${trimprefix(environment, "module-")}"].type ==
        "Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials@2025-01-31-preview" &&
        azapi_resource.federated_credentials["module-${trimprefix(environment, "module-")}"].body.properties.claimsMatchingExpression.languageVersion == 1 &&
        azapi_resource.federated_credentials["module-${trimprefix(environment, "module-")}"].body.properties.claimsMatchingExpression.value ==
        "claims['sub'] matches 'repository_owner_id:6844498:repository_id:1234:environment:${environment}:*' and claims['job_workflow_ref'] matches '${var.github_job_workflow_path}@*' and claims['repository_id'] eq '1234' and claims['repository_owner_id'] eq '6844498'" &&
        azapi_resource.federated_credentials["module-${trimprefix(environment, "module-")}"].body.properties.issuer == "https://token.actions.githubusercontent.com" &&
        tolist(azapi_resource.federated_credentials["module-${trimprefix(environment, "module-")}"].body.properties.audiences) == tolist(["api://AzureADTokenExchange"]) &&
        azapi_resource.federated_credentials["module-${trimprefix(environment, "module-")}"].name == "${local.owner_repo_name}-fic-m-${trimprefix(environment, "module-")}" &&
        azapi_resource.federated_credentials["module-${trimprefix(environment, "module-")}"].parent_id == azapi_resource.identity[0].id &&
        toset(azapi_resource.federated_credentials["module-${trimprefix(environment, "module-")}"].locks) == toset([azapi_resource.identity[0].id])
      ])
    )
    error_message = "Every execution credential must bind only the configured workflow path, repository IDs, environment, audience, issuer and dedicated identity."
  }
}

run "monorepo_federation_shares_one_credential_without_changing_standalone_trust" {
  command = plan

  variables {
    github_monorepo_repository_id     = "1480483029"
    github_monorepo_repository_name   = "avm"
    github_monorepo_environment_names = ["avm-validation"]
  }

  assert {
    condition = (
      [for key in keys(azapi_resource.federated_credentials) : key if startswith(key, "monorepo-")] == ["monorepo-avm-validation"] &&
      azapi_resource.federated_credentials["monorepo-avm-validation"].body.properties.claimsMatchingExpression.value ==
      "claims['sub'] eq 'repo:Azure@6844498/avm@1480483029:environment:avm-validation' and claims['job_workflow_ref'] matches 'Azure/azure-verified-modules-tools/.github/workflows/terraform-monorepo-*.yml@*' and claims['repository_id'] eq '1480483029' and claims['repository_owner_id'] eq '6844498'"
    )
    error_message = "A single credential must bind the monorepo workflow family and the exact protected module environment."
  }

  assert {
    condition = alltrue([
      for environment in var.github_repository_environment_names :
      azapi_resource.federated_credentials["module-${environment}"].body.properties.claimsMatchingExpression.value ==
      "claims['sub'] matches 'repository_owner_id:6844498:repository_id:1234:environment:${environment}:*' and claims['job_workflow_ref'] matches '${var.github_job_workflow_path}@*' and claims['repository_id'] eq '1234' and claims['repository_owner_id'] eq '6844498'"
    ])
    error_message = "Monorepo workflow trust must not change any standalone execution credential."
  }
}

run "bicep_identity_uses_one_restricted_workflow_credential" {
  command = plan

  variables {
    identity_name                       = "id-test-bicep-avm-res-preview"
    github_repository_owner             = "Azure"
    github_repository_name              = "bicep-registry-modules"
    github_repository_id                = "447791597"
    github_organization_id              = "6844498"
    github_repository_environment_names = ["avm-validation"]
    github_module_federation_enabled    = false
    bicep_registry_federation_enabled   = true
  }

  assert {
    condition = (
      toset(keys(azapi_resource.federated_credentials)) ==
      toset(["bicep-registry-workflow"])
    )
    error_message = "Bicep must keep only the workflow-restricted registry federation."
  }

  assert {
    condition = (
      azapi_resource.federated_credentials["bicep-registry-workflow"].body.properties.claimsMatchingExpression.value ==
      "claims['sub'] matches 'repository_owner_id:6844498:repository_id:447791597:environment:avm-validation' and claims['job_workflow_ref'] matches 'Azure/azure-verified-modules-tools/.github/workflows/bicep-module-*.yml@*' and claims['repository_id'] eq '447791597' and claims['repository_owner_id'] eq '6844498'"
    )
    error_message = "The restricted credential must bind the Bicep registry environment to the Tools module workflow family."
  }
}

run "identity_names_preserve_the_stem_except_the_reserved_windows_substring" {
  command = plan

  variables {
    github_repository_owner = "DifferentOwner"
    github_repository_name  = "Terraform-AzAPI-Avm-Res-Compute-Windows-Terraform"
  }

  assert {
    condition = (
      azapi_resource.identity[0].name == "id-test-terraform-azapi-avm-res-compute-w5s-terraform" &&
      alltrue([for environment, credential in azapi_resource.federated_credentials :
        credential.name == "id-test-terraform-azapi-avm-res-compute-w5s-terraform-fic-m-${trimprefix(environment, "module-")}"
        if startswith(environment, "module-")
      ])
    )
    error_message = "The owner and leading terraform- are removed, and only the reserved windows substring is abbreviated in identity and credential names."
  }
}

run "explicit_bicep_identity_names_do_not_use_the_terraform_substitution" {
  command = plan

  variables {
    identity_name          = "id-test-bicep-avm-res-compute-windows-agent"
    github_repository_name = "bicep-registry-modules"
  }

  assert {
    condition     = azapi_resource.identity[0].name == "id-test-bicep-avm-res-compute-windows-agent"
    error_message = "Explicit Bicep identity names must not change."
  }
}

run "azure_provider_remains_part_of_the_readable_identity" {
  command = plan

  variables {
    github_repository_name = "terraform-azure-avm-ptn-example-repo"
  }

  assert {
    condition     = azapi_resource.identity[0].name == "id-test-terraform-azure-avm-ptn-example-repo"
    error_message = "The azure provider component must not be confused with the omitted GitHub owner."
  }
}

run "full_identity_and_credential_names_accept_their_exact_bounds" {
  command = plan

  variables {
    github_repository_name              = "terraform-azurerm-avm-res-${join("", [for index in range(56) : "a"])}"
    github_repository_environment_names = [join("", [for index in range(23) : "a"])]
  }

  assert {
    condition = (
      length(azapi_resource.identity[0].name) == 90 &&
      alltrue([for key, credential in azapi_resource.federated_credentials : length(credential.name) == 120 if startswith(key, "module-")])
    )
    error_message = "Complete identity and federation names must retain every character at their respective bounds."
  }
}

run "overlong_identity_is_rejected_without_truncation" {
  command = plan

  variables {
    github_repository_name = "terraform-azurerm-avm-res-${join("", [for index in range(57) : "a"])}"
  }

  expect_failures = [var.github_repository_name]
}

run "reserved_word_normalization_precedes_the_identity_length_check" {
  command = plan

  variables {
    github_repository_name = "terraform-azurerm-avm-res-windows${join("", [for index in range(53) : "a"])}"
  }

  assert {
    condition     = azapi_resource.identity[0].name == "id-test-terraform-azurerm-avm-res-w5s${join("", [for index in range(53) : "a"])}"
    error_message = "The normalized 90-character name must be accepted without truncating any other characters."
  }
}

run "overlong_credential_is_rejected_without_truncation" {
  command = plan

  variables {
    github_repository_name              = "terraform-azurerm-avm-res-${join("", [for index in range(56) : "a"])}"
    github_repository_environment_names = [join("", [for index in range(24) : "a"])]
  }

  expect_failures = [var.github_repository_environment_names]
}

run "bicep_module_credential_accepts_exactly_120_characters" {
  command = plan

  variables {
    identity_name                       = join("", [for index in range(90) : "a"])
    github_repository_name              = "bicep-registry-modules"
    github_repository_environment_names = [join("", [for index in range(23) : "a"])]
  }

  assert {
    condition = alltrue([
      for key, credential in azapi_resource.federated_credentials :
      length(credential.name) == 120
      if startswith(key, "module-")
    ])
    error_message = "The canonical fic-m- discriminator must preserve the exact 120-character credential name bound."
  }
}

run "overlong_reusable_workflow_comparand_is_rejected" {
  command = plan

  variables {
    github_job_workflow_path = "Azure/${join("", [for index in range(100) : "a"])}/.github/workflows/module.yml"
  }

  expect_failures = [var.github_job_workflow_path]
}
