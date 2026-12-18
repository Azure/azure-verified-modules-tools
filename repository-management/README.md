# Repository management

This area owns the managed files and scheduled repository synchronization used
by AVM Terraform repositories, plus the shared Bicep/Terraform module catalog.

[Module catalog sync](module-catalog/README.md) owns the generated CSV/JSON
indexes and source CSV row-removal protection.

`Repos: Regions Data Sync` collects subscription-scoped locations using the
existing `avm` environment's repo-sync `ARM_BACKEND_CLIENT_ID`,
`ARM_BACKEND_TENANT_ID`, and `ARM_BACKEND_SUBSCRIPTION_ID`. This intentionally
replaces the former regions repository's source subscription; review the first
generated catalog for resulting differences. Publication uses the AVM GitHub
App, changes only the locations cache, and leaves open data updates untouched.
The workflow stays disabled until `REGIONS_DATA_SYNC_ENABLED=true` is set as a
Tools repository variable. Enable it only after the Tools change is merged
and the regions repository's legacy publisher is retired. No new Azure identity
or GitHub environment is required.

New Terraform repositories are created privately in the Open Source Portal
after Partner approval. Before initialization, an authorized operator assigns
the shared JIT v2 tie and elevates as needed. Then `avm init` from
[Avm.Authoring](../src/Avm.Authoring/README.md#initialize-a-terraform-module-repository)
adds AVM files to the existing accessible repository, including the module's own
metadata. Public, private, and internal repositories are accepted without
changing visibility. Repository sync
takes over once the AVM GitHub App is installed. No separate tooling inventory
registration is required. Agents can follow the
[`avm-tf-module-repository-creation`](https://msft.ghe.com/azure-cloud-native/Azure-Verified-Modules-Docs/blob/main/.github/skills/avm-tf-module-repository-creation/SKILL.md)
skill, which covers the inputs to ask for and the Open Source Portal steps.

[State infrastructure and TME cutover](repository-sync/README.md) documents
the independent state identity, deployment, migration, and rollback.

[Module owner audit](module-owner-audit/README.md) is an operator tool. It
checks that root module owners are still active Microsoft FTEs (members of the
`Azure` organization), reconciles orphaned module issues, and can open
metadata pull requests that remove inactive owners.

The current snapshot came from the legacy Terraform governance repository at commit
`59078e1bde61af0a5881331d2d26a41f791f5624`. This is an interim home until
these capabilities move to Proxima.

## Standard GitHub labels

[`labels/avm-standard-github-labels.json`](labels/avm-standard-github-labels.json)
is the source for AVM standard label names, descriptions, and colors. Terraform
repository sync reads it locally; the `Repos: Label Sync` workflow reconciles
the AVM, Bicep, and Terraform monorepo (`Azure/avm`) repositories daily and
when the catalog changes. The workflow
only creates or updates standard labels, retaining repository-specific labels.
Manual runs default to a write-free plan.

The same workflow proposes a generated CSV update in the AVM repository. Keep
its existing CSV URL for the public specification's table and download, but
edit the JSON here instead. The one `githubDescription` override preserves the
longer specification text while keeping the GitHub label description within
GitHub's 100-character limit.

## Workflow failure alerts

`Repos: Maintenance Alerts` monitors Tools maintenance workflows, including
the `Repos: Terraform Publish` registry publisher, and the
`Authoring: Release` workflow that publishes to PowerShell Gallery. Main-branch
completions trigger checks; the daily sweep is a fallback. Pull-request runs
are excluded. Three consecutive completed failures open an incident;
cancelled and skipped runs neither count nor reset the streak. For
`Repos: Terraform Publish`, only full backfill runs count and one failure
opens an incident, so hourly no-work runs cannot mask a failing backfill.

Each workflow has one open `[Failed pipeline]` issue in this repository.
New incidents and reminders at least 24 hours apart mention
`@Azure/azure-verified-modules-engineering-owners` and its current members.
Reminders link to the latest failing run while the incident remains open.
The first successful check adds a recovery
comment linking to that run and closes the issue. The existing daily Bicep module
failure sweep and owner routing remain separate and do not re-trigger runs.
Team members still control notification delivery in their GitHub settings.
The AVM app token only resolves organization team membership; the repository's
`GITHUB_TOKEN` reads workflow runs and manages issues. The app does not need
to be installed on Tools.

Manual runs default to `what_if: true`. The alert workflow does not monitor
itself; retain native Actions
failure notifications for its owner.
Keep the internal Azure-Verified-Modules-Docs operations guidance aligned
with this alert ownership and incident lifecycle.

## Pull request reviewer routing

`Repos: PR Routing` handles Bicep and active Terraform module repositories in
the AVM App installation. Terraform discovery shares repository sync's provider
and module-name rules; archived repositories and tooling/template repositories
are excluded before the reviewer token is scoped.

Owners come from the published module catalog, with the request head's
`metadata.json` taking precedence when root metadata changes or a module is
not yet indexed. Terraform resolves all files, examples, and child modules to
the repository root's owners; child metadata cannot declare owners. Bicep
module-path and core-team rules are unchanged. Both ecosystems skip drafts,
the author, existing review requests, and people who already reviewed, and
only add missing reviewers.

Reviewers must have repository write access. Routing checks each user or team's
effective permission and caches the result per repository for the run. The
`Azure/azure-verified-modules-module-owners` group is requested for a module
only when none of its owners have write access, or when the module declares no
owners. A PR author with write access counts as an owner with access but is
never requested to review their own PR. The group is requested only once even
when several changed modules need it. These fallbacks do not change any
repository permissions.

Completed reviews remain in review history rather than the pending-reviewer
list, so routing does not re-request those owners. Pending requests are also
retained, including team requests returned as qualified `organization/team`
slugs by GitHub CLI. An ineligible fallback group, failed permission lookup,
or invalid response is an error, not permission to guess or grant access.
After an edit, routing reads back the new reviewers before reporting the
request as updated. A successful CLI exit with a missing reviewer fails the
request instead of producing a false success. Other API, permission, and
reviewer errors still fail the run after the remaining requests have been
processed.

The fifteen-minute runs search batches of twenty Terraform repositories for
ready requests updated in the last hour. GitHub cannot match a repository-name
wildcard in an issue search, so each batch supplies exact `repo:` qualifiers.
Incomplete results, pagination changes, search failures, or the 1,000-result
search cap trigger complete per-repository listing instead. The daily sweep
and manual runs with a zero-minute lookback always list every repository
directly, avoiding dependence on search indexing. The catalog is read once
per run; individual request or repository failures do not stop the remainder.

Manual runs default to `what_if: true`. Leave the URL empty for a fleet sweep,
use a full GitHub URL for a Terraform request, or use a bare number for Bicep.
The workflow accepts only active installed targets, keeps schedule/manual-only
triggers and the `avm` environment, and grants its writer token only content
read, pull-request write, and member read on the selected repositories.
Merging a workflow change extends scheduled routing; live dry runs or writes
still require operator approval.

## Terraform repository metadata

Repository discovery reads and validates each selected repository's root
`metadata.json` on its default branch. The display name and full `owners` array
replace the retired tools-local CSV inventory. GitHub's archived flag is
authoritative; archived repositories are skipped without reading metadata.
The generated public module indexes remain separate catalog outputs.

During rollout, a missing file produces a warning and leaves the repository
eligible for sync, but direct collaborator cleanup is skipped until ownership
is available. Sync does not create metadata files. Invalid metadata or API
failures exclude the affected repository and produce an error.

Direct administrators listed as owners, including members of qualified owning
teams, retain the existing just-in-time access exemption. Unresolvable teams
stop collaborator cleanup with an error; an explicitly empty owner array is
not treated as unavailable metadata. Other direct access remains subject to
the existing cleanup policy.

## Test tenant selection

`testTenant` accepts only `legacy` or `bami`. The
[Terraform configuration](repository-config/config.json) defaults to `bami`
for all repositories discovered by the existing Terraform sync, including new
and otherwise unlisted repositories. Configuration is the source of truth;
tenant selection is independent of managed-file promotion. Higher `order`
wins; later declaration wins a tie. Legacy module-test identities are retired:
normal Terraform sync rejects a legacy or missing selection before cleanup or
external work. Repository creation remains independent of test identities.

The BAMI lifecycle pipeline publishes shared Bicep execution settings to
`Azure/bicep-registry-modules` as generic `VALIDATE_*` Variables, without
per-module canary selectors. Tools reads these values but does not write them.
Pool bindings resolve Variables `VALIDATE_SUBSCRIPTION_IDS`, Variables
`TEST_SUBSCRIPTION_IDS`, Secrets `VALIDATE_SUBSCRIPTION_IDS`, then Secrets
`TEST_SUBSCRIPTION_IDS`. Authentication uses `VALIDATE_CLIENT_ID` and
`VALIDATE_TENANT_ID`, Variables before Secrets, without a repository or provider
mode check. External contributors retain configurable
credentials, subscription pools, and Key Vault paths, including the existing
Key Vault capability and deprecation warning. The legacy consumer aliases
`TEST_SUBSCRIPTION_IDS`, `VALIDATE_SUBSCRIPTION_ID`, and `ARM_MGMTGROUP_ID`
remain supported. The independent `CI_` configuration still resolves Secrets
before Variables before Key Vault. Manual test-scope inputs remain independent
of tenant selection. Consumer changes are maintained separately.

The Tools `avm` environment retains the separate `ARM_BACKEND_*` scope for the
TME state identity, also reused for read-only regions collection. BAMI
provisioning and shared execution settings are not read from this environment.
Protected workflows mint separate read-only, repository-scoped Actions
Variables tokens for `Azure/avm` and `Azure/bicep-registry-modules`, then
validate the remote inputs before requesting Azure OIDC. Standalone authoring
CI reuses the repository-sync Terraform executor: the resolved controller
client ID, tenant ID and admin subscription ID supply both `azure/login` and the
`ARM_CLIENT_ID`, `ARM_TENANT_ID`, `ARM_SUBSCRIPTION_ID` tuple. OIDC is required;
CLI and managed-identity fallback are disabled. Both fixture modules run real
Terraform plan/show and Conftest on Windows, Linux and macOS, without applying
module examples or selecting from the BAMI test pool. The old same-named Tools
`ARM_*` environment Variables are not consumed; process names and module
repository Secrets remain unchanged. Tools is not enrolled into module sync.

The BAMI lifecycle pipeline owns the shared variables in `Azure/avm` and
`Azure/bicep-registry-modules`. There is one current BAMI tenant, not a
profile catalog. `Azure/avm` also has `TEST_BAMI_SYNC_CONFIG`, a nonsecret JSON
variable with exactly these top-level fields:

| Variable | Purpose |
| --- | --- |
| `TEST_BAMI_TENANT_ID` | Candidate tenant |
| `TEST_BAMI_CONTROLLER_CLIENT_ID` | Repository-sync Terraform and standalone authoring policy plans |
| `TEST_BAMI_ADMIN_SUBSCRIPTION_ID` | Repository-identity and standalone authoring execution subscription |
| `TEST_BAMI_MANAGEMENT_GROUP_ID` | Test management-group name |
| `TEST_BAMI_IDENTITY_RESOURCE_GROUP_NAME` | Existing repository-identity resource group |
| `TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_RESOURCE_ID` | Bootstrap-owned vending identity resource ID |
| `TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_CLIENT_ID` | Bootstrap-owned vending identity client ID |
| `TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_PRINCIPAL_ID` | Bootstrap-owned vending identity principal ID |
| `TEST_BAMI_SUBSCRIPTION_VENDING_MANAGEMENT_GROUP_ID` | Vending target management group |
| `TEST_BAMI_SUBSCRIPTION_VENDING_BILLING_SCOPE` | Vending invoice-section resource ID |

The tenant and disposable pool also come from `ARM_TENANT_ID` and
`TEST_SUBSCRIPTION_IDS` in `Azure/avm`. Bicep's execution client, persistent
subscription, tenant, management group, disposable pool, and HCI storage
binding come from its `VALIDATE_*` variables and
`HCI_IMAGE_RECEIPT_STORAGE_ACCOUNT`. Both shared tenant/pool projections must
agree with the control configuration before provisioning or publication.

Admin and Persistent must be different subscriptions, and neither may appear
in the disposable test pool. The shared Bicep-only guard also rejects
Persistent overlap without copying Admin into the Bicep projection.
Tags are case-sensitive strings of at most 64 alphanumeric characters separated
by single spaces or hyphens. Missing tags mean `General`; explicit null, blank,
malformed or miscased `Tag` fields fail validation. Bicep receives the complete
ordered tagged pool. Terraform receives only `General` entries, including
untagged entries, projected to `{name,id}`. Its default is the first eligible
entry, never index zero of the unfiltered inventory. An empty General projection
fails before Terraform publication; runtime selection and overrides cannot use a
reserved entry. This does not remove Azure permissions.

Deploy compatible Tools and registry consumers before NEW tagged BAMI publication:
older Tools rejects the extra field. The registry owns the exact root
`.reserved-test-subscriptions.json` map and protected reserved-environment
workflow. Native Tools e2e fails before deployment for mapped non-General cases;
it does not prepare HCI resources or bypass that workflow's locks. No new pool
variable is introduced, and protected legacy values are not rewritten.

Group names come from flat `repositoryGroups[].entraGroups` arrays in the
[central configuration](repository-config/config.json), not environment IDs
or capability flags. Matching lists accumulate and deduplicate; they do not
override defaults. The default adds `avm-test-entra-readers` and
`avm-test-management-group-owners` to every repository test identity. The separate
`fabric` group adds `avm-test-entra-fabric-admins` only for
`avm-ptn-unified-data-platform`. Terraform resolves each arbitrary configured
display name uniquely in the BAMI tenant and manages only individual
membership edges. The controller never joins these groups. See
[group access and migration](repository-sync/README.md#bami-group-access-and-migration).

Terraform sync uses dedicated per-repository identities, never the controller
or Bicep client as a test identity. It publishes repository **variables**
`ARM_TENANT_ID`, `ARM_CLIENT_ID`, and `TEST_SUBSCRIPTION_IDS`. These noncredential
settings take precedence over their legacy secrets in compatible Terraform
consumers. Dependabot secret mirrors remain managed because Dependabot
configuration has no variables context. All other credentials, explicit E2E
overrides, and subscription-vending secrets retain their existing behavior.
Legacy Actions secrets are removed from Terraform state without deletion:
update the managed caller pin and verify the three variables against the
canonical settings before deleting only those three Actions secrets as a
one-off cleanup. Never delete the Dependabot mirrors. Variables are not masked
in workflow logs; verification should report matches, not the pool JSON.
Existing same-named variables must be imported into their new Terraform
addresses before applying; the GitHub provider's variable creation is not an
upsert. Start with one approved repository and verify before any fleet rollout.
There is no fallback to retired-tenant settings. See the
[unified ownership and execution prerequisites](repository-sync/README.md#unified-bami-ownership).

The `examples-test` GitHub environment no longer receives an Azure federated
credential. Normal reconciliation deletes only the existing
`module-examples-test` credential on each verified Terraform test identity.
The `examples-test-execution`, `pr-check`, `integration-test`, and Tools
validation credentials keep their names and addresses. Older callers that
authenticate in `examples-test` must update their managed workflow files;
the retired credential is not retained for compatibility.

### Terraform PR test gates

The reusable Terraform workflow runs PR checks, unit tests and integration
tests automatically. The E2E labels let contributors open a PR early, run the
fast checks while iterating, then start deployment tests only when ready,
reducing unnecessary cloud cost and runtime.
`PR: Run Required E2E Tests` authorizes existing `examples/default` or
`examples/defaults` baseline scenarios and `examples/waf-aligned`. Both baseline
variants run as required if present; the missing-baseline warning is emitted
only when neither exists. `PR: Run All E2E Tests` authorizes both required and
optional runnable examples, matching Bicep. Every selected test must pass the
single `Report check status` merge gate, including optional tests when
requested. Missing required scenarios are reported without requiring modules
to add them yet; an existing required scenario cannot bypass validation with
`.e2eignore`.

The PR-check caller handles `opened`, `reopened` and `synchronize`. A read-only
label observer handles `labeled` and `unlabeled` for either E2E label; its trusted
rerun handler reruns only the matching PR-check workflow for the unchanged live
head. The full rerun refreshes validation and report checks, reading live labels
instead of the original event snapshot. Removing the last E2E label reruns
non-E2E checks with deployment tests deferred; it does not stop cloud work
already authorized. The refreshed merge gate still fails unless existing required
E2E tests are authorized and pass. Labels persist across commits, but
results must be produced for the new revision.
Manual dispatch retains both E2E tiers. Merge queues are not supported: callers
must omit `merge_group`, and legacy merge-group invocations cannot access cloud
credentials and fail the gate explicitly. Do not require a merge queue for
these repositories.
Forks receive unprivileged checks only and need a same-repository release-branch
handoff before authenticated validation can satisfy the merge checks.

When required tests lack authorization, the merge gate fails with an actionable
run summary and Actions error naming both labels, and creates or updates one
bot-owned PR comment. Required tests must run and pass before merging; removing
labels cannot bypass them. Selected optional tests must also pass.
Forks receive the summary and handoff guidance without
attempting a write with their read-only token. Callers must grant
`pull-requests: write`; only the reporting job uses that permission.
When no required examples exist, the summary and sticky comment warn that their
absence is not yet a merge failure. They explain that the Required label selects
no tests and the All label is needed for optional examples; the feedback does not
claim that selected tests passed.

Both ecosystems delegate gate reporting, summaries and sticky PR feedback to
the Tools `report-check-status` action. Its trusted PowerShell implementation
owns comment pagination, bot ownership, current-head/label guards and permission
failures; callers supply job results and ecosystem-specific enforcement inputs.
The reporting job does not check out or execute PR code.

Repository sync requires `run managed workflow / Report check status` from
GitHub Actions on the default branch. The managed caller must retain the
display name `run managed workflow` and the label observer and rerun workflows.

Terraform test environments do not require reviewers. Environment names,
resource addresses, OIDC federation and pull-request review rules are unchanged.

E2E selection assigns subscriptions before creating the matrix, with job names
`E2E test (required|optional): <example> - <subscription>`, matching Bicep.
Only General-pool indices and display names cross job boundaries. Execution
resolves the selected index against the same shuffled pool and retains
environment-specific subscription overrides. An override outside that pool is
displayed as `subscription override`; a fallback without a name is displayed as
`subscription`, without exposing a subscription ID in the matrix.

Bicep variable sync validates the lifecycle-owned shared values and publishes
only generated module maps after identity provisioning. Configured Entra names
are not Bicep target Variables.
See [Bicep test identities](bicep-test-tenant-sync/README.md) for module inventory,
group exceptions and rollout boundaries.

| BAMI source field | Consumer target Variable |
| --- | --- |
| `TEST_BAMI_TENANT_ID` | `VALIDATE_TENANT_ID` |
| `TEST_BAMI_BICEP_CLIENT_ID` | `VALIDATE_CLIENT_ID` |
| `TEST_BAMI_SUBSCRIPTION_IDS` | `VALIDATE_SUBSCRIPTION_IDS` |
| `TEST_BAMI_MANAGEMENT_GROUP_ID` | `VALIDATE_MANAGEMENT_GROUP_ID` |
| `TEST_BAMI_PERSISTENT_SUBSCRIPTION_ID` | `VALIDATE_PERSISTENT_SUBSCRIPTION_ID` |
| Derived from `TEST_BAMI_TENANT_ID` and the sole `Azure Local` subscription | `HCI_IMAGE_RECEIPT_STORAGE_ACCOUNT` |

Tools manages only `VALIDATE_MODULE_CLIENT_IDS`,
`VALIDATE_MODULE_SUBSCRIPTION_CLEANUP_MANAGEMENT_GROUP_IDS`, and
`VALIDATE_MODULE_BILLING_SCOPES`. Lifecycle-owned execution variables, old
`TEST_BAMI_*` aliases, the retired `TEST_BAMI_MODULE_PATHS` selector, and
legacy customer keys are outside the write allowlist. The publisher neither
writes nor deletes them and never reads or writes Secrets.

`HCI_IMAGE_RECEIPT_STORAGE_ACCOUNT` is deterministic: `sthcircp` followed by
the first 13 lowercase hexadecimal characters of SHA-256 over
`"<canonical tenant D GUID>|<canonical Azure Local subscription D GUID>"`.
The source bundle must contain exactly one `tag: "Azure Local"` entry. Routine
sync may replace a present HCI receipt binding only with this derived value;
an old or ad hoc name is never adopted, and sync neither inspects, deletes nor
migrates storage at either the old or new account name.

Tools rejects incomplete or malformed source bundles before publication.
Reserved-subscription and identity separation checks are unchanged.
These checks do not prove that separately
published source values came from the same publication; a complete but mixed
bundle may still pass structural validation.
Successful variable readback is not proof of Azure authentication or permissions.
Bicep activation also requires its own execution-identity federated credential
for the intended subject
`repository_owner_id:6844498:repository_id:447791597:environment:avm-validation`.
Source validation does not verify that credential or runtime login; never reuse
the Tools-controller credential as the Bicep execution identity.

### Bicep variable publication

Monorepo Identities reconciles both Bicep and Terraform module identities every
four hours from 02:33 UTC. Before OIDC it validates the same lifecycle-owned
control and shared-variable contract from `Azure/avm` and
`Azure/bicep-registry-modules`. It publishes only the module maps after a
successful apply. Its Terraform matrix entry uses a separate
`terraform-module-identities.tfstate` blob on the same backend and verifies
tracked root `metadata.json` on protected Azure/avm `main` plus additions in
open same-repository PRs. Terraform folder groups cannot opt into
`azureLocalEnvironment` until that identity path supports it. Manual dispatch
defaults `plan_only` to `true`.

Group membership creation waits 60 seconds after a managed identity's principal
is created or replaced. The first plan after adding this delay to an existing
dedicated Bicep identity adds only a local timer for that identity; it does not
change the identity, federation, or memberships. Bootstrap identities reused
from outside the module get no timer, and unchanged later runs do not wait.
Monorepo identity applies allow up to one hour for batched propagation waits
without increasing Terraform parallelism.
The workflow serializes writes through its shared concurrency group. The App
needs Actions Variables read on both `Azure/avm` and
`Azure/bicep-registry-modules`, plus write on each destination only for the
module maps it publishes. Its variable tokens have no content, secret, workflow,
or pull-request write permission.
The pinned action's [generic permission-input parser](https://github.com/actions/create-github-app-token/blob/bcd2ba49218906704ab6c1aa796996da409d3eb1/lib/get-permissions-from-inputs.js)
maps the step-local `INPUT_PERMISSION-ACTIONS-VARIABLES: write` environment
entry to `actions_variables: write`. These token steps use this explicit path
because the pinned action's manifest omits the corresponding `with` input.
This avoids unsupported-input warnings without granting general Actions write
access or inheriting all App permissions. Preserve this parser behavior when
updating the action pin; do not use `permission-variables` or omit the scope.

### Terraform monorepo variable publication

The shared identity workflow is the only writer of Azure/avm `TEST_CLIENT_IDS`.
The lifecycle pipeline owns `TEST_SUBSCRIPTION_IDS` and `ARM_TENANT_ID`.
On protected Tools `main`, it preflights the target-scoped Variables token and
BAMI tenant/pool agreement, applies the
verified saved plan, then replaces the entire path-keyed `TEST_CLIENT_IDS` map
and verifies it by readback. The lifecycle-owned subscription pool is matched
but not rewritten. The live inventory can retire paths absent from both
protected main and qualifying open PRs; repo sync does not retire standalone
identities at this stage.

Before merging the cutover, temporarily disable `repository-management-sync.yml`
and `terraform-publish.yml` in Tools. Let all active runs finish or cancel them,
including queued and waiting runs. Do not rerun old revisions after the merge.
The manual Terraform apply checks both workflows again and blocks active runs
on any different Tools SHA. Scheduled applies skip this cutover check so normal
repo-sync or publication overlap does not delay identity reconciliation.
Confirm the workflow and backend authorizations
and the App's Azure/avm Actions Variables grant. Review a plan-only run, then
with explicit approval dispatch on protected `main` with `ecosystem` set to
`Terraform` and `plan_only` cleared.
Verify the map and pool before bumping the Azure/avm Tools pin once, passing
`module-client-ids: ${{ vars.TEST_CLIENT_IDS }}` to the initializer in the same
caller change, and smoke-testing the replacement identities. Re-enable repo sync
and publication on the new Tools revision. Scheduled Terraform runs apply on
protected Tools `main`.

### Bicep publication contracts

The retired Bicep CODEOWNERS job and its merge behavior are not part of this
workflow. BAMI-selected Terraform repositories also attempt preparation during
normal sync, including scheduled applies, subject to their existing prerequisites.

[Invoke-BicepTestTenantSync.ps1](bicep-test-tenant-sync/scripts/Invoke-BicepTestTenantSync.ps1)
defaults to a read-only plan. Standalone publication requires an explicit,
operator-approved `-Apply`; `-PlanOnly:$false` is rejected, and `-Apply -WhatIf`
is write-free. The script uses eight named environment variables, plus
`GH_TOKEN`; it accepts no target or configuration override.
The optional `-ModuleClientIdPath` reads the compact JSON produced by the
identity job. Existing mappings may gain modules but cannot lose paths or
change existing client IDs, except through the separately verified naming
transition. Existing execution identities remain immutable; only the narrow
subscription-tag update below is allowed.

All eight source values are required even for plans. The publisher treats
upstream BAMI execution as always active: a changed present execution identity
stops publication, including plans, before any write. Pool metadata may change
only after both complete inventories validate, with the same ordered IDs and
exact names and all other execution fields present and unchanged. Added, removed,
reordered, renamed or retargeted subscriptions fail. A historical untagged source
cannot erase an existing non-General reservation; resolve that maintenance
conflict explicitly. Unchanged effective tags preserve the existing JSON bytes.
Missing variables may be
initialized only when every present value matches. Retargeting requires
coordinated maintenance outside this routine publisher; there is no selector
deactivation route. Each write has a snapshot preflight and readback, followed
by complete execution-value verification and a final snapshot check.

Migration is held for coordinated review and live authorization: merge and
publish the generic-variable publisher first to stage and verify the complete
five-variable bundle, then switch consumers, then drain old code before
separately authorized cleanup of obsolete names. Old aliases and maintenance
inputs remain untouched while staging. If a generic target already contains a
different identity or inventory, publication fails closed; there is no migration flag or
retarget bypass.

Do not run other variable writers alongside the serialized workflow. GitHub
variables cannot be updated conditionally as one transaction: snapshot checks
detect observed edits but cannot eliminate races between reads and writes.
Failures never trigger write retries or rollback. Even a matching readback
after a lost response is reported as an error, so a failed run may already have
written some execution values. Inspect the consumer before retrying. `Published`
means verified variable contents, not working Azure authentication.

After an acknowledged write, an unchanged pre-write snapshot permits at most
three additional GETs after 5, 10 and 15 seconds. Other observed changes,
unexpected values or timestamps, failed reads and unacknowledged writes still
stop immediately. Every read retains the same strict comparison; this bounded
wait does not retry writes or bypass complete and final verification.

## Terraform CODEOWNERS

Repository sync renders [CODEOWNERS.template](repository-sync/CODEOWNERS.template)
from [repository configuration](repository-config/config.json). Matching groups,
including the wildcard `default` group, contribute
`codeOwnersFileProtectionTeams` for the `.github/CODEOWNERS` rule. No wildcard
module-owner rule is generated: normal pull-request reviewers are resolved from
each module's `metadata.json` by repository reviewer routing. Teams are
deduplicated and qualified with the target organization; an empty team list
omits the administrative rule.

The final rule is always
`metadata.json @Azure/azure-verified-modules-engineering-owners @Azure/azure-verified-modules-module-owners`, including when
configured team lists are empty. The unrooted basename covers root and child
metadata files; other files retain their configured owners. The teams are
alternatives: approval from either team satisfies code-owner review, not both.

Review enforcement also requires the existing active ruleset's
`require_code_owner_review = true` and visible teams with repository write
access. Default Terraform configuration grants both teams `push` without
adding environment approvals; the existing CODEOWNERS-file rule remains
engineering-only. Neither the template nor its generation grants or broadens
the existing AVM App bypass; authorized operators must verify these
prerequisites before rollout.

Repository groups may set `pullRequestBypassTeams` to a list of configured team
slugs. Terraform resolves their team IDs and grants a pull-request-only bypass
of the main branch ruleset alongside the existing AVM App. Only
`canary-ring-0` sets this list, to
`azure-verified-modules-engineering-owners`, so only
`avm-ptn-example-repo` gets the team bypass. It covers all pull-request rules,
not just approvals; it does not allow direct pushes or bypass tag rulesets.

The generated file replaces stale content or creates a missing file after
`avm pre-commit` succeeds, in the same temporary checkout and publication flow.
Plan-only runs show local drift without publishing. Edit the configuration or
template here, not the generated files in individual module repositories.

## Staged managed-file rollout rings

Managed files live in [`Azure/azure-verified-modules-managed-files`](https://github.com/Azure/azure-verified-modules-managed-files)
under `terraform`, one folder per file group. A repository receives `root` plus
every overlay declared by the repository groups it belongs to, applied in
`order`; higher `order` wins. The narrowest ring therefore carries the highest
`order`.

| Ring | Directory | Repositories | `order` |
| ---- | --------- | ------------ | ------- |
| 0 | `terraform/canary-ring-0` | `avm-ptn-example-repo` only | 20 |
| 1 | `terraform/canary-ring-1` | the ten canary repositories | 10 |
| – | `terraform/root` | every managed repository | base |

Author a risky change in `canary-ring-0`, then promote it a ring at a time:

```pwsh
git mv terraform/canary-ring-0/<path> terraform/canary-ring-1/<path>
git mv terraform/canary-ring-1/<path> terraform/root/<path>
```

A file's directory is the only thing that selects its audience, so promotion
never edits the repository group config and never changes cohort membership.

**Promote by moving, never by copying.** Overlays beat `root`, so a copy left
behind in a higher ring keeps overriding `root` for that ring's repositories. The
symptom is that every repository picks up the change except the one used to test
it.

Each group folder also carries a reserved `_config.json` that is never synced
into a target repository. It declares the group's `description`, its
`deletedFiles`, and its `managedLines`. To stop shipping a file everywhere, add
it to the `deletedFiles` array in the relevant group's `_config.json`. That both
suppresses the file and removes any copy already present in the target
repository.
