# Contributing to `Avm.Authoring`

The module's purpose, architecture, and engineering rules live in [docs/quality-spec.md](docs/quality-spec.md) — read it before sending a PR.

The build, test, and lint scaffolding is live. The two things you most likely want:

- **Run unit tests** — `./build.ps1 test`. See [§6](#6-build-test-lint) for other checks.
- **Install / run the module locally in dev mode** — `Import-Module ./src/Avm.Authoring/Avm.Authoring.psd1 -Force`, then use the `avm` CLI from source. See [§3](#3-import-the-module-from-source).

---

## 1. Prerequisites

| Tool                                            | Minimum     | Required for                                       |
| ----------------------------------------------- | ----------- | -------------------------------------------------- |
| [PowerShell 7](https://aka.ms/powershell)       | 7.4 (LTS)   | Everything                                          |
| [Git](https://git-scm.com/downloads)            | 2.40        | Cloning, branching                                  |
| [Microsoft.PowerShell.PSResourceGet](https://learn.microsoft.com/powershell/utility-modules/psresourceget/overview) | 1.0.0 | Publishing (`Publish-PSResource`)                  |
| [Pester](https://pester.dev)                    | Managed pin | Running tests (`./build.ps1 test`)                  |
| [PSScriptAnalyzer](https://learn.microsoft.com/powershell/utility-modules/psscriptanalyzer/overview) | 1.22        | Linting (`./build.ps1 lint`)                        |
| [Invoke-Build](https://github.com/nightroman/Invoke-Build) | 5.11        | Running `./build.ps1` tasks                         |
| [GitHub CLI](https://cli.github.com/)           | 2.40        | Optional — opening PRs from the terminal            |

After cloning the repository, install the build prerequisites (user scope):

```pwsh
Install-PSResource Microsoft.PowerShell.PSResourceGet -Scope CurrentUser
.\scripts\Install-AvmBuildPrerequisites.ps1 -IncludePSScriptAnalyzer -IncludeBicepPolicy
```

Build and runtime commands resolve Pester from `avm.pins.jsonc` through the same
cache-backed prerequisite mechanism, even when a newer version is installed.
Start a fresh PowerShell session if a different Pester version is already loaded.

PS 7.4 is required on **Windows**, **Linux**, and **macOS**. PS 5.1 is explicitly unsupported.

---

## 2. Clone the repo

```pwsh
git clone https://github.com/Azure/azure-verified-modules-tools.git
cd azure-verified-modules-tools
```

Use `Set-Location`, not relative `cd ../..`, when moving around the tree — paths in this guide assume the repo root is the current working directory.

---

## 3. Import the module from source

The simplest dev loop. No install, no copy, no symlink — point `Import-Module` at the manifest.

```pwsh
Import-Module ./src/Avm.Authoring/Avm.Authoring.psd1 -Force
Get-Command -Module Avm.Authoring        # every exported verb + the `avm` alias
avm version                              # reports the source version and warns about updates
avm -SkipModuleVersionCheck doctor       # source builds need an explicit opt-out
Remove-Module Avm.Authoring -Force
```

Re-run `Import-Module … -Force` after any change to `src/Avm.Authoring/*.ps*`.

Source builds identify themselves as version `0.0.0`. Pass
`-SkipModuleVersionCheck` for other local source commands; installed releases
check PowerShell Gallery for updates by default.

`Remove-Module` before the next `-Force` import is good hygiene — it surfaces leaks (orphaned background jobs, registered event handlers, etc.) earlier.

---

## 4. Install the module into your user scope (from source)

For a closer-to-shipped experience without publishing, drop the module folder into your user module path.

### Find your user module path (cross-platform)

```pwsh
$userModulesPath = ($env:PSModulePath -split [System.IO.Path]::PathSeparator)[0]
$userModulesPath
```

Resolves to:

- **Windows**: `~/Documents/PowerShell/Modules`
- **Linux**: `~/.local/share/powershell/Modules`
- **macOS**: `~/.local/share/powershell/Modules`

### Copy in

```pwsh
$src   = Join-Path $PWD 'src/Avm.Authoring'
$dst   = Join-Path $userModulesPath 'Avm.Authoring'
if (Test-Path $dst) { Remove-Item $dst -Recurse -Force }
Copy-Item $src $dst -Recurse
```

Now `Avm.Authoring` autoloads in any new PS 7 session: `Get-AvmAuthoringPlaceholder` just works.

To undo:

```pwsh
$userModulesPath = ($env:PSModulePath -split [System.IO.Path]::PathSeparator)[0]
Remove-Item (Join-Path $userModulesPath 'Avm.Authoring') -Recurse -Force
```

### Or symlink (advanced)

For an inner loop where edits in `src/` are picked up by a fresh shell without copying:

```pwsh
$userModulesPath = ($env:PSModulePath -split [System.IO.Path]::PathSeparator)[0]
$src = Join-Path $PWD 'src/Avm.Authoring'
$dst = Join-Path $userModulesPath 'Avm.Authoring'
if (Test-Path $dst) { Remove-Item $dst -Recurse -Force }
New-Item -ItemType SymbolicLink -Path $dst -Target $src
```

> **Windows**: creating a symlink needs either an elevated shell **or** Developer Mode enabled (Settings → System → For developers).

---

## 5. Validate the module layout

The layout check (`Test-AvmModuleLayout`) enforces that the on-disk folder,
file, and manifest casing matches `Avm.Authoring` exactly. Run it any time via
the `layout` task (it's also the first step of `pre-commit` and `ci`):

```pwsh
./build.ps1 layout
```

Expected output:

```text
  layout OK: Avm.Authoring <version> (PS >= 7.4)
```

`./build.ps1 build` applies the same hard casing guards while staging, so a green `build` is also a publish-path dry run. The release scripts themselves live in the ADO pipeline (see [§8](#8-cut-a-release-maintainers-only)), not in this repo.

If either throws a casing error, the on-disk folder, file, or manifest casing
has drifted from `Avm.Authoring` / `Avm.Authoring.psd1` /
`Avm.Authoring.psm1`. Fix the casing on disk (rename the folder via
`Move-Item` to a different name, then back to the correct one) before retrying.

---

## 6. Build, test, lint

Required E2E scenarios are selected by module type for both Bicep and Terraform:
resource modules require defaults and WAF-aligned examples; pattern and utility
modules require defaults only. Scenario names accept `default`, `defaults`,
`defaults.<suffix>`, and `defaults-<suffix>`. WAF-aligned names accept
`waf-aligned`, `waf-aligned.<suffix>`, and `waf-aligned-<suffix>`. Scoped names
ending in `.defaults` or `.waf-aligned` are also accepted, for example
`linux.defaults`. Every matching example not excluded by `.e2eignore` is
included in the required set; other examples are optional. Missing required
scenarios are reported, but their absence does not yet block merging. A
required scenario excluded by `.e2eignore` is treated as missing: it produces
a warning but does not fail the check. Bicep exclusions must contain a
nonempty UTF-8 explanation.

The Reliability policy baseline remains required for every Bicep module type.
The AVM WAF Security baseline is required for resource modules and warning-only
for pattern and utility modules.

The Invoke-Build task graph lives at `build/avm.build.ps1`; always invoke it through the `./build.ps1 <task>` forwarder from the repo root. Run the checks needed to validate your change locally; the pull-request workflows provide the broader validation.

```pwsh
./build.ps1 pre-commit        # docs-check + layout + lint + all unit/component tests
./build.ps1 ci                # full local CI gate: docs-check + layout + lint + coverage + component
./build.ps1 ci-tests          # docs-check + layout + all unit/component tests

# Individual tasks
./build.ps1 layout            # casing + manifest-shape guard (Test-AvmModuleLayout)
./build.ps1 lint              # PSScriptAnalyzer with repo settings + custom rules
./build.ps1 test              # Pester unit tests (excludes Component + Integration)
./build.ps1 coverage          # unit/component tests + coverage gate (70% line floor)
./build.ps1 component         # Pester Component tier (real FS + real subprocess, stub binaries, no network)
./build.ps1 test,component -TestGroup Authoring
./build.ps1 test,component -TestGroup RepositoryManagement
./build.ps1 test-workflows    # workflow definitions, installation behavior and CI contracts
./build.ps1 integration       # public acceptance (real network + real binaries; not part of ci/pre-commit)
./build.ps1 integration -IntegrationGroup Terraform # Full pre-commit twice, mocked units and pr-check
./build.ps1 integration -IntegrationGroup Bicep # Compiler, docs and native policy; no deployment
./build.ps1 qualification -QualificationGroup Native # Focused HCL/provider/state compatibility
./build.ps1 qualification -QualificationGroup Package # Downloads, attestation and cold/offline bootstrap
./build.ps1 build             # stage a publishable tree under ./out/Avm.Authoring + verify exports
./build.ps1 clean             # remove ./out
./build.ps1 ?                 # list every task
```

Notes:

- `test` runs the **unit** tier only. The `Component` and `Integration` tiers are separate tasks (and separate `-Tag`s) so routine local runs stay fast and offline.
- For routine changes, run `./build.ps1 test` and any focused checks needed for the changed behavior. Run `./build.ps1 docs` when exported cmdlet help changes, and commit the generated reference pages. Do not run the full `pre-commit`, `ci`, or `ci-tests` task locally by default; the pull-request workflows run their checks independently and concurrently. Run broader checks locally only when needed to diagnose or reproduce a failure.
- `integration` and `qualification` use real pinned tools and network downloads; neither runs in `pre-commit` or `ci`.
- Terraform acceptance requires authorized policy-plan credentials for full pr-check. Do not exclude steps to manufacture a local pass. Canonical input must remain byte-identical on both public pre-commit runs; the migration fixture allows only its reviewed first-pass changes. Both compare authored files, docs, tests, dotfiles and tracked locks again after pr-check.
- Integration defaults to both ecosystems. Bicep has its own compiler/metadata/policy selection; Terraform selects only the public user flows. Native compatibility runs once per OS outside the two Terraform fixture legs. Package qualification runs independently for pin/bootstrap/release-related changes. Unknown integration files fail selection until assigned.
- `build` stages the module as-committed. Version stamping is a release-time concern and lives in the ADO pipeline, so the in-repo `src/Avm.Authoring/Avm.Authoring.psd1` is never rewritten by the build.
- A first run installs nothing for you — make sure the prerequisites in [§1](#1-prerequisites) (InvokeBuild, Pester, PSScriptAnalyzer) are present.

`Authoring: CI`, `Authoring: Package qualification`, `Workflows: CI` and
`Repos: CI` run independently using native
GitHub path filters on pull requests and main pushes. Each includes its tests
and relevant shared dependencies and can be dispatched manually on its own.
Only authoring retains the cross-platform matrix; workflow and
repository-management tests run on Ubuntu. Unrelated documentation-only changes
intentionally skip CI. Each workflow reports its own results.
After pushing, monitor all pull-request checks to completion, investigate any
failures, and push fixes. See the workflow files for current CI path filters and
test groups. The quality spec describes the general testing standard.

---

## 7. Run a single Pester test

The test tree lives at `tests/Pester/{Unit,Component,Integration}/`. To run one file directly with Pester (bypassing the build task):

```pwsh
Invoke-Pester -Path ./tests/Pester/Unit/Public/Invoke-AvmPreCommit.Tests.ps1 -Output Detailed
```

To run one `It` / `Describe` block by name:

```pwsh
Invoke-Pester -Path ./tests/Pester/Unit -FullNameFilter '*Invoke-AvmPreCommit*'
```

Component and Integration tests are tagged, so target them with `-Tag`:

```pwsh
Invoke-Pester -Path ./tests/Pester/Component -Tag Component -Output Detailed
```

---

## 8. Cut a release (maintainers only)

The **Publish Avm.Authoring to MAR** pipeline in `github-private/azure/Azure-Verified-Modules` ESRP-signs the module and publishes it through EV2. The GitHub workflow publishes the same signed files from MCR, the public MAR mirror, to PowerShell Gallery. It does not change the GitHub release or add assets.

Releases are driven by the git tag, not by the manifest. The committed
`ModuleVersion` is always `0.0.0` to identify source builds. You do **not** need
to bump it before tagging: the pipeline stamps the tag version into the staged
manifest at build time.

1. *(Optional but preferred)* add a `## [X.Y.Z] - YYYY-MM-DD` section to `CHANGELOG.md`. When present it becomes the PSGallery release notes stamped into the manifest.
1. Publish a **full GitHub release** against the stable tag `vX.Y.Z`, with the title and release notes you want. No assets are needed.
1. Queue **Publish Avm.Authoring to MAR** with that exact tag and approve the rollout. Leave `dryRun` unticked for a real release.
1. The hourly **Authoring: Release** workflow publishes every full release whose exact version is available in MCR but not yet on PowerShell Gallery. To retry one version, dispatch the workflow with its tag after it reaches MCR.

A draft does not create its tag. For a MAR-only version, push a stable tag without publishing a full GitHub release. The Gallery workflow checks out the trusted default branch and validates the package version and signature blocks before publishing. It does not rebuild or re-sign the module.

To preview locally what the pipeline will stage:

```pwsh
./build.ps1 build
Test-ModuleManifest ./out/Avm.Authoring/Avm.Authoring.psd1
```

Version stamping and release-note extraction happen in the pipeline, so the staged manifest here carries the committed `ModuleVersion` rather than the tag's.

Note that `build` produces an **unsigned** staged module. Only the ADO pipeline can sign, so a locally built module is for inspection and break-glass publishing, never for a normal release.

### Release Terraform monorepo modules

Use the [Azure/avm caller YAML](repository-management/repository-sync/README.md#azureavm-workflow-callers)
for the Bicep-style PR check, label rerun, manual release, and Do Not Merge
workflows.

Before enabling write runs, configure `Restrict v1+ release tags` in
`Azure/avm` under **Settings > Rules > Rulesets**. Tools repository sync
manages standalone module rulesets, not the monorepo's settings.

| Setting | Value |
|---|---|
| Target and enforcement | Tags; Active |
| Include ref | `refs/tags/tf/**/[1-9]*.[0-9]*.[0-9]*` |
| Rule | Restrict creations |
| Only bypass actor | `@Azure/azure-verified-modules-engineering-owners`; Always |

The pattern matches nested module tags such as `tf/res/network/foo/1.2.3`
but not `tf/res/network/foo/0.2.3`. Verify effective protection before the
canary, including a separate no-bypass rule for tag updates/deletions. As in
standalone repositories, write-access actors can also create 0.x tags.

For now, a `major` label increments the minor version. Fleet release runs
report skipped v1+ proposals in the summary and continue with eligible 0.x
modules. Explicit v1+ requests fail. This is enforced at release time, not
by an extra PR approval.

Blank module-path and non-dry-run releases pause in the selector's
`publish-approval` job after its proposal summary is complete. Azure/avm configures
the engineering owners team as required reviewers; path-scoped and dry-run
selections do not reference the environment. The writer revalidates the approved
digest and confirms that the target is still upstream main immediately before
creating a tag. A blank target uses the dispatched commit and fails if main has
moved. The workflow creates the annotated monorepo tag and its GitHub Release.

Both release jobs require `Avm.Authoring` with `TerraformMonorepoRelease = 7`,
`TerraformMonorepoReleaseNotes = 1`, and
`TerraformMonorepoReleaseApprovalSummary = 1`. Publish a compatible package
before updating the Azure/avm caller pins; older packages cannot produce the
approval summary required by the workflow.

### Publish a released Terraform module

**Repos: Terraform Publish** runs hourly for modules with `tf/` tags created in
the last seven days and daily for every module in Azure/avm. Run it manually
with a module path or tag, or blank for every module. Unlike Bicep, Terraform
needs this step because the Registry still reads the standalone repository. The
publisher uses the existing AVM App and shares repo sync's per-module lock. Repo
sync owns the publishing repository's rulesets; the publisher does not check them.

For each module, it publishes every pending version in order: it fast-forwards
the default branch to the snapshot, then writes the legacy tag and Release. A
failure stops that module only; the next run resumes from the remote state. It
then checks for up to five minutes that the public Registry lists each version,
and only warns if it does not.
Escalate conflicting state or Registry issues to AVM engineering owners.

---

## 9. Publish to PSGallery by hand (break-glass only)

Don't run this unless the ADO pipeline is broken, you're a PSGallery owner of the `Avm.Authoring` package, and you intend to ship. **This publishes an unsigned module** — it fails the signing requirement the pipeline exists to satisfy, so treat it as an incident-recovery path and re-publish a signed build as soon as the pipeline is working.

```pwsh
# Temporarily set ModuleVersion in src/Avm.Authoring/Avm.Authoring.psd1 to the version you intend
# to ship, then stage it. Revert that edit afterwards — the repo manifest is not the source of truth.
./build.ps1 build
Test-ModuleManifest ./out/Avm.Authoring/Avm.Authoring.psd1

$key = Read-Host -AsSecureString -Prompt 'Paste your PSGallery API key (input is hidden)'
Publish-PSResource -Path ./out/Avm.Authoring -ApiKey (ConvertFrom-SecureString $key -AsPlainText) -Repository PSGallery
Remove-Variable key
Remove-Item (Get-PSReadLineOption).HistorySavePath -Force  # clear the history file just in case
```

**Never** pass the API key as a positional argument to `Read-Host -Prompt` or paste it into the chat / commit message / shell history. `./build.ps1 build` asserts the on-disk casing matches the manifest while staging, so publishing the staged tree keeps that guard — but it is still the pipeline, not this path, that is the sanctioned way to ship.

---

## 10. OS-specific notes

### Windows

- Use PowerShell 7, not Windows PowerShell 5.1. `pwsh` not `powershell`.
- `Copy-Item` and `Move-Item` are case-preserving but not case-sensitive — renames within the same casing class are silent no-ops. To change a folder or file's casing, rename to a different name first and then to the desired casing.
- Symlinks need Developer Mode or an elevated shell.
- The module forces the console to UTF-8 at import time (`[Console]::OutputEncoding` + `$OutputEncoding`) so subprocess stdout/stderr from `terraform`, `bicep`, `tflint`, `conftest`, and friends decode cleanly. The default Windows console code page (1252, 437) mangles UTF-8 bytes. To opt out — for example, you've already configured the console deliberately for non-AVM tooling — set the environment variable **before** importing the module:

   ```pwsh
   $env:AVM_NO_CONSOLE_CONFIG = '1'
   Import-Module ./src/Avm.Authoring/Avm.Authoring.psd1 -Force
   ```

   The opt-out is Windows-only — Linux and macOS use UTF-8 natively, so the module skips the encoding setup on those platforms regardless of `AVM_NO_CONSOLE_CONFIG`. The mechanism lives in `src/Avm.Authoring/Avm.Authoring.psm1` (top-of-file `if` block).

### Linux

- If you installed PS via the `dotnet tool` channel, `pwsh` lives under `~/.dotnet/tools/`. Add it to PATH.
- Filesystem is case-sensitive by default — code that breaks on Linux but not Windows is almost always a casing bug.

### macOS

- APFS is case-insensitive *but* case-preserving by default, like NTFS. The PSGallery casing trap from May 2026 reproduces here. Treat as case-sensitive.
- Apple Silicon is the full-matrix target; Intel Macs run smoke tests only in CI.

---

## 11. Branch and PR workflow

1. Fork the repo and create a feature branch off `main`:

   ```pwsh
   git switch -c feat/<short-description>
   ```

2. Make changes, keeping the PR focused on a single concern.
3. Run the relevant local checks before pushing. For code changes, run `./build.ps1 test` and focused checks as needed. If exported cmdlet help changed, run `./build.ps1 docs` and include the generated Markdown.
4. Commit. Prefer [Conventional Commits](https://www.conventionalcommits.org/) (`feat:`, `fix:`, `docs:`, `chore:`).
5. Push and open a PR against `Azure/azure-verified-modules-tools:main`. Link the relevant phase / spec section in the description.
6. Monitor PR checks to completion and fix failures. Address review comments via `git commit --fixup` + `git rebase -i --autosquash` before merge, not force-push reflinks.

---

## 12. What to read before changing anything

| Topic                                            | File                                                                 |
| ------------------------------------------------ | -------------------------------------------------------------------- |
| Purpose, architecture, and engineering rules      | [docs/quality-spec.md](docs/quality-spec.md)                         |
| Public cmdlet and parameter reference             | [docs/reference/README.md](docs/reference/README.md)                 |
| Module placeholder details                         | [src/Avm.Authoring/README.md](src/Avm.Authoring/README.md)           |
