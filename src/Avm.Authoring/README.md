# Avm.Authoring

Source for the **`Avm.Authoring`** PowerShell module published to Microsoft Artifact Registry (MAR). See the [installation and MAR registration instructions](../../README.md#install).

An earlier name-reservation placeholder release exported a single function, `Get-AvmAuthoringPlaceholder`, which is retained here as a back-compat shim. This module adds the **`avm` CLI dispatcher** with verbs for runtime info (`avm version`), module updates (`avm upgrade`), environment diagnosis (`avm doctor`), repo classification (`avm context`), **content-addressed tool management** (`avm tool list|which|install`), source formatting (`avm format`), linting (`avm lint`), build validation (`avm test`), README generation (`avm docs`), and a composition verb (`avm pre-commit`) that formats sources and updates generated artifacts. Lint and build validation run in `avm pr-check`. Each verb is backed by the per-ecosystem Bicep and Terraform engine facades. The purpose, architecture, and engineering rules are in [`docs/quality-spec.md`](../../docs/quality-spec.md).

## Layout

| Path                                              | Purpose                                                                            |
| ------------------------------------------------- | ---------------------------------------------------------------------------------- |
| `Avm.Authoring.psd1`                              | Module manifest. Name, GUID, version, exported functions.                          |
| `Avm.Authoring.psm1`                              | Discovery loader. Recursively dot-sources `Private/` -> `Engines/` -> `Public/`.   |
| `Public/`                                         | One file per exported function. File basename equals function name.                |
| `Public/Invoke-Avm.ps1`                           | The `avm` dispatcher. Routes verb paths to cmdlets. Accepts kebab-case flags.      |
| `Public/Get-AvmVersion.ps1`                       | `avm version` -> runtime + module info.                                            |
| `Public/Update-AvmAuthoring.ps1`                  | `avm upgrade` -> update the CurrentUser installation from PowerShell Gallery. |
| `Public/Invoke-AvmDoctor.ps1`                     | `avm doctor` -> local environment diagnosis.                                       |
| `Public/Get-AvmModuleContext.ps1`                 | `avm context` -> classify the current directory as a Bicep or Terraform module.    |
| `Public/Initialize-AvmModule.ps1`                 | `avm init` -> local Bicep scaffolding, or resumable setup of an existing Terraform repository; Bicep `-Proposed` creates only metadata.json. |
| `Public/Test-AvmModuleMetadata.ps1`                | `avm metadata validate` -> validate root or child metadata using the packaged schema. |
| `Public/Get-AvmModuleMetadata.ps1`                 | `avm metadata show` -> read and validate an existing metadata.json file. |
| `Public/Initialize-AvmModuleMetadata.ps1`          | `avm metadata initialize` -> create metadata.json without overwriting an existing file. |
| `Public/Get-AvmCatalogTelemetryPrefix.ps1`       | Read published current and historical telemetry identifiers for initialization and repository creation. |
| `Public/Get-AvmTool.ps1`                          | `avm tool list` / `avm tool which` -> inspect locked tools and cache/PATH state.   |
| `Public/Install-AvmTool.ps1`                      | `avm tool install` -> download, SHA256-verify, and cache a locked tool.            |
| `Public/Invoke-AvmFormat.ps1`                     | `avm format` -> route to the bicep / terraform engine and format module sources.   |
| `Public/Invoke-AvmLint.ps1`                       | `avm lint` -> route to the bicep / terraform engine and run lint diagnostics.      |
| `Public/Invoke-AvmTest.ps1`                       | `avm test` -> route to the bicep / terraform engine and run build-validation.      |
| `Public/Invoke-AvmDocs.ps1`                       | `avm docs` -> route to the bicep / terraform engine and refresh README content.    |
| `Public/Invoke-AvmPreCommit.ps1`                  | `avm pre-commit` -> validate metadata, then run the ecosystem's authoring chain.  |
| `Public/Invoke-AvmTestE2e.ps1`                    | `avm test e2e` -> deploy selected examples, run assertions and clean up. |
| `Public/Invoke-AvmTestCleanup.ps1`                | `avm test cleanup` -> resume Bicep cleanup from retained local state. |
| `Public/Invoke-AvmTestUpgrade.ps1`                | `avm test upgrade` -> deploy the latest Terraform or Bicep release, upgrade it to the working tree and report unexpected changes. |
| `Public/Register-AvmFeature.ps1`                  | `avm register-features` -> register root-declared Azure features on an explicitly selected test subscription. |
| `Public/Register-AvmProvider.ps1`                 | `avm register-providers` -> register exact-module required resource providers on an explicitly selected test subscription. |
| `Public/Get-AvmAuthoringPlaceholder.ps1`          | Back-compat shim from the initial placeholder release.                             |
| `Engines/`                                        | Per-ecosystem facades over real toolchains. Loaded by the module but not exported. |
| `Engines/Bicep/Format-AvmBicepModule.ps1`         | Runs `bicep format` over every `.bicep` / `.bicepparam` source in the module.      |
| `Engines/Bicep/Invoke-AvmBicepTest.ps1`           | Builds each `.bicep` file and surfaces structured compiler and lint diagnostics.    |
| `Engines/Bicep/Invoke-AvmBicepTestUnit.ps1`       | Runs module Pester unit tests in isolation; `-IncludeCompliance` adds packaged native conventions, metadata and README checks. |
| `Engines/Bicep/Invoke-AvmBicepTestIntegration.ps1` | Validates and previews Bicep `tests/e2e` with Azure CLI using temporary, token-substituted ARM templates. |
| `Engines/Bicep/Invoke-AvmBicepTestE2e.ps1`        | Native deployment, assertions, post hooks and operation-based cleanup at all four ARM scopes. |
| `Engines/Bicep/Invoke-AvmBicepDocs.ps1`           | Renders Bicep READMEs through the pinned CLI and a repository-selected Scriban template. |
| `Engines/Terraform/Format-AvmTerraformModule.ps1` | Runs `terraform fmt -recursive` over the module root.                              |
| `Engines/Terraform/Invoke-AvmTerraformLint.ps1`   | Runs the vendored TFLint rulesets per root, module, and example scope.              |
| `Engines/Terraform/Invoke-AvmTerraformTest.ps1`   | Validates examples and warns about uncovered local modules.                      |
| `Engines/Terraform/Invoke-AvmTerraformDocs.ps1`   | Runs `terraform-docs markdown table` in inject mode against the module README.     |
| `Engines/Terraform/Initialize-AvmTerraformRepository.ps1` | Resumable `avm init` stages for a Terraform repository; see [Initialize a Terraform module repository](#initialize-a-terraform-module-repository). |
| `Private/GitHub/`                                 | GitHub CLI and Git wrappers, team access, ruleset opt-out, and app installation requests. |
| `Private/`                                        | Module-internal helpers organised by feature. Dot-sourced but not exported.        |
| `Private/Context/`                                | Repo/module classification walker.                                                 |
| `Private/Docs/`                                   | Bicep template, Notes, source-example, and compiled-resource documentation helpers. |
| `Private/Dispatch/`                               | Verb registry + `.avm/.disable` sentinel.                                          |
| `Private/Exceptions/AvmExceptions.ps1`            | Typed exception classes (`AvmException` base + specialisations).                  |
| `Private/Folders/Get-AvmFolder.ps1`               | Cross-OS resolver for Config/Cache/Data/State/Tools/Logs/Temp folders.             |
| `Private/Layout/Test-AvmModuleLayout.ps1`         | Module-shape validator used by `./build.ps1 layout` and the publish gate.          |
| `Private/Process/Invoke-AvmProcess.ps1`           | Subprocess primitive: argv-verbatim, stdout/stderr capture, exit/timeout policy.   |
| `Private/Tools/Get-AvmToolPlatform.ps1`           | Detect host platform string (e.g. `windows-amd64`) for tool sha256 lookup.         |
| `Private/Tools/Test-AvmPins.ps1`             | Schema validator for `avm.pins.jsonc`. Throws on any violation.                   |
| `Private/Tools/Read-AvmPins.ps1`             | Load + validate a lock file. Defaults to the bundled `Resources/avm.pins.jsonc`.  |
| `Private/Tools/Invoke-AvmHttp.ps1`                | HTTPS/file download primitive with SHA256 verify, TLS pin, AVM_OFFLINE/MIRROR.     |
| `Private/Tools/Expand-AvmToolArchive.ps1`         | Extract `zip` / `tar.gz` / `raw` archives into a staging directory.                |
| `Private/Tools/Lock-AvmToolCache.ps1`             | Cross-process file lock under `<Tools>/<name>/.lock` (retry, timeout).             |
| `Private/Tools/Install-AvmToolFromPins.ps1`       | One-tool install orchestrator: stage -> verify -> atomic rename -> `.verified`.    |
| `Private/Tools/Find-AvmToolOnPath.ps1`            | PATH fallback resolver used by `Get-AvmTool` when no cache hit is present.         |
| `Private/Tools/Resolve-AvmTool.ps1`               | Cache-first path resolver used by the engines (cache -> optional PATH -> throw).   |
| `Resources/PSScriptAnalyzerSettings.psd1`         | Lint rules consumed by `./build.ps1 lint`.                                         |
| `Resources/Schemas/v1/`                           | Authoritative, packaged module metadata and catalog JSON schemas.                 |
| `Resources/avm.pins.jsonc`                       | Bundled pins and per-platform SHA256 hashes for all six managed CLI tools. |
| `Resources/Scaffolds/Terraform/`                 | Minimal Terraform module files written by `avm init`.                             |

### Exception taxonomy

| Class                        | Code      | Raised when                                                                            |
| ---------------------------- | --------- | -------------------------------------------------------------------------------------- |
| `AvmException`               | `AVM0000` | Base for everything below. Carries a `Code` property used by exit-code translation.    |
| `AvmConfigurationException`  | `AVM1001` | User-visible config error: `AVM_OFFLINE=1` blocks https, `.avm/.disable` sentinel, ... |
| `AvmContextException`        | `AVM1030` | `Get-AvmModuleContext` cannot classify the current directory.                          |
| `AvmToolException`           | `AVM1010` | Generic tool-resolver failure. Subcodes: `AVM1011` SHA mismatch, `AVM1012` missing     |
|                              |           | platform, `AVM1013` missing entrypoint, `AVM1014` cache-miss + no PATH match.          |
| `AvmProcessException`        | `AVM1020` | `Invoke-AvmProcess` failed to start or returned non-zero (unless `-IgnoreExitCode`).   |
| `AvmGitHubException`         | `AVM1070` | A GitHub API call made through the GitHub CLI failed; `StatusCode` holds the HTTP status. |

### Context resolution

`Get-AvmModuleContext` (and `avm context`) classifies a directory as one of
`bicep-monorepo`, `bicep-module`, `terraform-monorepo`,
`terraform-module-repo`, `terraform-module-path` or
`terraform-monorepo-module`. Resolution order,
highest precedence first:

1. **Terraform monorepo metadata**: a `tf/.../metadata.json` root that declares
   `moduleId` and `repository` selects
   `terraform-monorepo-module`. The module path is derived from the metadata
   location, and the Registry address is derived from the repository. Paths
   and publishing identities must be unique, internally consistent and free
   of overlap. The validated metadata controls Kind/Ecosystem/Scope.
2. **Direct source at the root**: `*.bicep` selects `bicep-module`; `*.tf`
   selects Terraform. `terraform.tf` selects `terraform-module-repo`, otherwise
   the kind is `terraform-module-path`.
3. **Monorepo root signature**: Terraform recognizes an exact
   `tf/{res,ptn,utl}` folder; Bicep requires `bicepconfig.json` plus at least
   one exact `avm/{res,ptn,utl}` folder.

PWD, or explicit `-Path <dir>`, is the authoritative root. Parent directories
are never searched for context. Convention folders do not participate in
detection. The full authoritative path is rejected if any directory segment is
a known nested/admin name, with guidance to run from the module root. This can
also reject a checkout whose higher parent directory happens to use a reserved
name. Mixed direct Bicep and Terraform source requires explicit `-Ecosystem`.

Mapped Terraform monorepo modules retain metadata, convention, transform,
format and docs pre-commit work, but deliberately omit legacy managed-file
sync; `avm sync` rejects monorepo roots and mapped modules. Mapped docs use
versioned resources packaged with Avm.Authoring: a metadata-derived module introduction,
folder-derived headings (`Example - <Title>` for examples), optional
`README.notes.md` sidecars, and a shared footer. Mapped
modules do not require or generate `_header.md`, `_footer.md`, or
`.terraform-docs.yml` files in source control. Legacy repositories keep their
existing docs configuration and managed-file sync stage until migration.

## External fork E2E handoff

For external fork pull requests requiring credentialed E2E testing, an authorized
FTE must first review the current fork head, including workflows and dependencies
that can access credentials. The command cannot verify which commit was reviewed;
it prevents head changes during the handoff. Restrict write access to the
release branch and review any later changes. Use the existing authenticated
GitHub CLI session:

```powershell
avm release-branch `
  --repository Azure/example `
  --pull-request 123 `
  --whatif
```

Remove `--whatif` to create the release branch, retarget and merge the fork PR,
and open a follow-up PR to main. The follow-up retains the title, links to the
fork PR, thanks its author, and preserves its description. The command does not
add labels, approve reviews, or bypass branch protections. If it stops, inspect
the branch and PR before manual recovery.
Normal PR checks do not require this process. The follow-up PR remains subject
to the protections configured for main.

## Bicep deployment tests

`avm pr-check` runs static authoring checks. `avm test unit` runs module-owned
Pester separately. `avm test e2e` deploys the complete selected test template,
runs its case-local Pester assertions, runs `post.ps1` if present, and cleans
up through the native Azure PowerShell handlers. The reaper is a fallback.

Use explicitly authorized test targets and existing matching Azure CLI and
Azure PowerShell sign-ins. Required individual Az modules are resolved from
verified pins on demand. `AVM_OFFLINE` and `AVM_NO_AUTO_INSTALL` prevent
implicit downloads; compatible modules already in the session remain usable.
Cleanup follows deployment operations and can remove resources updated by
a test as well as resources created by it. Resource-group entry points
additionally require `--resource-group-prefix`; management-group entry
points require `--management-group-id`.

```powershell
avm test e2e --list
avm test e2e --example defaults --subscription-id $testSubscriptionId --tenant-id $testTenantId --location eastus
```

State is retained in a unique OS-temporary JSON file and its path is reported.
It contains identifiers and cleanup progress, not parameters, outputs or
credentials. For one selected case, `--cleanup-state-path` selects a new file.
`--phase Deploy` retains resources for `--phase Complete` after the caller
renews its sign-ins. Keep the same direct test/module sources, assertions
and post hook; completion does not fingerprint every imported dependency.
In Actions, retain state even when deployment fails, and upload it as an
artifact for recovery after the runner exits. Recovery is possible only
after that upload finishes.

Managed workflows renew sign-in and run bounded cleanup after cancellation.
Bicep groups are tagged at creation; the Bicep deployment record and saved
state provide exact recovery after a canceled job. Terraform cancellation
cleanup reopens local state, tags all resource groups already recorded by
Terraform, and runs `terraform destroy`. Managed Terraform jobs also log Azure
CLI in with the same OIDC identity; tag-write failures remain warnings and
never prevent teardown. A workflow cannot resume cleanup if
the runner itself is lost before the post-cancel step; origin tags make the
external reaper a reliable fallback for resources whose creation completed.

To resume cleanup without replaying assertions or hooks, pass a trusted
state file and its explicit target identity:

```powershell
avm test cleanup --state-path $statePath --subscription-id $testSubscriptionId --tenant-id $testTenantId
```

Assertions and post hooks run in the current process; cancellation leaves
state for recovery. `--keep-resources` runs assertions but skips both the
post hook and cleanup. `--use-ci-inputs` opts into typed CI values and token
inputs; explicit parameters override them. See
`Get-Help Invoke-AvmTestE2e -Full` for inputs, retries and phase options.

Managed Bicep and Terraform resource groups receive `avm-source-repo`,
`avm-module`, `avm-test`, `avm-run-id`, `avm-run-url`, `avm-run-attempt`,
`avm-pr` when applicable, and `avm-created` tags. Bicep also retains its
run-ownership tag. Terraform examples own their configuration, so tagging is
performed from Terraform state before destroy rather than by injecting provider
configuration or policy. A process terminated before any state is written
cannot be tagged by that process.

## Terraform upgrade tests

E2E tests create resources from nothing, so the `moved`, `removed` and
`import` blocks an upgrade relies on never run. `avm test upgrade` deploys
examples from the latest release, replaces the module code with the working
tree over the same state, and fails when the upgrade destroys, replaces or
newly creates an Azure resource, when the upgrade cannot plan or apply, when
the next plan still has changes, or when destroy fails. Azure properties are
read before and after the upgrade, and changes are reported for review.
Some problems the release already has do not fail the test: changes it makes on
every plan, a missing role assignment retry, and a lock that can block destroy.

The release examples that together set every interface, child collection and
submodule are selected automatically; when one cannot be deployed, the release
example sharing most of its features runs instead. A lock and role
assignments are added when the release supports them, and
`resource_group_name` becomes `parent_id` when the new module requires it.
After the upgrade, a day-2 change adds a tag and assigns a role to an identity
created in the same apply; it must apply cleanly too, and the report says which
parts were skipped and why. Each example writes `upgrade-report.md`,
`upgrade-report.json` and `case-state.json`. A module can adjust the test in
`.avm/upgrade-test.json` (examples, baseline, injection, day-2 change, allowed
exceptions with reasons, ignored or required properties, skip) and with
MaPoTF overrides and a `pre-upgrade.ps1` hook under `tests/upgrade/<example>/`,
plus `day2/` and `replace/` MaPoTF directories for module-specific day-2
changes and a forced replacement.

It works in standalone module repositories and from a module directory in the
`Azure/avm` monorepo, where a module's releases are its
`<module path>/<version>` tags.

A test subscription whose Azure Policy rejects release examples as written can
adapt them with MaPoTF files in an environment directory, passed with
`--environment-path` or `AVM_UPGRADE_TEST_ENVIRONMENT`. After an interrupted
run, `--cleanup` destroys what it left in Azure.

```powershell
avm test upgrade --list
avm test upgrade --baseline v0.2.0 --example default --workspace-path ./.upgrade
avm test upgrade --cleanup --workspace-path ./.upgrade
```

Terraform authenticates as in the e2e tier; Azure reads use the signed-in
Azure CLI. See `Get-Help Invoke-AvmTestUpgrade -Full`.

In a Terraform module PR, the `PR: Run Upgrade Tests` label runs each selected
example in its own CI job and posts the reports to the PR; see
[Terraform PR test gates](../../repository-management/README.md#terraform-pr-test-gates).

## Bicep upgrade tests

Bicep keeps no state: an upgrade is the consumer deploying the same template
again with the new module version, and anything the new version no longer
deploys stays in Azure. In a registry module, `avm test upgrade` deploys one
release e2e test (`max`, else `waf-aligned`, else `defaults`) with the
release's module, then deploys the same test again with the working tree's
module. Both deployments share one run ID, so they use the same names,
location and `newGuid()` or `utcNow()` parameter values. The upgraded test is
compiled first, so an interface break fails before anything is deployed.

The test fails when the upgrade does not compile or deploy, deletes a resource
or creates one the release did not have, fails the release's assertions, or
when cleanup fails. Resources the new version no longer deploys and property
changes are reported for review. `.avm/upgrade-test.json` works as for
Terraform, with allowed exceptions matched against resource IDs. Only
subscription-scoped tests are supported.

A test subscription whose Azure Policy rejects the tests as written can set
resource properties in every compiled test template with
`bicep-environment.json` in the environment directory:

```json
{
  "resourceOverrides": [
    {
      "type": "Microsoft.ManagedIdentity/userAssignedIdentities",
      "apiVersion": "2024-11-30",
      "properties": { "isolationScope": "Regional" },
      "reason": "Policy denies identities without regional isolation."
    }
  ]
}
```

```powershell
avm test upgrade --list
avm test upgrade --baseline 0.5.3 --example defaults --location westus2
avm test upgrade --cleanup --workspace-path ./.upgrade
```

Deployments use the e2e tier's Azure PowerShell and Azure CLI sign-in. The PR
label runs Terraform upgrade tests only; run Bicep upgrade tests locally.

## Module metadata

Root `metadata.json` files use the required versioned `$schema` reference to
select the authored format:

```json
{
  "$schema": "https://raw.githubusercontent.com/Azure/azure-verified-modules-tools/main/src/Avm.Authoring/Resources/Schemas/v1/avm-module-metadata.schema.json",
  "moduleDisplayName": "Storage Accounts",
  "moduleDescription": "Deploys a Storage Account.",
  "canonicalType": "Microsoft.Storage/storageAccounts",
  "telemetryIdPrefix": "46d3xtrf.res.a1b2c3d",
  "owners": ["owner-one", "@Azure/team-name"]
}
```

`owners` is a flat array of bare GitHub usernames and qualified team handles;
it can contain any number of either, including none (`[]`). Handles must be
unique ignoring case. Children omit `owners` and inherit root ownership.
Authored files have no `schemaVersion`, `tier`, or lifecycle status property;
unknown properties are rejected.

Use `New-AvmTelemetryIdPrefix -Ecosystem bicep -Kind res -KnownPrefix $existing`
to mint a unique seven-character hexadecimal prefix. Include both current
and historical prefixes in `$existing`. An optional
`alternativeTelemetryIdPrefixes` array in metadata preserves previous
identifiers; generated catalog JSON includes this array even when empty.

Resource `canonicalType` values use full, case-sensitive `Microsoft.*` or
`Oracle.Database` ARM types, such as `Oracle.Database/cloudVmClusters`.
Pattern/utility taxonomy names such as `naming` and paths such as `lz/sub-vending`
remain distinct. A resource type cannot embed a second dotted namespace.

Exact lowercase `canonicalType: "helper"` marks a child/submodule, never a root,
ARM type, or new module kind. Bicep and Terraform helpers keep their family's
resource/pattern/utility kind, required child fields, and inherited owners.
Telemetry is optional; supplied prefixes retain normal ecosystem, kind, format,
and length validation. Catalog JSON includes helpers under `helper`, with null
`providerNamespace` and `resourceType`; all generated CSVs exclude them.

`Get-AvmModuleMetadata` reads existing files only and fails when a file is
missing. `Test-AvmModuleMetadata -InputObject` validates supplied values without
reading `metadata.json`. `Initialize-AvmModuleMetadata` accepts partial
metadata, supplies the bundled `$schema` URI and any required Bicep telemetry
prefix, and preserves existing files. It prompts for missing fields only in an
interactive terminal; noninteractive callers get a list of required fields.
The prefix is generated against published catalog IDs and local Bicep module
metadata, including historical alternatives. Catalog failures warn while
local metadata remains mandatory and validated. No CSV index is used to
infer values; metadata-only initialization does not read source.
If `Initialize-AvmModuleMetadata -UpdateSource` is explicitly requested,
an omitted prefix instead preserves the single valid value already authored
in main.bicep; conflicting values or duplicates from other modules fail
before writing. Metadata-only initialization does not inspect or modify source.

For a proposed Bicep module, install or update Avm.Authoring yourself, import
it, then initialize its metadata without creating `main.bicep` or other files:

```pwsh
avm init -Ecosystem bicep -ModuleType resource -Path ./avm/res/storage/storage-account -Proposed
```

The missing module and provider directories are created after validation.
Provide `-InputObject` for scripted use, or answer prompts for the module
display name, description, canonical type, and owners (empty is allowed).
For Terraform, see
[Initialize a Terraform module repository](#initialize-a-terraform-module-repository).
Without `-Proposed`, Bicep `avm init` writes `metadata.json`, `main.bicep`,
`version.json`, `CHANGELOG.md`, and defaults and WAF-aligned
`tests/e2e/*/main.test.bicep` for a new root. It neither generates
`main.json`/`README.md` nor deploys or publishes anything. Existing files are
validated and left unchanged; a proposed module can therefore be completed
later without changing its metadata or telemetry prefix. New utilities
without telemetry get a telemetry-free source template.

For a nested Bicep module, pass `-ChildModule` and the target's metadata in
`-InputObject`. Full initialization creates missing ancestors from the
root through the target in one validated operation; root-only files stay
at the root. Interactive users are prompted for required fields on every
missing ancestor. For a noninteractive deep child, supply missing ancestor
metadata through `-AncestorInputObject`:

```pwsh
$rootMetadata = @{
    moduleDisplayName = 'Storage Accounts'
    moduleDescription = 'Deploys a Storage Account.'
    canonicalType = 'Microsoft.Storage/storageAccounts'
    owners = @('module-owner')
}
$childMetadata = @{
    moduleDisplayName = 'Blob Services'
    moduleDescription = 'Deploys a blob service.'
    canonicalType = 'Microsoft.Storage/storageAccounts/blobServices'
}
avm init -Ecosystem bicep -ModuleType resource `
    -Path .\avm\res\storage\storage-account\blob-service `
    -ChildModule -InputObject $childMetadata `
    -AncestorInputObject @{ '.' = $rootMetadata }
```

Map keys are exact lowercase root-relative Bicep paths: `.` denotes the
root, and `blob-service` or `blob-service/container` denotes an intermediate
ancestor. Use `/` within keys on every OS. Values for existing ancestors
are ignored; their files and prefixes remain unchanged. Without required
metadata in CI, initialization names the missing ancestor and its fields
rather than prompting. Newly scaffolded uninstrumented children do not
invent telemetry prefixes. `-Proposed` remains metadata-only for a single
target and does not accept ancestor metadata. Both modes support `-WhatIf`
and validate the whole plan before creating files; partial writes are
rolled back on failure.

Bicep's optional `Initialize-AvmModuleMetadata -UpdateSource` loads only its
telemetry prefix; a helper without a prefix leaves source unchanged.
Terraform rejects `-UpdateSource` before writes and never
generates `main.metadata.tf`; MaPoTF generates the empty AzAPI deployment
telemetry from the module's metadata for prefixed roots and children. Its
required `var.location` is used for the deployment, including when the
module's Azure resources are globally scoped. MaPoTF creates the input on
non-exempt roots and Azure-resource children when absent, while
`enable_telemetry = false` still opts out. Terraform prefixes
end in seven lowercase hex characters, and deployment telemetry is reported
by its versioned name rather than resource tags.
Existing authored source files are preserved. Metadata-only initialization
does not rewrite source. Pre-commit and PR checks require valid metadata on
every module root and child. Required tools resolve first; metadata validation
then stops the chain on missing or invalid files before other steps or module-file
changes. Initialize missing files with `avm metadata initialize` before
rerunning either check.

## Initialize a Terraform module repository

`avm init` initializes an existing accessible Terraform module repository in the
`Azure` GitHub organization. Public, private, and internal repositories are
accepted; it never creates a repository or changes visibility. Before running
it, create the repository through the Open Source Portal after Partner approval
and start the separate review. An authorized operator must assign the shared
JIT v2 tie. Elevate when initialization requires administrator access.
Install Git and the GitHub CLI, sign in with
`gh auth login` (the token needs the `repo`, `read:org`, and `workflow`
scopes), then run:

```pwsh
avm init -Ecosystem terraform -ModuleType resource -Path ./terraform-azure-avm-res-storage-storageaccount
```

The folder name is the repository name; inside an existing clone the `origin`
remote identifies it instead. If the folder name is not a valid
`terraform-<provider>-avm-<res|ptn|utl>-<name>`, `avm init` asks for the name
and uses a folder of that name beneath `-Path`. Missing metadata is prompted
for or supplied with `-InputObject`. Resource and pattern modules get a new
telemetry identifier unless one is supplied.

Each stage checks what already exists, so rerunning the command after an
interruption continues where it stopped. A failed stage is reported and
stops the run:

1. Verify that the repository exists and is accessible. Missing or inaccessible
   repositories fail before any local or remote write, including under `-WhatIf`.
1. Write `metadata.json` to the folder, which keeps the answers for later runs.
1. Wait for just-in-time (JIT) administrator elevation if the remaining changes
   need it. A non-interactive session stops with instructions to elevate and
   rerun the command. Completed setups need no elevation when nothing remains
   to change.
1. Grant `azure-verified-modules-module-contributors` push and
   `azure-verified-modules-module-readers` triage access. Higher existing
   access is kept.
1. Publish the first commit to `main` from a temporary clone: the portal's
   seed files, `metadata.json`, the minimal scaffold from
   `Resources/Scaffolds/Terraform` (an AzAPI virtual network that takes
   `parent_id`, with the AzAPI `resource_types`, `retry`, `timeouts` and
   `ignore_body_changes` inputs, and a default example that uses the regions
   and naming utility modules), and the current managed files, telemetry,
   and README added by `avm pre-commit`. Nothing else from your folder is
   published, and a `main` that already holds module files is never
   overwritten. When `main` already has `metadata.json`, the run checks that
   `terraform.tf`, `_header.md`, an example folder, and `tests/` exist too.
1. Open a pull request in `microsoft/github-operations` that adds the repository
   to the `azure-verified-modules` repository group, unless the repository is
   listed or an
   open request exists. Repository sync finishes the setup after installation.
1. Clone the repository into the folder when it is empty or holds only the
   published `metadata.json`. The clone is made beside the folder and then
   moved into place, so a failed clone leaves the folder as it was. Otherwise
   your files are left untouched.
1. Show the final Open Source Portal step, which `avm init` cannot check
   because the portal offers no API for it. It is listed with the status
   `manual` on every completed run: **last, once everything else is done**,
   make `jaredholgate` and `jatracey` the only individual Direct Owners.
   While elevated to administrator, select **Change owners** under Direct
   Owners on the repository overview, remove everyone else, including yourself
   and whoever created the repository, and keep the
   `azure-verified-modules-module-owners` fallback security group.

The organization's production ruleset requires pull requests on `main`, even
for JIT-elevated administrators. The first push therefore runs with the
repository's `global-rulesets-opt-out` custom property temporarily set to
`true`. The original value is recorded in the `repository-init` folder of the
Avm state directory before the change and restored afterwards. If the run stops
before restoring it, the next run on the same machine restores the recorded
value, provided the property is still `true` and repository sync does not
manage the repository. A record left for a deleted repository of the same name
is discarded. If the property is already `true`, repository sync does not
manage the repository, and this machine has no record, the original value is
unknown, so the run stops until the property is set back. Repository sync keeps
the property `true` and adds its own ruleset, which also requires pull requests,
so a synced repository without module files needs its first commit through a
pull request.

`-WhatIf` reports the stages that would run without changing anything.
Declining a `-Confirm` prompt stops the run at that stage. Terraform
`-ChildModule` initialization creates only the child's `metadata.json`.

### Use an agent

An AI agent such as GitHub Copilot CLI can guide you through the whole setup
with the
[`avm-tf-module-repository-creation`](https://msft.ghe.com/azure-cloud-native/Azure-Verified-Modules-Docs/blob/main/.github/skills/avm-tf-module-repository-creation/SKILL.md)
agent skill in Engineering Docs. The skill collects the approved values from
the module proposal, uses the Open Source Portal to create the private repository
after Partner approval, and guides the shared JIT v2 tie and elevation. It then
runs `avm init` against the existing repository to add AVM files without changing
visibility, checks the result,
and finishes with the Direct Owners step. It asks for your approval before it
creates the repository and before it changes anything in the portal for you.

## Local smoke test

The source manifest has version `0.0.0`. For local source commands other than
`avm version` and `avm upgrade`, pass `-SkipModuleVersionCheck` immediately after
`avm`; installed releases enforce the latest Gallery version by default.
`avm version` still returns the running version and warns when an update is
available.

From the repo root:

```pwsh
Import-Module ./src/Avm.Authoring/Avm.Authoring.psd1 -Force

avm -SkipModuleVersionCheck  # dispatcher help (writes via Information stream)
avm version         # Get-AvmVersion
avm upgrade         # Update-AvmAuthoring
avm -SkipModuleVersionCheck doctor          # Invoke-AvmDoctor
avm -SkipModuleVersionCheck doctor --json   # GNU-style flag translates to -Json
avm -SkipModuleVersionCheck context         # Get-AvmModuleContext (current working directory)
avm -SkipModuleVersionCheck init -Ecosystem bicep -ModuleType resource -Path ./avm/res/storage/storage-account -Proposed
avm -SkipModuleVersionCheck tool list       # Get-AvmTool (lists all tools in the bundled lock)
avm -SkipModuleVersionCheck format          # Invoke-AvmFormat (engine resolved from module context)
avm -SkipModuleVersionCheck lint            # Invoke-AvmLint (bicep build and lint; scoped AVM TFLint rulesets for terraform)
avm -SkipModuleVersionCheck test            # Invoke-AvmTest (bicep build --stdout; terraform validate -json per example)
avm -SkipModuleVersionCheck test --no-init  # Use initialized examples; module coverage is not assessed
avm -SkipModuleVersionCheck docs            # Invoke-AvmDocs (terraform-docs inject; Bicep Scriban template)
avm -SkipModuleVersionCheck pre-commit      # Terraform: metadata -> initialize -> sync -> check convention -> transform -> format -> docs
avm -SkipModuleVersionCheck pre-commit -Ecosystem terraform -ManagedFilesLocalPath D:\managed-files\terraform\files -ConfigLocalPath D:\tools\repository-management\repository-config -RepoId avm-res-foo

Remove-Module Avm.Authoring
```

The bundled `Resources/avm.pins.jsonc` ships verified hashes for `bicep`, `conftest`, `mapotf`, `terraform`, `terraform-docs`, and `tflint`; `avm tool list` returns those entries out of the box. Tests cover the install pipeline end-to-end via `file://` fixtures under `tests/Pester/Unit/Public/`.

Terraform validation includes every direct example, even `.e2eignore` examples.
It warns if the checkout's root module or a direct `modules/` configuration is
not reached by an example. Registry/Git copies and test-only helper modules do
not count. Coverage gaps are non-failing; no examples returns `skipped`.

The Terraform lint bundle pins TFLint 0.66.0, the Terraform ruleset 0.17.0,
and `tflint-ruleset-avm` 1.5.0.
All three packaged configurations require GitHub Artifact Attestation; there is
no PGP signing-key fallback. AzureRM remains optional, but its version constraint
must exclude 5.0.0 and later.

AVM rules use the canonical `avm_*` names and are enabled by default in the
ruleset. The packaged configurations declare scope-specific disables plus native
severity overrides. The root and submodule configurations are strict; examples
retain only the deliberate interface and module-only exemptions. The standard
Terraform rules remain explicitly curated under their unchanged names.

The submodule configuration sets `module_scope = "submodule"` on
`avm_terraform_module_source_required`, permitting direct sibling sources such
as `../part-component`. Root modules retain the default root scope and use
`./modules/part`. Nested local paths and traversal are rejected; examples keep
their existing source-rule exemption.

Three rule families stay enabled with native `severity = "notice"` configuration,
so TFLint reports them on every run with file and line while the default warning
threshold still passes: the TFFR6/7/8 rules
`avm_interface_resource_types`, `avm_interface_retry`,
`avm_interface_timeouts`, `avm_interface_ignore_body_changes`,
`avm_azapi_response_export_values_required`, and
`avm_azapi_data_response_export_values_required`; the TFFR3 rule
`avm_provider_azurerm_disallowed`; and the TFFR2 rule
`avm_output_entire_resource_disallowed`. Avm.Authoring no longer carries a
hard-coded demotion list or rewrites plugin severities. See
[Azure/azure-verified-modules-tools#80](https://github.com/Azure/azure-verified-modules-tools/issues/80)
for the enforcement burn-down.

The `avm_provider_modtm_disallowed` rule is enabled with native
`severity = "notice"` in root, submodule, and example configurations as a
non-failing rollout before enforcement.

For `azapi_resource`, omit `replace_triggers_refs` when no immutable body
property requires replacement. When it is declared, it must be a static,
non-empty list of unique, nonblank JMESPath expressions that resolve against the
resource body; do not include the redundant `name` or `location` paths. The
1.5.0 ruleset is configured to use GitHub Artifact Attestation.

### Terraform TFLint overrides

Repository-root override files remain supported:

```text
avm.tflint.override.hcl          # root scope
avm.tflint_module.override.hcl   # every direct modules/* scope
avm.tflint_example.override.hcl  # every direct examples/* scope
```

To override one direct scope without changing siblings, add:

```text
modules/<name>/avm.tflint.override.hcl
examples/<name>/avm.tflint.override.hcl
```

AVM permits only one module or example child layer, so
`modules/network/avm.tflint.override.hcl` applies to `modules/network`.
Overrides merge by attributes, in this order: packaged config, matching
all-scope override, then matching per-scope override. Per-scope paths are
validated and staged under a hash-named config, so they cannot escape the
repository root or collide with another scope.

### Refreshing the tools lock

Maintainers refresh canonical entries with `scripts/Update-AvmPins.ps1`. The script fetches official checksums (terraform, tflint, terraform-docs) or downloads each per-platform binary and computes SHA256 locally (bicep), validates the result through `Test-AvmPins`, then rewrites `Resources/avm.pins.jsonc` with deterministic formatting.

```powershell
# Refresh every supported tool
./scripts/Update-AvmPins.ps1 `
    -Terraform 1.17.2 `
    -Bicep 0.49.2 `
    -Tflint 0.66.0 `
    -TerraformDocs 0.25.1 `
    -Conftest 0.71.1 `
    -Mapotf 1.0.0 `
    -TflintPlugin @{ terraform = '0.17.0' }

# Refresh just one
./scripts/Update-AvmPins.ps1 -TerraformDocs 0.25.1

# Preview without writing
./scripts/Update-AvmPins.ps1 -Terraform 1.17.2 -WhatIf
```

The lock schema accepts an optional `platformAliases` map for tools whose release assets don't follow `{os}_{arch}` naming (such as bicep). When present, `urlTemplate` may reference the `{platform}` placeholder, which is substituted per-platform at download time. It also accepts an optional `unsupportedPlatforms` array for tools that don't ship a build for every platform (tflint, for example, has no `windows-arm64` release); listed platforms must be ABSENT from `sha256` and runtime resolve/install throws `AvmToolException` (AVM1012) when the current host matches. Finally, an optional `archives` map allows tools that ship different archive types per OS (terraform-docs, for example, uses `tar.gz` on darwin/linux and `zip` on windows) — when present, every supported platform must be listed and `urlTemplate` may reference the `{ext}` placeholder which expands to `.zip` / `.tar.gz` / `''` per the resolved archive type. don't follow `{os}_{arch}` naming (such as bicep). When present, `urlTemplate` may reference the `{platform}` placeholder, which is substituted per-platform at download time. It also accepts an optional `unsupportedPlatforms` array for tools that don't ship a build for every platform (tflint, for example, has no `windows-arm64` release); listed platforms must be ABSENT from `sha256` and runtime resolve/install throws `AvmToolException` (AVM1012) when the current host matches.

## Tool cache layout

Installed tools live under `<Data>/tools/` (resolved by `Get-AvmFolder -Kind Tools`):

```
<Data>/tools/<name>/
  .lock                    # cross-process file lock (Lock-AvmToolCache)
  .staging/<short-uuid>/   # in-flight extraction; renamed into place on success
  <version>/
    <entrypoint>[.exe]     # the binary itself (lowercase entrypoint)
    .verified              # marker file written last (cache-hit gate)
    .meta.json             # { name, version, platform, url, sha256, archive, installedAt }
```

The full contributor workflow (`./build.ps1 pre-commit`, individual Pester runs, publish flow) is in [`../../CONTRIBUTING.md`](../../CONTRIBUTING.md).

## Publish to PSGallery

The Azure DevOps release pipeline stages, ESRP-signs, verifies, and uploads the module archive. After ADO promotes the release, GitHub Actions uses the trusted default-branch `scripts/Publish-AvmAuthoring.ps1` to validate the signed archive and publish it to PSGallery. The publisher repeats the case-sensitive layout checks that the `layout` build task uses.
