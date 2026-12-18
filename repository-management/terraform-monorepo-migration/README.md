# Temporary Terraform monorepo migration helpers

These helpers are temporary one-off tooling for migrating Terraform AVM modules
into the `Azure/avm` monorepo. They will be deleted after the last module
migrates. Tracking is handled internally.

Follow the ordered
[one-off import procedure](../repository-sync/README.md#one-off-import-procedure)
for live migration work. Its repository freeze, import, publishing-only apply,
and release steps are separate approval gates.

`Copy-AvmLegacyTagsAndReleases.ps1` copies reviewed historical tags and Release
notes after the imported commits are on `Azure/avm` `main`. Import-side
commit-message rewriting must leave URL fragments unchanged; the accepted
pattern excludes `#N` preceded by a word, punctuation, or `/` character:
`(?<![A-Za-z0-9_./-])#(?=\d)`.
