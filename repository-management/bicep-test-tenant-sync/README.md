# Bicep test identities

The [Monorepo Identities workflow](../../.github/workflows/repository-management-monorepo-identities.yml)
currently provisions Bicep identities only. It creates one dedicated user-assigned managed identity per source-backed
root Bicep module. It discovers `avm/{res,ptn,utl}/{namespace}/{module}/metadata.json`
from the registry's trusted `main` checkout, including roots without their own
workflow. It also inventories all open same-repository pull requests and
provisions identities for added module roots not yet present on `main`; fork
pull requests are excluded. Child modules share their root identity. Registry
source is inventory data only; the provisioning job never executes its scripts
or actions.

Identity resources and individual Entra membership edges use the same
[Azure Terraform module](../repository-sync/terraform/modules/azure) as Terraform
repository sync. Bicep has one state key, `bicep-module-identities.tfstate`, in
the existing backend. The job uses the five `ARM_BACKEND_*` settings for the
state-only identity and the existing eight-field BAMI bundle for provisioning.
Only the identity job can request OpenID Connect (OIDC) tokens; the mapping
publisher uses a separate, target-scoped Actions Variables token.

Preview identities receive federation only for the matching
`refs/pull/<number>/merge` module workflow. Multiple open
pull requests adding the same module share one identity. When the last
qualifying pull request closes without merging, the next successful scheduled
or manual sync removes its identity and federation, then removes only its
verified client-ID mapping entry. A merged module keeps its identity and
promotes it to the trusted `main` workflow.

When a module is removed from `main`, sync verifies the checkout against the
current Git tree, then removes its dedicated identity, federation and verified
client-ID mapping entry. Re-adding the module creates a new identity and client ID.

## Identity names

Bicep uses `id-test-bicep-` followed by the complete canonical root path with
slashes replaced by hyphens. For example, `avm/res/storage/storage-account`
becomes `id-test-bicep-avm-res-storage-storage-account`. There is no hash,
truncation or duplicated `avm` prefix. Child modules do not create another name.

Discovery, the plan guard and Terraform reject flattened-name collisions.
The existing canonical-path limit remains 68 characters; identity names retain
the repository's 90-character bound. These are repository policies, not Azure's
absolute limits: Azure allows [3-128 identity name characters](https://learn.microsoft.com/en-us/azure/azure-resource-manager/management/resource-name-rules#microsoftmanagedidentity)
and [3-120 federated credential name characters](https://learn.microsoft.com/en-us/azure/templates/microsoft.managedidentity/userassignedidentities/federatedidentitycredentials).
Terraform checks complete credential names, including the `module-` and
`registry-` discriminators.

## Group configuration

[`repository-config/config.json`](../repository-config/config.json) uses the
shared `repositoryGroups[].modules` selectors and flat
`entraGroups` arrays. Use `bp/*` or an exact `bp/` path for Bicep, and `tf/*`
or an exact `tf/` path for Terraform. The Bicep prefix applies only to
configuration; identity names, state and client-ID keys still use `avm/`.
The `repositories` array targets standalone repositories independently of module
selectors. Set it to `[]` for groups that only select module folders.
Matching group lists accumulate and deduplicate; a later match cannot replace
the defaults. New modules inherit Directory Readers and conditional Owner
through `avm-test-entra-readers` and `avm-test-management-group-owners`.
Additional permissions require an explicit configuration change.

The checked-in exceptions were assessed against registry commit
[`76810a51`](https://github.com/Azure/bicep-registry-modules/tree/76810a51c9f8d25230a0d4f8de66858cc45b617d):

| Selection | Additional group | Reason |
| --- | --- | --- |
| Privileged role-assignment tests | `avm-test-management-group-iam-admins` | Explicit Owner, User Access Administrator or RBAC Administrator assignments cannot be made through conditional Owner. This includes HCI shared dependencies and PIM/sub-vending tests. |
| Six HCI image consumers, including Hybrid Container Service | `avm-test-subscription-persistent-readers` | Read the prebuilt host image in the Persistent subscription. |

Management-group scope alone does not require IAM administration: the default
Owner group already inherits from the test management group. Fabric capacity
currently deploys ARM resources, not Fabric admin APIs, so it retains only the
defaults, like Terraform's Fabric capacity module. The existing Fabric API
group remains available for a future explicit selector when a test requires it.
Role IDs used only as alert recipients or Lighthouse authorization metadata
do not trigger IAM membership.

Persistent Reader does not provide Key Vault secret access, HSM data-plane
permissions, managed-identity assignment rights or network writes. Existing
HCI credentials and persistent HSM/network dependencies still require separate
readiness checks before the consumer cutover; these groups do not claim to
make those tests deployable.

## HCI receipt storage binding

Bicep test-tenant sync publishes `HCI_IMAGE_RECEIPT_STORAGE_ACCOUNT` from the
same complete BAMI bundle as the execution identity and subscription inventory.
The source must contain exactly one subscription whose case-sensitive tag is
`Azure Local`. Tools canonicalize the tenant and selected subscription GUIDs to
their `D` representations and publish:

```text
sthcircp + first 13 lowercase hex characters of SHA256("<tenant>|<subscription>")
```

The derived value is an Actions Variable in the Bicep Registry, not a storage
resource declaration or migration instruction. A routine, operator-approved
sync may replace only this exact existing variable with the newly derived name.
It never adopts a foreign name, deletes an old account, checks ownership by
DNS/global uniqueness, copies receipts, or migrates lease state. Existing
resources in the previous tenant remain untouched.

## Mapping and safety

After applying one verified saved plan, the job validates every output's
module identity resource ID, tenant and unique client ID. It publishes
`VALIDATE_MODULE_CLIENT_IDS` as compact JSON:

```json
{"avm/res/storage/storage-account":"00000000-0000-4000-8000-000000000001"}
```

Client IDs are not credentials. The publisher checks the actual UTF-8 size
against the 48 KiB variable limit and refuses empty, incomplete, duplicate,
shared/controller or arbitrarily retargeted bindings. It uses a request file rather than
putting the mapping on the command line. Existing variables are protected by
the shared pre-write and readback checks; unacknowledged writes are never
retried or rolled back automatically.

A full BAMI tenant rotation may retarget an unchanged module only when a
BAMI-controller Graph batch proves every old client ID is absent from the
current tenant and every applied replacement client is present. Mixed evidence,
removal, or any old client still present fails before publication. The exception
does not permit routine retargets to unverified IDs.

### Subscription-vending billing scope handoff

When the exact `avm/ptn/lz/sub-vending` selector remains configured and the
complete bootstrap-owned vending identity tuple verifies, the variable sync
publishes the repository variable `VALIDATE_MODULE_BILLING_SCOPES` in the
Bicep Registry. Its compact JSON value contains only that canonical root and
its invoice-section resource ID. If the selector is removed, it publishes
`{}` so a previous scope cannot be reused.

Avm.Authoring uses the single published scope for any test fixture that
accepts a `subscriptionBillingScope` secure string from CI. The map key is
retained for compatibility and does not select consumers. An empty map
fails those fixtures without falling back to a previous scope.

To share the bootstrap identity, use a separate module group with the same
`existingIdentity` and `manageEntraGroups: false`. The original group remains
the only Entra membership and registry credential owner. Each secondary
module adds an exact main workflow credential with a name derived from its
module path. Publish shared client IDs only after the registry's workflow
pin and Authoring package both support them.

The plan guard rejects foreign state, unrelated identity deletion or replacement, direct
role assignments, moved/imported identities, widened federation and incomplete
group/provider evidence. Removing a configured membership is allowed only for
that module's verified principal. Removed modules require a complete checkout
and verified identity and federation evidence. The bootstrap-owned subscription-vending
identity is not deleted; its module removal currently requires manual intervention.

After initialization and before plan, Bicep identity sync reads state without
refreshing it and compares BAMI identity tenant/subscription evidence with the
configured `TEST_BAMI_*` values. Matching or empty state is unchanged. When all
managed identities belong to one previous tenant, sync saves `terraform state pull`
to a timestamped `bicep-module-identities.tfstate.bami-rotation-*` blob in the
same TME container, then forgets each `module.bicep["<path>"]` address under
the backend lock. No provider is called and no Azure identity is deleted.

The normal plan guard then permits the resulting pure BAMI creates, and apply
publishes the new `VALIDATE_MODULE_CLIENT_IDS` mapping. Mixed current/previous
or multiple-previous-tenant evidence fails closed. The backup and old variables
remain the rollback evidence while old-tenant resources await separate cleanup.

After verification, `terraform show -no-color`
displays the saved plan's resource actions and attribute differences in the
job log, including plan-only runs. Apply streams resource progress as it
happens. Both streams use the shared credential redactor; ordinary identity
names and client IDs stay visible and Terraform's sensitive-value markers
remain intact. Saved plan files, machine-readable plan/output JSON and raw
state remain private. Before each plan and saved-plan apply, the identity job
checks the exact state blob. A held lease is broken once, conditional on its
observed ETag, and must be verified released before Terraform starts. The
preflight requires the configured state backend identity and exact Monorepo Identities
workflow. Failures or uncertainty stop the operation; Terraform lock metadata
and state contents are never downloaded or rewritten by the lock preflight,
and native operations are not retried.

Workflow concurrency does not exclude external Terraform writers. This
recovery accepts that unknown-owner risk and requires recorded SFI sign-off
before merge; it does not authorize manual live unlocking.

### Existing identity naming transition

The sole naming exception replaces the exact former
`id-avm-bicep-<flattened-path>-<hash8>` identity with its computed hash-free name
for the same module and tenant. The legacy suffix is still checked against the
first eight lowercase SHA-256 characters of the original canonical path.
Before allowing replacement, the guard verifies the old resource, tenant,
dedicated client/principal and existing repository/caller federation. All
retained credentials and membership edges must move to the new identity;
only the verified old principal's edges can be removed. Renaming itself
does not broaden permissions or change the configured federation subjects.

The identity step supplies `-IdentityMigrationPath` for a separate, unused
job-local JSON file. After the saved plan succeeds and outputs are validated,
that file records the verified old and applied new identity tuples, bound to
the Tools repository ID, workflow ref, commit, run ID and attempt. The publisher
accepts only matching evidence from that same trusted run. Existing module
bindings must equal either the verified old client or the already-published
new client; third values, removed modules, stale evidence and reused clients
are rejected. Other execution values remain unchanged except for the separate
[same-inventory subscription-tag update](../README.md#bicep-variable-publication):
the complete identity bundle must match, subscription order/IDs/names cannot
change, and an untagged historical source cannot erase a reservation.

This file relies on the trusted job's local-file boundary, like the mapping
output; it is not a signed artifact or an operator-supplied rebinding override.
Plan-only and failed apply/output validation produce neither consumable file.
Do not replace an existing evidence file or run a second writer. If apply
succeeds but the job loses its evidence before publication, a later run cannot
reconstruct ownership of a deleted identity: routine rebinding fails closed.
Stop for separately approved recovery using preserved plan/state evidence;
do not synthesize evidence, roll back automatically or blindly retry a write.

This narrow replacement/publication exception requires recorded SFI sign-off
before merge. Source changes do not authorize a live apply or publication.
Coordinate the first approved reconciliation with active test runs because
identity replacement changes client IDs and invalidates the old federation.

## Registry authentication and separate cutover

Registry and Tools use `include_claim_keys` in this order:
`repository_owner_id`, `repository_id`, `context`. Neither workflow claim is
included. The producer adds one `<identity>-fic-r-avm-validation` credential
per module for the registry's current subject:

```text
repository_owner_id:{Azure ID}:repository_id:{registry ID}:environment:avm-validation
```

The issuer remains `https://token.actions.githubusercontent.com`, and the sole
audience is `api://AzureADTokenExchange`. The flexible credential matches this
exact subject plus the immutable owner and repository IDs; it needs no GitHub
subject change or tools-SHA-bound credential. Future workflow restrictions are
a separate change.

The same registry subject is accepted by every module identity. Strict workflow
selection of `VALIDATE_MODULE_CLIENT_IDS` is therefore a code-level control,
not federated isolation between modules. Ordinary and generic/bulk test runs
select the canonical root's client for both Azure CLI and PowerShell; child
modules share that entry. Existing opt-in labels and internal-fork controls
remain unchanged, including generic pull-request runs.

The `<identity>-fic-m-avm-validation` credential uses the flexible federation
API. Its reusable workflow path comes from the shared `repository-config/config.json` without
a Git ref; the `@*` pattern allows the caller's reviewed workflow pin while
requiring that exact path:

```text
claims['sub'] matches 'repository_owner_id:{Azure ID}:repository_id:{registry ID}:environment:avm-validation:*'
and claims['job_workflow_ref'] matches '{configured workflow path}@*'
and claims['sub'] matches '*:workflow_ref:Azure/bicep-registry-modules/.github/workflows/*'
and claims['sub'] matches '*:workflow_ref:*/.github/workflows/{module.path}.yml@refs/heads/main'
and claims['repository_id'] eq '{registry ID}'
```

Every comparand remains within 128 characters. GitHub's caller `workflow_ref`
has one repository followed by `.github/workflows/<filename>@<ref>`; workflow
files cannot be nested below that directory. Both caller clauses must match
the same final subject field: the first fixes the repository and directory,
and the second fixes the complete filename and trusted `main` ref. Together
they do not wildcard the caller filename. Inputs reject nested paths, wildcard
filenames, other repositories and non-main caller refs. The subject binds both
immutable owner and repository IDs, with the repository ID also checked as a
separate claim to stay within Azure's five-clause limit. GitHub `workflow_ref`
itself is not an
[FFL-supported claim](https://learn.microsoft.com/entra/workload-id/workload-identities-flexible-federated-identity-credentials#issuer-urls-supported-claims-and-operators-by-platform),
so caller matching stays in the customized subject instead of an unsupported
raw-claim comparison.

The distinct `<identity>-fic-v-avm-validation` credential still binds the Tools
repository ID, not the registry, and cannot substitute for registry
authentication. The producer leaves `VALIDATE_CLIENT_ID`, the shared
`id-avm-bicep` identity, its federation and permissions untouched.

Source qualification and branch publication do not apply these credentials or
prove live login readiness. The main-only scheduled identity reconciliation can
apply them after merge; coordinate that merge/apply separately, before an
approved registry cutover to the qualified tools SHA and package version.
Changing the tools pin later does not require federation restaging under this
three-claim subject. Retire the shared identity only after a separately approved
complete cutover.

## Local checks

```powershell
.\build.ps1 test,component -TestName '*Bicep*', 'Configured repository Entra memberships'
.\build.ps1 test-tenant-terraform
.\build.ps1 pre-commit
```

The Terraform task uses mocked providers only. It runs the actual Bicep root's
plan through the production ownership guard and checks the applied mapping,
checks both ecosystems' legacy replacement plans and unchanged subsequent
Bicep plans, without provisioning Azure resources or editing GitHub variables.
