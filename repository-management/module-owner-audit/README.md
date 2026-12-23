# Module owner audit

[`Invoke-AvmModuleOwnerAudit.ps1`](scripts/Invoke-AvmModuleOwnerAudit.ps1)
checks the owners of every AVM root module against `Azure` GitHub organization
membership. Membership is the audit signal that an owner is still an active
Microsoft FTE. It is a signal, not proof of FTE status. The audit reports
modules that would be orphaned or lose owners, and modules that already have no
owners. It can optionally remediate both ecosystems through metadata pull
requests.

It does not read, create, update or close GitHub issues, and it does not change
project boards. Orphaned modules are reported from the module catalog.

This is an operator tool for the AVM core team. It is not run on a schedule
and has no workflow. The default mode is report-only.

## How owners are classified

The audit reads the published catalog
(`Azure/Azure-Verified-Modules` `docs/static/module-indexes/v1/modules.json` on
`main`) using the same integrity-verified reader as
[reviewer routing](../reviewer-routing/). The catalog is the source of truth for
the report. A sync job builds it, so it can lag or go stale if that job fails.
When a result looks wrong, check the module's root `metadata.json`. A catalog
entry without an `owners` array stops the audit instead of counting as no owners.
The audit covers only root modules: child modules inherit owners and must not
declare them.

| Owner status | Meaning | Action |
| --- | --- | --- |
| `Active` | Member of the `Azure` org and the `azure-verified-modules-module-contributors` team | Keep |
| `ActiveNotInTeam` | Member of the `Azure` org but not the team | Keep. Ask the owner to join the [access package](https://aka.ms/avm/id/access-package/module-contributor) |
| `NotInOrg` | GitHub account exists but is not in the `Azure` org | Remove |
| `AccountNotFound` | GitHub account deleted or renamed | Remove |
| `Exempt` | Listed in `-ExemptHandles` or `-ExemptHandlesPath` | Keep |
| `TeamOwner` | Owner is a team that exists in the `Azure` org. Its members are not checked | Keep |
| `TeamNotFound` | Owner is a team that does not exist in the `Azure` org | Remove |

`Azure` org membership requires a Microsoft identity linked through the Open
Source Portal, so the audit uses it as the FTE signal. A removed owner who is
still an FTE can rejoin the org and the team, and then be re-added.

## Verdicts

Each root module gets one verdict. They are listed below in priority order.
Proposed modules are reported in their own section and are never changed.
Deprecated modules are not audited.

| Verdict | Condition | `-Apply` action |
| --- | --- | --- |
| `WouldOrphan` | Available module with no active owner left | Set `owners` to `[]` |
| `OwnerReduction` | Inactive owners present, at least one active owner remains | Remove the inactive owners |
| `Orphaned` | The catalog lists no owners | None (report only) |
| `NeedsTeamJoin` | All owners active, at least one is `ActiveNotInTeam` | None (contact the owner) |
| `OK` | Nothing to do | None |

## Usage

The script needs PowerShell 7.4+ and `gh` authenticated as an `Azure` org
member with the `repo` and `read:org` scopes. Import Avm.Authoring
first. `-Apply` needs version 0.20.0 or later, or this repository's `src` build.

```pwsh
Import-Module ./src/Avm.Authoring/Avm.Authoring.psd1
./repository-management/module-owner-audit/scripts/Invoke-AvmModuleOwnerAudit.ps1
```

A full run makes around 150 GitHub API calls and takes about 80 seconds. It
prints the report, then writes two CSVs and a run log to `-OutputPath`
(default: `<temp>/avm-owner-audit`):

- `*-modules.csv`: one row per module
- `*-owners.csv`: one row per module owner, with the action to take

The terminal report shows a verdict matrix by language and module type
(`Bicep-Res` … `TF-Utl`). It then lists each verdict grouped under
`-- <Language> / <Type>` headers, followed by the owners to contact and the
proposed modules.

| Parameter | Purpose |
| --- | --- |
| `-Ecosystem bicep, terraform` | Limit by language |
| `-ModuleType resource, pattern, utility` | Limit by module type |
| `-ModuleFilter 'avm/res/network/*'` | Limit by module name, path or repository wildcard |
| `-ExemptHandles`, `-ExemptHandlesPath` | Never treat these handles as inactive |
| `-Apply` | Make changes. Each change asks for confirmation unless `-Force` is set. `-WhatIf` previews |
| `-MaxChanges n` | Cap module-level changes |
| `-TargetRepoOverride` | Test against a sandbox repository |

## What `-Apply` changes

1. Before editing, it re-reads the live root `metadata.json` on the default
   branch. It uses the live owners, not the catalog list, so an owner added
   since the last catalog sync is kept. It skips the module when the file or its
   `owners` array cannot be read, or when the inactive owners are already gone.
   It replaces only the text of the `owners` array, keeping the rest of the
   formatting, and validates the result with `Test-AvmModuleMetadata`. It
   writes the file to the new branch only if its blob SHA still matches the
   live read, so a change that lands before the branch is created is never
   overwritten. That module is skipped and left for the next run.
2. It pushes an `avm-owner-audit/<yyyyMMdd>` branch directly to each
   repository and opens one pull request per repository. That means one batch
   PR for `Azure/bicep-registry-modules` and one PR per Terraform repository.
3. Each PR is titled
   `chore(metadata): remove inactive module owners [AVM owner audit]`. It
   gets the `Type: AVM` and `Needs: Core Team` labels where those exist, and
   requests review from `@Azure/azure-verified-modules-module-owners` and
   `@Azure/azure-verified-modules-engineering-owners`. The body lists the
   removed owners and @mentions them.
4. A repository that already has an open `avm-owner-audit/*` PR is skipped.

These are metadata-only changes, so no module release is needed. The catalog
sync publishes the new ownership. Labels are never created, child metadata is
never edited, and the tool does not change repository permissions or issues.
