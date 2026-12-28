# Repository sync

Repository sync manages GitHub configuration and BAMI test identities through
one Terraform root, one `<repoId>.tfstate`, and one saved plan/apply per
repository. The GitHub and Azure child modules remain separate for organization.
The backend in TME uses its own state-only identity; AzAPI/AzureAD use BAMI.

The [one-time TME state bootstrap record](https://msft.ghe.com/azure-cloud-native/Azure-Verified-Modules-Tooling-BAMI/blob/main/bootstrap/terraform/repository-sync-state/README.md)
documents the already-deployed resource group, storage account, container, and
federated state-only managed identity. It is retained in the private BAMI
tooling repository and is not the live repo-sync identity implementation or a
routine deployment path. Its local bootstrap state was discarded; live
repo-sync state remains in the TME container.

## Authentication and configuration

The state identity and storage settings below are GitHub **`avm` environment
variables**, not secrets. BAMI inputs are read from the two consumer
repositories and are not accepted from this environment.

| Settings | Purpose |
| --- | --- |
| `ARM_BACKEND_CLIENT_ID`, `ARM_BACKEND_TENANT_ID`, `ARM_BACKEND_SUBSCRIPTION_ID` | TME state-only identity |
| `ARM_BACKEND_STORAGE_ACCOUNT_NAME`, `ARM_BACKEND_STORAGE_CONTAINER_NAME` | TME state location, selected with the state identity |

Set all five `ARM_BACKEND_*` values together. The workflow and sync command
reject missing or partial backend configuration before repository mutations;
provider identity and storage aliases are not fallbacks. The shared backend
is required for normal BAMI sync. Direct calls to
`Invoke-RepositorySync.ps1` must supply `stateTenantId`, `stateSubscriptionId`,
`stateClientId`, `stateStorageAccountName`, and `stateContainerName`.
Repository-creation mode continues to use a local backend without these values.

Before OIDC or mutation, protected sync workflows mint read-only Actions
Variables tokens scoped separately to `Azure/avm` and
`Azure/bicep-registry-modules`. They read `TEST_BAMI_SYNC_CONFIG`, the shared
`Azure/avm` tenant/pool variables, and the Bicep shared variables; exact keys,
GUIDs, subscription pools, control bindings, and the derived HCI storage account
are validated as one contract. Old Tools-environment `TEST_BAMI_*` values are
not fallbacks.

The sync script passes the complete backend configuration through `terraform init
-backend-config`, together with Entra/OIDC authentication and disabled CLI/MSI
fallback. This works with released Terraform: these workflow variables do not
require native Terraform support for backend-specific environment variables.

The runtime does not accept a state resource-group name. Entra/OIDC access
uses the standard blob endpoint with `lookup_blob_endpoint=false`. The deployed
resource group is needed for bootstrap and management, not runtime state access.

Only non-secret identifiers and authentication flags are persisted in backend
configuration and plans. GitHub provides fresh OIDC tokens for both identities;
never pass tokens, SAS credentials, or account keys through `-backend-config`.
The state UAMI trusts the same repository-ID/`avm` environment subject as the
existing provider UAMI, in its own tenant.

Ordinary workers sign Azure CLI in with the state-only identity for scoped
lock inspection and recovery. Native Terraform still uses explicit OIDC
backend authentication, not CLI fallback. Providers use
the verified BAMI tenant, administration subscription, and controller from the
settings bundle; old `ARM_CLIENT_ID`, `ARM_TENANT_ID`, `ARM_SUBSCRIPTION_ID`
and legacy subscription/group inputs are no longer source requirements.
Keep workflow concurrency at one active run and
do not run another state writer outside that workflow.

Pause this workflow through GitHub's workflow disable control, not a repository
variable. Disabling stops manual dispatch as well as automatic runs.
Re-enabling permits scheduled and repository-dispatch applies too; obtain
approval for that consequence before running manual canaries.

## Terraform monorepo cutover

A valid metadata file on `Azure/avm` `main` selects `publishing-only` when
its module ID and repository match the sync destination. Sync binds policy
writes to the destination's verified GitHub repository ID. Absence keeps an
unmigrated repository in `legacy`. A repository that previously recorded
`AVM_TERRAFORM_MONOREPO_MIGRATION=publishing-only` fails closed if that metadata
disappears.

Publishing-only sync skips module authoring and copies only the configured
allowlist under `repository-sync/publishing-files/`: `LICENSE`, `SECURITY.md`,
`CONTRIBUTING.md`, `CODE_OF_CONDUCT.md`, and `SUPPORT.md`. These centrally
managed files are added when missing and overwritten when their contents differ.
Publishing-only sync reduces existing team write, maintain, and admin grants
to triage without raising read grants. Even the AVM App cannot rewind or
delete the default branch, or change an existing tag.

Terraform publication preparation overlays the same reviewed policy files and
verifies the projected Git tree before Terraform initialization. Validation
must use a disposable copy, not the candidate tree.

Publishing-only sync writes the persistent migration marker and retires the
dedicated standalone test identity, its federated credentials and individual
group memberships, and its Actions variable and Dependabot secret test
settings. It uses the existing Terraform state and
`repository-sync-state-<moduleId>` lock. Azure/avm test identities and
unmigrated repositories are unaffected.

Before merging the metadata-dependent sync workflow, release Avm.Authoring
with `Get-AvmTerraformMonorepoModuleIndex` to PowerShell Gallery using the
[maintainer release procedure](../../CONTRIBUTING.md#8-cut-a-release-maintainers-only).
Scheduled and repository-dispatch sync use the released package and stop if
it lacks the index command. Manual previews can use the workflow checkout.

The `Azure/avm` repository's
[v1+ tag ruleset](../../CONTRIBUTING.md#approve-terraform-monorepo-releases)
is separate from standalone repo sync. The publishing workflow is deferred.

### Azure/avm workflow callers

Replace each `REVIEWED_TOOLS_SHA` with the same reviewed Tools commit SHA.
Require the top-level **Report check status** and
**Release labels / Validate release labels** from GitHub Actions, plus
**label-check (Status: Do Not Merge :no_entry:)**. No path filters: the
aggregate must report even for an empty matrix.
The merge-hold workflow must run for fork PRs and reevaluate the same commit
when the hold label changes. Inbound fork PRs run through `check`; GitHub withholds
secrets and the Terraform runtime does not admit Azure-backed tests.
The initializer prepares one runtime for all modules. The module workflow
groups required and optional E2E jobs by example, as Bicep does. The aggregate
publishes one PR comment for same-repository runs; fork feedback stays in the run.
After changing the shared Terraform runtime, run `.\build.ps1 workflow-generate`
to refresh the three monorepo workflows. Workflow tests check that they are current.

#### `.github/workflows/pr-check.yml`

```yaml
name: ".Module - PR Check"

on:
  workflow_dispatch:
    inputs:
      modulePaths:
        type: string
        description: "Module path or comma-separated module paths"
        required: true
      authoringSource:
        type: choice
        description: "Where to obtain the Avm.Authoring PowerShell module."
        required: true
        default: gallery
        options:
          - gallery
          - repo
      authoringRef:
        type: string
        description: "Avm.Authoring reference: gallery uses a package version; repo uses a Tools ref (writing runs require its commit on Tools main; dry runs allow other refs)."
        required: false
  pull_request:
    types:
      - opened
      - reopened
      - synchronize

permissions: {}

jobs:
  initialize:
    name: "Initialize module checks"
    runs-on: ubuntu-latest
    permissions:
      contents: read
      issues: read
    outputs:
      hasModules: ${{ steps.initialize.outputs.hasModules }}
      moduleMatrix: ${{ steps.initialize.outputs.moduleMatrix }}
      targetCommit: ${{ steps.initialize.outputs.targetCommit }}
      authoringArtifact: ${{ steps.initialize.outputs.authoringArtifact }}
      requiredRequested: ${{ steps.initialize.outputs.requiredRequested }}
      optionalRequested: ${{ steps.initialize.outputs.optionalRequested }}
    steps:
      - name: "Prepare module checks"
        id: initialize
        uses: Azure/azure-verified-modules-tools/.github/actions/terraform-pr-check-initializer@REVIEWED_TOOLS_SHA
        with:
          tools-ref: REVIEWED_TOOLS_SHA
          module-client-ids: ${{ vars.TEST_CLIENT_IDS }}
          modulePaths: ${{ inputs.modulePaths || '' }}
          authoringSource: ${{ inputs.authoringSource || 'gallery' }}
          authoringRef: ${{ inputs.authoringRef || '' }}

  check:
    name: "Module checks: ${{ matrix.modulePath }}"
    needs: initialize
    if: needs.initialize.outputs.hasModules == 'true' && !(github.event_name == 'workflow_dispatch' && github.event.repository.fork)
    permissions:
      contents: read
      id-token: write
      issues: read
    strategy:
      fail-fast: false
      matrix: ${{ fromJSON(needs.initialize.outputs.moduleMatrix) }}
    uses: Azure/azure-verified-modules-tools/.github/workflows/terraform-monorepo-module.yml@REVIEWED_TOOLS_SHA
    with:
      toolsRef: REVIEWED_TOOLS_SHA
      authoringArtifact: ${{ needs.initialize.outputs.authoringArtifact }}
      moduleId: ${{ matrix.moduleId }}
      modulePath: ${{ matrix.modulePath }}
      moduleType: ${{ matrix.moduleType }}
      environmentName: ${{ matrix.environmentName }}
      approvedModuleSha: ${{ needs.initialize.outputs.targetCommit }}
    secrets: inherit

  check-fork:
    name: "Fork module checks: ${{ matrix.modulePath }}"
    needs: initialize
    if: needs.initialize.outputs.hasModules == 'true' && github.event_name == 'workflow_dispatch' && github.event.repository.fork
    permissions:
      contents: read
      id-token: write
      issues: read
    strategy:
      fail-fast: false
      matrix: ${{ fromJSON(needs.initialize.outputs.moduleMatrix) }}
    uses: Azure/azure-verified-modules-tools/.github/workflows/terraform-monorepo-module.yml@REVIEWED_TOOLS_SHA
    with:
      toolsRef: REVIEWED_TOOLS_SHA
      authoringArtifact: ${{ needs.initialize.outputs.authoringArtifact }}
      moduleId: ${{ matrix.moduleId }}
      modulePath: ${{ matrix.modulePath }}
      moduleType: ${{ matrix.moduleType }}
      environmentName: ${{ matrix.environmentName }}
      approvedModuleSha: ${{ needs.initialize.outputs.targetCommit }}

  module-gate:
    name: "Report check status"
    if: always()
    needs: [initialize, check, check-fork]
    runs-on: ubuntu-latest
    permissions:
      pull-requests: write
    steps:
      - name: "Evaluate and report check status"
        uses: Azure/azure-verified-modules-tools/.github/actions/report-check-status@REVIEWED_TOOLS_SHA
        with:
          ecosystem: terraform
          results: ${{ toJSON(needs) }}
```

#### `.github/workflows/pr-check-release-labels.yml`

This check reads live labels, changed paths, and release notes on same-repository
and fork PRs. Changes to `tf/` require exactly one `major`, `minor`, or `patch`
label and a title the Terraform release parser accepts; other PRs must have no
bump labels. Edits and label changes do not start a new `.Module - PR Check`
suite. The separate semantic-title workflow remains unchanged.
The release-label check context is
`Release labels / Validate release labels`.

```yaml
name: ".Module - Release Labels"

on:
  pull_request:
    types:
      - opened
      - reopened
      - synchronize
      - edited
      - labeled
      - unlabeled

permissions: {}

jobs:
  release-labels:
    name: "Release labels"
    permissions:
      contents: read
      pull-requests: read
    uses: Azure/azure-verified-modules-tools/.github/workflows/terraform-pr-release-labels.yml@REVIEWED_TOOLS_SHA
```

#### `.github/workflows/upgrade-test.yml`

Optional. `PR: Run Upgrade Tests` on a same-repository PR runs
`avm test upgrade` for each changed module and reports every module in one PR
comment; pushes run it again while the label stays. It is not part of the PR
check, so an upgrade test never delays **Report check status** or an E2E label.
A dispatch tests the modules it names and reports in the job summaries.

```yaml
name: ".Module - Upgrade Test"

on:
  workflow_dispatch:
    inputs:
      modulePaths:
        type: string
        description: "Module path or comma-separated module paths"
        required: true
      authoringSource:
        type: choice
        description: "Where to obtain the Avm.Authoring PowerShell module."
        required: true
        default: gallery
        options:
          - gallery
          - repo
      authoringRef:
        type: string
        description: "Avm.Authoring reference: gallery uses a package version; repo uses a Tools ref."
        required: false
  pull_request:
    types:
      - labeled
      - synchronize

permissions: {}

jobs:
  initialize:
    name: "Initialize upgrade tests"
    if: >-
      github.event_name == 'workflow_dispatch' ||
      (
        github.event.pull_request.head.repo.full_name == github.repository &&
        contains(github.event.pull_request.labels.*.name, 'PR: Run Upgrade Tests') &&
        (github.event.action == 'synchronize' || github.event.label.name == 'PR: Run Upgrade Tests')
      )
    runs-on: ubuntu-latest
    permissions:
      contents: read
      issues: read
    outputs:
      hasModules: ${{ steps.initialize.outputs.hasModules }}
      moduleMatrix: ${{ steps.initialize.outputs.moduleMatrix }}
      targetCommit: ${{ steps.initialize.outputs.targetCommit }}
      authoringArtifact: ${{ steps.initialize.outputs.authoringArtifact }}
    steps:
      - name: "Prepare upgrade tests"
        id: initialize
        uses: Azure/azure-verified-modules-tools/.github/actions/terraform-pr-check-initializer@REVIEWED_TOOLS_SHA
        with:
          tools-ref: REVIEWED_TOOLS_SHA
          module-client-ids: ${{ vars.TEST_CLIENT_IDS }}
          modulePaths: ${{ inputs.modulePaths || '' }}
          authoringSource: ${{ inputs.authoringSource || 'gallery' }}
          authoringRef: ${{ inputs.authoringRef || '' }}

  upgrade:
    name: "Upgrade tests: ${{ matrix.modulePath }}"
    needs: initialize
    if: needs.initialize.outputs.hasModules == 'true'
    permissions:
      contents: read
      id-token: write
    strategy:
      fail-fast: false
      matrix: ${{ fromJSON(needs.initialize.outputs.moduleMatrix) }}
    uses: Azure/azure-verified-modules-tools/.github/workflows/terraform-monorepo-upgrade.yml@REVIEWED_TOOLS_SHA
    with:
      toolsRef: REVIEWED_TOOLS_SHA
      authoringArtifact: ${{ needs.initialize.outputs.authoringArtifact }}
      moduleId: ${{ matrix.moduleId }}
      modulePath: ${{ matrix.modulePath }}
      moduleType: ${{ matrix.moduleType }}
      environmentName: ${{ matrix.environmentName }}
      approvedModuleSha: ${{ needs.initialize.outputs.targetCommit }}
    secrets: inherit

  report:
    name: "Report upgrade tests"
    needs: [initialize, upgrade]
    if: always() && github.event_name == 'pull_request' && needs.upgrade.result != 'skipped'
    runs-on: ubuntu-latest
    permissions:
      pull-requests: write
    steps:
      - name: "Report upgrade tests"
        uses: Azure/azure-verified-modules-tools/.github/actions/report-upgrade-tests@REVIEWED_TOOLS_SHA
        with:
          modules: ${{ needs.initialize.outputs.moduleMatrix }}
```

#### `.github/workflows/pr-check-label-observer.yml`

As in Bicep, the E2E observer requests a rerun of the existing same-repository
PR-check suite. Bump and unrelated labels do not request a rerun.

```yaml
name: ".Module - PR Check Label Observer"

on:
  pull_request:
    types:
      - labeled
      - unlabeled

permissions: {}

jobs:
  observe-labels:
    if: github.event.pull_request.head.repo.full_name == github.repository
    uses: Azure/azure-verified-modules-tools/.github/workflows/pr-check-label-observer.yml@REVIEWED_TOOLS_SHA
```

#### `.github/workflows/pr-check-label-rerun.yml`

```yaml
name: ".Module - PR Check Label Rerun"

on:
  workflow_run:
    workflows:
      - ".Module - PR Check Label Observer"
    types:
      - completed

permissions: {}

jobs:
  rerun-pr-check:
    permissions:
      actions: write
      contents: read
      issues: read
      pull-requests: read
    uses: Azure/azure-verified-modules-tools/.github/workflows/pr-check-label-rerun.yml@REVIEWED_TOOLS_SHA
    with:
      tools-ref: REVIEWED_TOOLS_SHA
      observer-workflow-path: ".github/workflows/pr-check-label-observer.yml"
```

#### `.github/workflows/release.yml`

The selector and tag writer both require `TerraformMonorepoRelease = 8`
and `TerraformMonorepoReleaseNotes = 1`. Update the caller pins after a
compatible Avm.Authoring package is available in the configured source.

After creating or verifying the approved tag, the release job writes a
GitHub Release in `Azure/avm` using `GITHUB_TOKEN` and the same approved
notes. The tag is the title, and breaking changes are called out explicitly.
Terraform uses Releases instead of Bicep's `CHANGELOG.md` because the version
is computed from PR labels at release time. If Release creation fails after
the tag push, rerun the **failed job** while its target is still current
`main`. A published Release with the same body is a no-op; the job does not
overwrite a conflicting Release. If `main` has moved, an authorized owner
can recover the missing Release manually. Use the same fallback if the
proposal digest changed after tagging even though `main` did not move.
Compare the remote annotated tag and peeled commit to the approved run,
including the digest in the annotation. Recover the notes after the blank
line following the digest into `$notesFile` without rebuilding them from
current PRs. Verify the Release is absent, then run
`gh release create $tag --repo Azure/avm --verify-tag --latest=false "--title=$tag" --notes-file $notesFile`.
This does not publish to the Terraform Registry.

```yaml
name: ".Module - Release"

on:
  workflow_dispatch:
    inputs:
      modulePath:
        type: string
        description: "One or more exact Terraform module paths, comma- or newline-separated (blank selects all modules and requires approval)."
        required: false
      targetCommit:
        type: string
        description: "Optional full lowercase SHA of the current Azure/avm main commit to release from. Leave blank to use the dispatched main SHA; the run fails if main has advanced."
        required: false
      dryRun:
        type: boolean
        description: "Preview the exact release proposals without creating tags or GitHub Releases."
        required: false
        default: false
      authoringSource:
        type: choice
        description: "Where to obtain the Avm.Authoring PowerShell module."
        required: true
        default: gallery
        options:
          - gallery
          - repo
      authoringRef:
        type: string
        description: "Avm.Authoring reference: authoringSource=gallery uses a package version (blank = latest); authoringSource=repo uses a tools SHA, tag or branch (blank = latest stable tag)."
        required: false
permissions: {}

jobs:
  initialize:
    name: "Select pending module releases"
    permissions:
      contents: read
      pull-requests: read
    uses: Azure/azure-verified-modules-tools/.github/workflows/terraform-release.yml@REVIEWED_TOOLS_SHA
    with:
      initializeOnly: true
      authoringSource: ${{ inputs.authoringSource || 'gallery' }}
      authoringRef: ${{ inputs.authoringRef || '' }}
      targetCommit: ${{ inputs.targetCommit || '' }}
      modulePath: ${{ inputs.modulePath || '' }}
      dryRun: ${{ inputs.dryRun }}

  release:
    name: "${{ matrix.modulePath }}"
    needs: initialize
    if: needs.initialize.result == 'success' && !inputs.dryRun && needs.initialize.outputs.hasModules == 'true'
    permissions:
      contents: write
      pull-requests: read
    strategy:
      fail-fast: false
      matrix: ${{ fromJSON(needs.initialize.outputs.moduleMatrix) }}
    uses: Azure/azure-verified-modules-tools/.github/workflows/terraform-module-runtime-release.yml@REVIEWED_TOOLS_SHA
    with:
      modulePath: ${{ matrix.modulePath }}
      expectedTag: ${{ matrix.expectedTag }}
      expectedProposalId: ${{ matrix.proposalId }}
      targetCommit: ${{ needs.initialize.outputs.targetCommit }}
      authoringArtifact: ${{ needs.initialize.outputs.authoringArtifact }}
```

#### `.github/workflows/platform.on-pull-request-check-labels.yml`

```yaml
name: .Platform - Check Labels

on:
  pull_request:
    types:
      - opened
      - labeled
      - unlabeled
      - synchronize

jobs:
  label-check:
    runs-on: ubuntu-latest
    strategy:
      matrix:
        labels:
          - "Status: Do Not Merge :no_entry:"
    permissions:
      issues: write
      pull-requests: write
    steps:
      - uses: mheap/github-action-required-labels@23e10fde7e062233401931a0eece796cd9bf3177 # v5.6.0
        with:
          mode: exactly
          count: 0
          labels: ${{ matrix.labels }}
          add_comment: true
          message: "This PR is being prevented from merging because it is pending on label: ${{ matrix.labels }}."
```

The shared identity workflow publishes the `TEST_CLIENT_IDS` repository
variable. A valid entry for the canonical module path admits authenticated
checks in `avm-validation`.
One flexible credential per dedicated test identity binds the shared environment to the
`terraform-monorepo-*.yml` workflow family in Tools and the default immutable
GitHub OIDC subject. Do not customize the Azure/avm subject template.
Unmigrated standalone module federations remain bound to their existing workflow.

Reviewer routing can request owners from validated import PR-head metadata.
A directory in place of import `metadata.json` routes that root to the core
team without blocking routing for other modules on the same PR.
Repository sync, catalog cutover, and publication still use protected `main`.

### One-off import procedure

Run a bounded batch. Before every live step, the executing session must use
`ask_user` to request Jared's explicit approval for that step. The coordinator
must relay the question to Jared for his answer and must never approve a step on
Jared's behalf.

#### Batch order

1. Pause the repositories with a Tools PR and let in-flight runs finish.
1. Inventory repository, workflow, identity, variable, ref, tag, Release, issue,
   and pull-request state.
1. Use approved JIT admin to create branch and tag freeze rulesets and disable
   Actions; drain the queue before capturing final refs.
1. Open the complete, unfiltered import PR from an `Azure/avm` branch.
1. Dispatch the Terraform identity sync and confirm every path/client pair in
   `TEST_CLIENT_IDS`.
1. Copy any required `TF_VAR_*` repository variables to `Azure/avm`.
1. Add `PR: Run All E2E Tests` once and run every example.
1. Obtain an independent review of history, tag targets, tree fidelity,
   documentation, and idempotency.
1. Merge with `--merge`, not squash or rebase.
1. Normalize and transfer issues before publishing-only sync disables issues
   and pull requests in the legacy repositories.
1. Copy and verify historical annotated tags and Releases. Do not dispatch a
   new module release yet.
1. From Tools `main`, dispatch one repository with all other toggles off:
   `plan_only=true`, review, then `plan_only=false`. Expect about 2 add, 5
   change, and 75 destroy resources. The first apply completes Terraform, then
   its policy-file push is expected to fail while the temporary freeze rulesets
   protect `main`.
1. After verifying the marker and publishing policy, use JIT admin to delete the
   two named freeze rulesets. The apply removes ordinary grants, including an
   earlier JIT grant.
1. Remove the JIT elevation.
1. Rerun the apply; expect Terraform 0/0/0 and a successful shared-policy commit.
1. Open a separate Tools PR to unpause the migrated repositories.
1. Release the new module versions after the legacy baseline tags exist.
1. Allow the automatic catalog and module-list syncs to restore the new
   dropdown entries; no publishing-only gate is required.

The catalog moves a module to `Azure/avm` as soon as its metadata is on
`Azure/avm` `main`. The four-hourly module-metadata-sync publication then runs
module-list sync; module-list sync also runs independently on `13 */6` with an
admin auto-merge. The dropdown can drop new entries for up to ~4h after the
import merges, until the next catalog publication restores them automatically.
Commit-message rewrites must not reinterpret URL fragments as issue references.
They do not rewrite `#N` when preceded by a word character, `.`, `/`, or `-`,
for example
`(?<![A-Za-z0-9_./-])#(?=\d)`.

#### Implementation details

These references support the batch steps above; they do not replace the
per-step approval requirements or define a separate order.
Do not turn the migration into an always-running framework.

- **Batch steps 1-3: pause and inventory.** Isolate the selected repository
   without disabling fleet sync. Add it to a
   group with `syncPaused: true`, such as `migration-paused`, to keep it
   out of fleet matrices. Let its in-flight jobs finish and account for reruns from old
   workflow revisions before freezing. Snapshot repository settings, rulesets,
   Actions, environments, variables, default branch, HEAD, and tags.
- **Batch step 3: freeze.** Apply the temporary branch and tag freeze. It must
   prevent create, update,
   and delete for ordinary identities without adding a broad bypass. Before
   using the intended rule JSON, verify in the live repository API that the
   selected GitHub ruleset capabilities and bypass actor semantics support
   every required operation; the capability is not assumed by Tools.
- **Batch step 3: drain Actions.** Disable Actions and let in-flight runs drain.
   Capture final refs only after
   the queue is empty.
- **Batch steps 4 and 11: import and tags.** Import the reviewed history into
   the exact mapped module path. Resolve every
   existing standalone release to an annotated `<module-path>/X.Y.Z` tag
   in the monorepo. Preserve existing annotation text; for a lightweight
   legacy tag, annotate the new tag with its original repository and ref.
   Leave all legacy tags unchanged. Reject missing objects, collisions,
   divergent aliases, or annotation text that cannot be preserved byte-for-byte.
   Save the annotated tag object, peeled commit and original legacy ref and
   commit in the migration evidence, not in the import PR. Historical tags
   can share a module tree. The latest valid tag is the release baseline; the
   publisher skips versions with a corresponding legacy tag and published
   GitHub Release. Resolve any missing historical Releases during inventory.
- **Batch step 4: clean the import.** In the import PR's final cleanup commit,
   review the legacy doc fragments at
   the module root, in examples, and in submodules. Move useful guidance and
   example descriptions from `_header.md` into the corresponding
   `README.notes.md`. Omit legacy headings and boilerplate; the renderer supplies
   each `Example - <Title>` heading. Remove `.gitignore`, `.terraform-docs.yml`,
   `_header.md`, `_footer.md`, and the duplicated `LICENSE`, `SECURITY.md`,
   `CONTRIBUTING.md`, `CODE_OF_CONDUCT.md`, and `SUPPORT.md` with the other
   standalone scaffolding. The monorepo root `.gitignore` covers Terraform
   working directories, state, and other local artifacts. Keep Terraform
   sources, generated READMEs, metadata, notes sidecars, and functional test
   and E2E files. Do not filter the imported history; each historical tag's
   subtree must still match its source.
   The publishing-only repository receives shared policy files separately.
   Run `avm pre-commit` twice; stop if any removed file is recreated or the
   second run changes the generated docs.
- **Batch step 4: verify the import.** Rebuild docs and verify metadata, local
   source projection, tag ancestry,
   annotation bytes, release bodies, policy files, and the shared environment,
   OIDC claims. A failed check stops the batch before merge.
- **Batch steps 4-5: identity sync.** Open the import pull request from an
   `Azure/avm` branch, not a fork. The
   shared monorepo identity workflow scans `main` and open same-repository
   pull requests for every `tf/` `metadata.json`. Wait for its four-hourly run
   or use an approved protected-main dispatch with `ecosystem=Terraform` and
   `plan_only=false`. Confirm `TEST_CLIENT_IDS` contains the expected module
   path and client ID before relying on credentialed checks.
- **Batch steps 9-15: merge and publishing-only.** Submit and merge the import
   only with approval. Repository sync then derives
   publishing-only from the merged metadata, writes the persistent migration
   marker, synchronizes policy state, and retires the legacy test identity and
   its credentials. While still paused, run it with a single-repository
   dispatch from Tools `main`: `repositories=<module-id>`, other toggles off,
   `plan_only=true`, then `plan_only=false`.
   Transfer every open issue and close every open pull request before this
   cutover, because publishing-only disables their repository tabs and hides
   any remaining items.
- **Batch step 11: copy Releases.** After the approved historical tags are
   pushed and verified, copy their
   Release notes to `Azure/avm` with separate approval. Use the reviewed
   version list and the authenticated GitHub CLI. Title each Release with
   its full monorepo tag and preserve the legacy body except for compare
   and version-history links, which must target the imported tags. Use a
   migration note for a tag without a legacy Release. Do not dispatch a
   module release or change the legacy repository.

   ```powershell
   $legacy = 'Azure/terraform-azurerm-avm-ptn-example-repo'
   $modulePath = 'tf/ptn/example-repo'
   $versions = '0.1.0', '0.1.1', '0.1.2', '0.1.3'
   $source = @(gh api --paginate "repos/$legacy/releases" --jq '.[] | select(.draft == false) | {tag_name,body}')
   if ($LASTEXITCODE -ne 0) { throw 'Cannot read legacy Releases.' }
   $source = @($source | ForEach-Object { ConvertFrom-Json -InputObject $_ })
   $destination = @(gh api --paginate 'repos/Azure/avm/releases' --jq '.[] | {tag_name,draft,name,body}')
   if ($LASTEXITCODE -ne 0) { throw 'Cannot read monorepo Releases.' }
   $destination = @($destination | ForEach-Object { ConvertFrom-Json -InputObject $_ })
   $legacyUrl = [regex]::Escape("https://github.com/$legacy")
   $versionPattern = '\d+\.\d+\.\d+'
   $linkPattern = "$legacyUrl/(?:compare/v($versionPattern)\.\.\.v($versionPattern)|commits/v($versionPattern))(?![0-9A-Za-z_/-])"
   $notesFile = New-TemporaryFile
   try {
       foreach ($version in $versions) {
           $legacyTag = "v$version"
           $tag = "$modulePath/$version"
           $release = $source | Where-Object tag_name -CEQ $legacyTag
           $body = if ($release) { [string]$release.body } else { "Migrated from $legacy $legacyTag." }
           $body = [regex]::Replace($body, $linkPattern, {
               param($link)
               $linkedVersions = @($link.Groups | Select-Object -Skip 1 | Where-Object Success | ForEach-Object Value)
               if ($linkedVersions | Where-Object { $_ -cnotin $versions }) {
                   throw "No imported tag for '$($link.Value)'."
               }
               $refs = @($linkedVersions | ForEach-Object { [uri]::EscapeDataString("$modulePath/$_") })
               if ($refs.Count -eq 1) { "https://github.com/Azure/avm/commits/$($refs[0])" }
               else { "https://github.com/Azure/avm/compare/$($refs -join '...')" }
           })
           $existing = $destination | Where-Object tag_name -CEQ $tag
           if ($existing) {
               if ($existing.draft -or $existing.name -cne $tag -or [string]$existing.body -cne $body) {
                   throw "Conflicting monorepo Release for '$tag'."
               }
               continue
           }
           [IO.File]::WriteAllText($notesFile.FullName, $body)
           gh release create $tag --repo Azure/avm --verify-tag --latest=false "--title=$tag" --notes-file $notesFile.FullName
           if ($LASTEXITCODE -ne 0) { throw "Cannot create monorepo Release for '$tag'." }
       }
   }
   finally {
       Remove-Item -LiteralPath $notesFile.FullName
   }
   ```

   Read back each Release with `gh release view "$modulePath/$version"
   --repo Azure/avm --json tagName,name,body,isDraft` and verify the tag title,
   rewritten source notes or migration note, and published state.
- **Batch steps 13-17: handoff.** Before removing the temporary freeze, verify
   the marker, publishing policy, required `Report check status`, and registry
   publication state. In `Azure/avm`, verify the `avm-validation` environment
   and the module path's federated credential and `TEST_CLIENT_IDS` entry. The
   legacy repository should have no managed test environments or credentials;
   #580 and #585 remove them. Before enabling the module, run the release planner
   against the actual imported tags on `Azure/avm` main.
   Publishing-only
   sync preserves temporary repository rulesets; retry any policy commit
   blocked by the freeze only after its approved removal. After handoff,
   remove the module from its paused group to return it to fleet sync.

For permanent abandonment, close the import pull request, remove the temporary
freeze, and restore Actions from the inventory snapshot. Then remove the module
from `migration-paused`. The shared identity workflow retires the path identity
after the path disappears from `main` and all open same-repository pull
requests.

GitHub repository environments, rule changes, Azure federated credentials, and
workflow-disable/resume operations require their normal live authorization.
The procedure only defines and verifies desired state; Tools does not perform
them while planning.

## Unified BAMI ownership

The central `testTenant` default selects BAMI for all repositories discovered by
Terraform sync, including new and otherwise unlisted repositories. The legacy
tenant is retired; normal sync explicitly rejects that selection instead of
accessing an old provider. Normal sync requires the
[complete BAMI bundle](../README.md#test-tenant-selection)
before cleanup, Terraform, or repository mutations. BAMI apply runs require
the trusted Tools repository on `refs/heads/main`; manually dispatched
`plan_only=true` previews can also run from its feature branches. Repository
creation does not provision or publish test identities.

The [ordinary root](terraform/main.tf) owns live BAMI objects at `module.bami[0]`
alongside `module.github`. GitHub repository/owner IDs feed federation, and
the created identity's client ID feeds GitHub test settings through Terraform
references. PowerShell and managed-file generation do not need to provision an
identity first. The control/shared projection remains validated as one contract. This is not a
shared state for all repositories.
The full BAMI input retains optional subscription tags. Actions test-pool
variables and Dependabot secret mirrors receive only the ordered `General`
projection, including legacy
untagged entries; no General subscriptions is an error before plan/apply or
publication. This is default/test selection isolation, not a permission change.

### Subscription-vending bootstrap identity

Only `avm-ptn-alz-sub-vending` may select the bootstrap-owned
`id-avm-subscription-vending` in `rg-avm-managed-identities`. Its selector
requires these complete, independently validated values:
`TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_RESOURCE_ID`,
`TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_CLIENT_ID`,
`TEST_BAMI_SUBSCRIPTION_VENDING_IDENTITY_PRINCIPAL_ID`,
`TEST_BAMI_SUBSCRIPTION_VENDING_MANAGEMENT_GROUP_ID`, and
`TEST_BAMI_SUBSCRIPTION_VENDING_BILLING_SCOPE`. Other repositories retain
dedicated identities and do not require this scoped bundle.

Repository sync reads rather than creates or deletes that UAMI. Bicep owns its
Entra membership edges; Terraform manages only its own
`terraform-sub-vending` federated credentials. The credential names therefore
cannot collide with Bicep's `bicep-sub-vending` credentials. The controller
needs the bootstrap-defined, exact-UAMI federation-manager role; it receives no
write/delete permission on the UAMI or its resource group.

For that repository alone, sync publishes `TF_VAR_subscription_billing_scope`
and `TF_VAR_subscription_management_group_id` as Actions secrets, as well as
the nonsecret `TEST_BAMI_SUBSCRIPTION_VENDING_MANAGEMENT_GROUP_ID` Variable.
The billing scope must be a verified invoice-section resource ID. Roll out in
order: bootstrap publication, Bicep identity sync, Terraform repository sync,
then the separately approved live e2e. No consumer workflow or test is run by
this sync.

Manual `plan_only` defaults to `true`. Preview and apply both produce one complete native
plan, even when a new identity's client ID is unknown. Apply validates that saved
plan and applies it once. Foreign GitHub ownership, unexpected addresses/providers,
and unrelated identity deletions or replacements are rejected. Only the exact
naming transition and permission retirement below are allowed. Failed or uncertain
operations stop without a second plan/apply or automatic import.
The sole retry exception is a verified lock-acquisition failure before the native
operation starts, as described below. `-WhatIf` returns before external discovery
or file writes.
Sync does not run module deployment tests.

### BAMI tenant rotation

After initialization and before plan, sync reads current state without
refreshing it and compares its BAMI identity tenant and administration
subscription with the configured `TEST_BAMI_*` values. Matching or empty BAMI
state is a no-op. A state owned by one consistent previous tenant is first
copied with `terraform state pull` to a timestamped
`<repoId>.tfstate.bami-rotation-*` blob in the same TME container. Sync then
runs `terraform state rm module.bami[0]` under the backend lock. This removes
only Terraform's BAMI ownership records; it does not call providers, refresh,
delete Azure objects, or touch `module.github`.

The normal guarded plan then creates the BAMI identity resources in the new
tenant and updates repository settings. Mixed current/previous or
multiple-previous-tenant evidence fails closed. The timestamped state backup
and the old tenant variables remain the rollback evidence; old-tenant objects
are left for separate cleanup.

### Automatic state-lock recovery

Before each native `plan` or verified saved-plan `apply`, including
`plan_only`, the worker checks the exact selected state blob. A missing or
unlocked blob needs no action. A held lease is broken once, conditional on
the observed ETag, and must be verified released before Terraform starts.
Failure or uncertainty stops the command; native errors and interrupted
operations are not replayed. State contents and Terraform lock IDs are never
downloaded, parsed or rewritten.

This runs from any branch of the Tools Terraform Sync workflow. GitHub
Actions provides serialization: each repository job's concurrency group is
`repository-sync-state-${{ matrix.repoId }}`, with `cancel-in-progress: false`.
The Terraform publisher uses `repository-sync-state-<moduleId>` for the same
lock as the standalone or migrated repository worker.
The key is independent of branch and repository naming prefix. No custom
run/job polling or additional Actions token is required.

The initialized backend must match all five configured identity/storage
values, the default workspace and the selected `<repoId>.tfstate`.
Azure CLI must confirm the state-only tenant, subscription and client.
Local bootstrap, Bicep sync and callers without explicit backend context
do not use this preflight.

**Risk:** workflow concurrency does not exclude an external Terraform writer.
An ETag condition does not uniquely identify a lease generation. This policy
accepts that unknown-owner risk;
it does not authorize live unlocking. It requires recorded SFI sign-off
before merge; user risk acceptance is not that sign-off. Keep overlapping
sync runs queued and do not run external writers against these states.

Discovery, Terraform, GitHub policy changes, managed-file checks, and project
details are folded in Actions logs. Effective selection, target repository,
counts, and outcomes remain visible. Native Terraform human-readable output
is retained in its group; failures close the group and surface redacted native
diagnostics. Machine plan JSON is private, including failure and timeout paths.
There is no separate candidate-plan summary.
Project synchronization requires successful GitHub App token setup. If that
prerequisite is unavailable, a visible skip notice points to the earlier setup
failure instead of reporting an unrelated Projects-permission error.

Discovery uses the case-insensitive Terraform AVM module naming regex for the
`azure`, `azurerm`, and `azapi` providers, with no repository exclusion list.
Nonmatching installed repositories are logged and ignored without warnings,
errors, issue artifacts, or metadata requests. Archived modules remain skipped;
explicit repository-ID selection and metadata validation still apply.

### Test identity naming

Terraform uses `id-test-terraform-` followed by the complete lowercase repository
name with exactly its leading `terraform-` removed. The GitHub owner is omitted;
the provider (`azure`, `azurerm` or `azapi`) and module components remain. For
example, `Azure/terraform-azurerm-avm-res-storage-storageaccount` becomes
`id-test-terraform-azurerm-avm-res-storage-storageaccount`. Replace `windows`
with `w5s` in the lowercase Terraform stem because Azure reserves that word:
`terraform-azurerm-avm-ptn-azuremonitorwindowsagent` therefore uses
`id-test-terraform-azurerm-avm-ptn-azuremonitorw5sagent`. No other words are
abbreviated, and names have no hash or truncation.

The full identity name must fit the repository's existing 90-character bound.
This is stricter than [Azure's 3-128-character identity limit](https://learn.microsoft.com/en-us/azure/azure-resource-manager/management/resource-name-rules#microsoftmanagedidentity);
the full federation names must also fit their
[3-120-character limit](https://learn.microsoft.com/en-us/azure/templates/microsoft.managedidentity/userassignedidentities/federatedidentitycredentials).
Discovery rejects normalized-name collisions across the complete installed
repository inventory before selection or archive filtering.
Workers whose names contain `windows` or `w5s` recheck that inventory before
Terraform, including directly invoked workers. Inventory failures stop the
run; selecting only one colliding repository does not bypass the check.
The distinct `id-test-bicep-` prefix separates [Bicep module identities](../bicep-test-tenant-sync/README.md#identity-names).

An operator-approved saved plan may replace only the exact former
`<owner>-<repository>` identity, including its historical `windows` to `w5s`
substitution, with the computed new name for the same repository and tenant.
The guard verifies the old resource ID, dedicated client/principal, tenant
and immutable repository federation; a matching old name alone is insufficient.
Retained credentials and individual group memberships must be replaced for
the new identity. Obsolete memberships and the precise obsolete Owner
assignment can be removed only for the verified old principal. The ordinary
root's existing references publish the new client ID to the repository's
consumer settings; their shape and precedence do not change.

The backend/controller, shared `id-avm-bicep`, dedicated Bicep identities and
Terraform names without `windows` are unchanged.
Identity replacement changes client IDs and invalidates old federation, so
coordinate the first approved reconciliation with active tests and inspect
explicit consumer overrides. Failed or partially completed operations stop
for review; there is no automatic identity rollback, state repair or blind retry.
If a failed rename already deleted the old identity, a separately approved
fresh plan may create the missing identity and credentials at the corrected
name. Surviving foreign or unverifiable membership/federation ownership still
fails the guard; never manufacture old identity evidence to bypass it.
The narrow replacement exception requires recorded SFI sign-off before merge,
separately from operator approval for any live run.

## Completed BAMI state consolidation

The [6 October 2026 run](https://github.com/Azure/azure-verified-modules-tools/actions/runs/37429326384)
completed the one-time consolidation and all 229 ordinary sync workers.
Ordinary sync now starts after matrix generation without a migration-readiness
gate. Former split-state blobs, historical ordinary states, `backup.zip` archives,
and recovery/completion records remain retained. This source cleanup does not
read, rewrite, or delete those backend objects or reconcile pre-existing overlaps.
Never resume the old split-state writer or restore stale snapshots blindly.

## Operational prerequisites

Before any operator-approved BAMI run, verify the bootstrap group's Owner
assignment retains the
[nondelegation condition](https://github.com/Azure/azure-verified-modules-tools/pull/111):
Owner, User Access Administrator, and RBAC Administrator are denied with
`ForAnyOfAllValues:GuidNotEquals` in both write and delete clauses,
`conditionVersion = "2.0"`. Verify controller federation, identity/FIC
permissions, and configured-name group read/membership access. Controller directory-role
assignment alone does not establish Graph API readiness; offline checks do
not prove the role-only route or effective live permissions.

Coordinate approved reconciliation through the serialized sync workflow.
Explicit `ARM_*_OVERRIDE` values retain their E2E consumer precedence; all
non-migrated secrets keep their existing precedence. The standard
`ARM_CLIENT_ID`, `ARM_TENANT_ID`, and `TEST_SUBSCRIPTION_IDS` repository variables
precede legacy secrets, including environment-level copies; audit both when
verifying a repository's effective test identity. Do not run another writer
outside the serialized sync workflow.
Do not change the backend, move state, grant permissions, or reuse the
controller as an execution identity to bypass a failed prerequisite.

## Candidate validation before publication

The sync workflow directly runs one `Sync` matrix job per repository, without a
nested reusable workflow.
Preparation, validation and publication appear as ordered steps in that job,
using the `avm` environment and the same runner. After `avm pre-commit`, a
changed module is committed locally and staged as an immutable candidate;
preparation does not push it. Validation runs `avm pr-check` excluding
`check policy`, followed by `avm test unit`, against that exact file tree.
Conftest, integration and E2E checks are deferred to full pre-release verification.
The module's test identity and randomly selected configured test subscription
remain configured, but these candidate checks do not authenticate to Azure.
Static-check failures and failures in existing
unit tests block publication. A module with no discovered unit tests skips that
tier without blocking validation. Once the static checks and any unit tests
pass, the publication step obtains a fresh GitHub App token for changed candidates
and checks that the target branch has not moved
and that the patch recreates the validated Git tree before pushing and merging
the generated change. An unchanged module needs neither checks nor publication.
Failed preparation skips only that repository's validation and publication;
other repositories continue independently. Prepared candidates and validation
receipts are still uploaded for diagnostics, but later steps use the local files
without downloading artifacts or checking out the tools repository again.
Failed validation logs show the failing check steps and their structured lint,
policy, and test diagnostics. An absent unit-test tier is reported as skipped,
not as a passing check.
Validation uses the module's actual repository ID and the same checked-out
managed-file configuration as preparation; added managed files are staged
explicitly even if the module ignores their path. Other ignored files stay
excluded from the candidate.

Manual plan-only runs perform the same candidate checks without publishing.
They use the authoring source from the selected workflow branch by default;
set `use_workflow_authoring_source=false` to test the released Gallery module.
Scheduled and manually requested apply runs continue to use Gallery.
Repo sync removes the unused Tools `fic-v` credential, not the standalone
module workflow credentials. Authenticated candidate checks must not be
restored without a compatible isolation and federation design. Sharing the
`avm` environment and runner with module-owned
checks removes the former validation isolation boundary and requires recorded
SFI sign-off before merge. BAMI's
trusted-main restriction remains in force for applies; a manually dispatched
branch preview is plan-only. If changes to its identity resources are
still pending, BAMI preparation stops and no module checks run for that
repository. The validation step can run
module-owned PowerShell hooks and Terraform unit-test apply blocks, so
plan-only prevents repository publication and governance apply, **not** every
possible Azure-side test action.

Plan-only initialization and planning never force-unlock state or break storage
leases. A state-lock failure stops the preview without repairing the lock;
resolve it separately through an approved operation. Apply-enabled sync retains
its existing lock recovery.

## BAMI group access and migration

Flat `repositoryGroups[].entraGroups` arrays contain arbitrary Entra group display
names. Matching groups are ordered by `order`, then declaration, and their names
accumulate with exact-name deduplication. A repository-specific list adds to
defaults; an empty list does not remove inherited memberships.
Terraform resolves each name uniquely in the selected BAMI tenant. Missing,
ambiguous, nonsecurity, or directory-dynamic groups that cannot accept individual
membership updates fail explicitly. Repository sync manages
only each dedicated test identity's membership edges, never the shared groups'
complete membership lists or their Azure/directory role assignments.
The root's private `test_group_contract` output exposes only observed
provider identifiers and allow-listed group metadata, not group members,
owners, or credentials. `test_identity` and the published consumer settings are
unchanged by group reconciliation.

The checked-in default and Fabric selection are:

```json
[
  {
    "name": "default",
    "repositories": ["*"],
    "entraGroups": ["avm-test-entra-readers", "avm-test-management-group-owners"]
  },
  {
    "name": "fabric",
    "repositories": ["avm-ptn-unified-data-platform"],
    "entraGroups": ["avm-test-entra-fabric-admins"]
  }
]
```

The unified-data-platform identity therefore gets all three memberships; other
repositories get the two defaults. Removing a name from all matching groups
removes only that repository's edge on an approved apply. Group object IDs are
looked up anew, so Terraform-owned group recreation refreshes/replaces those
edges without a publisher change. There is no fixed group-ID interface or
`testCapabilities` flag.
`avm-bootstrap-fabric-admins` is not a consumer group. Tenant registration,
licensing, first portal access, and Fabric tenant settings remain bootstrap
operator work outside repository sync.

### Azure Local fixture activation

Repository sync selects all active AVM HCI and Azure Local Terraform modules
through the checked-in `azure-local-*` groups. Each repository has an explicit
`consumer`, `lifecycle`, or `migration` role. The reusable Terraform workflow
implements consumer readiness today. Lifecycle and migration roles retain their
existing E2E path and remain explicitly unsupported until their module-specific
contracts are added.

To activate a supported consumer, the Tools `avm` environment must provide both:

- `AVM_AZURE_LOCAL_ENVIRONMENT_LOCK`: the exact nonsecret version-1 BRM lock
  configuration containing the storage account resource ID, container, canonical
  subscription-digest blob name, and control resource-group ID.
- `AVM_AZURE_LOCAL_ENTRA_GROUPS`: a JSON array of existing Entra group display
  names. Together these groups must grant control-resource-group Reader and
  lock-container Blob Data Contributor access without broadening unrelated
  identities.

Repository sync reads the target repository's own
`AVM_AZURE_LOCAL_ENVIRONMENT_ADAPTER` before activating a consumer. A missing
adapter leaves that repository unchanged even if the global values are
present. Once the adapter is present, supplying either global value alone
fails; when both are present, repository
sync validates them before local writes or GitHub/Azure operations, adds the
supplied groups to the dedicated test identity, and publishes
`AVM_AZURE_LOCAL_ENVIRONMENT_LOCK` plus `AVM_AZURE_LOCAL_ENVIRONMENT_MODE` only
to consumer repositories. Lifecycle and migration repositories remain on the
existing path. The lock source must be a verified BRM bootstrap output, not a
hand-authored production value in this repository.

Each consumer repository must also publish the module-owned
`AVM_AZURE_LOCAL_ENVIRONMENT_ADAPTER` variable. It is version-1 JSON with
`terraformVariables` mapping exact Terraform input names to supported BRM
projection fields. The shared workflow writes those bindings as `TF_VAR_*`;
publishing the projection alone does not imply that a module example consumed
it. Repositories without the adapter remain fail-closed until their own
module/fixture contract is implemented.

BAMI creates no direct Owner assignment. A future approved saved plan destroys
only the obsolete deterministic
Owner assignment for the same repository principal, pinned management group,
role, and resource ID. Keep the controller's existing Owner-assignment deletion
permission until this migration finishes. Old singleton readers edges and
name-keyed memberships can be removed/replaced only for the same repository
principal. No live BAMI role or membership is forgotten with
`removed { destroy = false }`; whole-group reconciliation is never used.

The separate ordinary-root `retired-identity.tf` forgets only `module.azure`
state from the already-nonexistent legacy tenant. That explicitly approved
retirement avoids old resource refresh, data-source reads, and destruction;
it does not forget live BAMI ownership under `module.bami[0]` or relocate the backend.
Terraform 1.9+ is required. The local gate proves this with disposable mock
state: seven original objects produce only `forget` actions, retain their
before-values, and have no refresh/data-read trace. A seed `command = apply`
is permitted only inside that fully mocked Terraform test, never as a live
apply or actual state operation.

Bootstrap prerequisites and the shared group assignment are delivered in
[azure-cloud-native/Azure-Verified-Modules-Tooling-BAMI#43](https://msft.ghe.com/azure-cloud-native/Azure-Verified-Modules-Tooling-BAMI/pull/43).
Team operating guidance is maintained in
[azure-cloud-native/Azure-Verified-Modules-Docs#52](https://msft.ghe.com/azure-cloud-native/Azure-Verified-Modules-Docs/pull/52).
Merging source does not authorize a workflow run, apply, variable publication,
or Fabric activation; coordinate those separately with the bootstrap owner.

## Previous TME backend relocation reference

The remaining sections document the earlier backend relocation, not identity
state consolidation. They do not authorize a new run or provide a cutover
shortcut. Normal BAMI sync now requires trusted main; do not dispatch this
source-preparation branch against live state.

### Isolated branch testing (historical)

After an approved snapshot copy, test the migration branch explicitly with all
five backend variables set for that snapshot, without changing provider settings:

```powershell
$migrationRef = 'YOUR-MIGRATION-BRANCH'
gh workflow run repository-management-sync.yml --repo Azure/azure-verified-modules-tools `
    --ref $migrationRef -f repositories=avm-ptn-example-repo `
    -f plan_only=true -f sync_project_items=false
```

Use **plan-only**. Separate variables isolate configuration, not the resources
tracked by the two state copies. Never apply from both copies. A snapshot
becomes stale if the original sync writes again; copy fresh state during the
final freeze rather than treating an old test copy as authoritative.

### TME relocation cutover (operator only)

Do not run these commands without approval for the production change. Use
PowerShell 7.4+, Azure CLI, GitHub CLI, and access to both tenants. The account
performing the copy needs Blob Data Reader on the old container and Blob Data
Contributor on the new container. Provision access separately; do not grant the
runtime state identity cross-tenant or provider-management permissions.

1. Use the already-deployed bootstrap only as an audit record; do not apply it
   again. Its source and read-only output recovery commands are in the private
   [BAMI archive](https://msft.ghe.com/azure-cloud-native/Azure-Verified-Modules-Tooling-BAMI/blob/main/bootstrap/terraform/repository-sync-state/README.md).
   If the non-secret `workflowVariables` output is not already saved locally,
   reconstruct it with those read-only commands and save it to
   `infra/tme.outputs.json`. Leave provider and test-tenant variables unchanged.
1. Before merging the tools change, disable the workflow
   and agree that no other
   operators will run manual sync or Terraform during the copy:

   ```powershell
   gh workflow disable repository-management-sync.yml --repo Azure/azure-verified-modules-tools
   gh run list --repo Azure/azure-verified-modules-tools --workflow repository-management-sync.yml --limit 100
   ```

   Wait for **all** active, waiting, and queued runs to finish. Do not cancel a
   state writer or break a lease to speed up the migration.
   Keep the workflow disabled until the copy and merge are complete.
1. Run the copy below from the repository root on a trusted machine. It refuses
   a populated destination, leased source blobs, unexpected blob names, and
   byte mismatches. Keep the protected local backup until cutover succeeds.
   Never upload state backups or plans as workflow artifacts or commit them.

   ```powershell
   $ErrorActionPreference = 'Stop'
   $PSNativeCommandUseErrorActionPreference = $true
   $repo = 'Azure/azure-verified-modules-tools'
   $sourceSubscription = '90ac8d2f-cfce-452a-89ae-d7a73caf7fdf'
   $sourceTenant = '13b2a159-de04-4835-a3ad-fd814c6adb4f'
   $sourceAccount = 'stoe2etestingmodulestate'
   $sourceContainer = 'tfstate'
   $targetSubscription = 'c7fedf3b-cbde-4f68-8c81-7a0313adfc21'
   $targetTenant = '70a036f6-8e4d-4615-bad6-149c02e7720d'
   $settings = Get-Content -Raw .\infra\tme.outputs.json | ConvertFrom-Json
   if ($settings.ARM_BACKEND_SUBSCRIPTION_ID -ne $targetSubscription -or
       $settings.ARM_BACKEND_TENANT_ID -ne $targetTenant) {
     throw 'Bootstrap outputs do not match the approved TME target.'
   }
   $backup = Join-Path $PWD "out/state-migration-$([guid]::NewGuid())"
   $null = New-Item -ItemType Directory -Path "$backup/source", "$backup/readback"
   gh variable list --repo $repo --env avm --json name,value |
     Set-Content "$backup/original-variables.json"

   function Get-StateBlobs([string]$Account, [string]$Container, [string]$Subscription) {
     $json = az storage blob list --account-name $Account --container-name $Container `
       --subscription $Subscription --auth-mode login --num-results '*' `
       --query '[].{name:name,etag:properties.etag,size:properties.contentLength,lease:properties.lease.status}' -o json
     return @($json | ConvertFrom-Json)
   }
   function Get-StateHashes([string]$Folder) {
     Get-ChildItem -LiteralPath $Folder -File | ForEach-Object {
       [pscustomobject]@{ Name = $_.Name; Hash = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash }
     }
   }

   az login --tenant $sourceTenant --output none
   az account set --subscription $sourceSubscription
   $source = @(Get-StateBlobs $sourceAccount $sourceContainer $sourceSubscription)
   if ($source.Count -eq 0) { throw 'Source is empty; stop the migration.' }
   if (@($source | Where-Object { $_.lease -eq 'locked' }).Count) { throw 'Source has leased blobs.' }
   if (@($source | Where-Object { $_.name -notmatch '^[A-Za-z0-9._-]+\.tfstate$' }).Count) {
     throw 'Unexpected blob names/workspaces; review the inventory before copying.'
   }
   $source | ConvertTo-Json | Set-Content "$backup/source-inventory.json"
   az storage blob download-batch --source $sourceContainer --destination "$backup/source" `
     --account-name $sourceAccount --subscription $sourceSubscription --auth-mode login --output none
   $hashes = @(Get-StateHashes "$backup/source")
   if ($hashes.Count -ne $source.Count) { throw 'Incomplete download.' }
   $hashes | ConvertTo-Json | Set-Content "$backup/source-hashes.json"

   az login --tenant $targetTenant --output none
   az account set --subscription $targetSubscription
   $targetAccount = $settings.ARM_BACKEND_STORAGE_ACCOUNT_NAME
   $targetContainer = $settings.ARM_BACKEND_STORAGE_CONTAINER_NAME
   if (@(Get-StateBlobs $targetAccount $targetContainer $targetSubscription).Count) {
     throw 'Destination is not empty; do not overwrite an existing state.'
   }
   az storage blob upload-batch --source "$backup/source" --destination $targetContainer `
     --account-name $targetAccount --subscription $targetSubscription --auth-mode login --overwrite false --output none
   az storage blob download-batch --source $targetContainer --destination "$backup/readback" `
     --account-name $targetAccount --subscription $targetSubscription --auth-mode login --output none
   $readback = @(Get-StateHashes "$backup/readback")
   if ($readback.Count -ne $hashes.Count -or (Compare-Object $hashes $readback -Property Name,Hash)) {
     throw 'Destination content differs from the source backup.'
   }

   az account set --subscription $sourceSubscription
   $currentSource = @(Get-StateBlobs $sourceAccount $sourceContainer $sourceSubscription)
   if (Compare-Object $source $currentSource -Property name,etag,size,lease) {
     throw 'Source changed during migration; do not cut over.'
   }
   $settings | ConvertTo-Json | Set-Content "$backup/target-variables.json"
   ```

   This copies the current state bytes, preserving Terraform lineage, serial,
   and resource IDs. It does not migrate historical versions, snapshots, or
   leases; retain the source account for historical recovery. If interrupted,
   leave automatic sync paused and reconcile the destination against the saved
   manifest rather than blindly rerunning or overwriting blobs.
1. Still disabled, inspect `target-variables.json`, then set or confirm only the
   five backend values:

   ```powershell
   $backendVariableNames = @(
     'ARM_BACKEND_CLIENT_ID', 'ARM_BACKEND_TENANT_ID', 'ARM_BACKEND_SUBSCRIPTION_ID',
     'ARM_BACKEND_STORAGE_ACCOUNT_NAME', 'ARM_BACKEND_STORAGE_CONTAINER_NAME'
   )
   foreach ($name in $backendVariableNames) {
     if ([string]::IsNullOrWhiteSpace($settings.$name)) { throw "Missing $name." }
   }
   foreach ($name in $backendVariableNames) {
     gh variable set $name --repo $repo --env avm --body ([string]$settings.$name)
   }
   ```

   Leave the BAMI settings bundle, management group, identity resource group, and test
   subscription variables unchanged. No state migration flags are needed during
   normal init: fresh workflow checkouts select the copied state by the unchanged
   `<repoId>.tfstate` key.
   Merge the reviewed tools change under the cutover approval. Re-enable the
   workflow only after approval also covers scheduled/repository-dispatch
   applies, and coordinate the manual canary outside the scheduled run times:

   ```powershell
   gh workflow enable repository-management-sync.yml --repo $repo
   ```
1. Run a manual plan-only canary from `main`. The enabled workflow can also run
   automatically; do not assume this is a manual-only window:

   ```powershell
   gh workflow run repository-management-sync.yml --repo $repo --ref main `
     -f repositories=avm-ptn-example-repo -f plan_only=true -f sync_project_items=false
   ```

   Review the plan and state account/tenant. Reject unexpected resource
   recreation, changed provider tenant, missing state, or identity replacements.
   Check every copied blob against the manifest, not just the canary. Existing
   drift may still appear in the plan; migration itself must not change resource
   IDs. A successful plan exercises blob leases; never test recovery by breaking
   a live lease.
1. After approval, run the same canary with `plan_only=false`. Confirm its state
   is updated in TME and provider resources remain in the original tenant.
   Disable the workflow again if automatic writes must stop; re-enabling is
   the control for resuming them.

   Retain the old account and its versions for the agreed recovery period.
   Securely remove the local state copies after approval. Record the final
   storage inventory and runbook in
   [Azure-Verified-Modules-Docs](https://msft.ghe.com/azure-cloud-native/Azure-Verified-Modules-Docs).

## Rollback

Pause automatic sync and drain all writers again. **Before any apply has written
to TME**, set all five `ARM_BACKEND_*` values to the original state tenant,
subscription, client, storage account, and container from the approved migration
record. Do not unset them or rely on provider settings or storage aliases.
Keep sync disabled while updating the values so no run sees a partial
configuration. Confirm a canary plan before resuming.

**After an apply has written to TME, the old blobs are stale.** Do not simply
point the workflow back. Export the latest TME state, verify lineage/serial and
hashes, and perform an explicitly approved reverse copy into the old container
while both sides are quiescent. Preserve old versions, verify a readback, then
switch configuration and confirm a plan. Never force-push state, edit its JSON,
or run against an empty container to recover.
