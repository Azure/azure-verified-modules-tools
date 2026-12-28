# Bicep engine

`avm init` scaffolds a local module; `-Proposed` creates only metadata. The
repeatable Bicep chain formats, lints, validates, compiles `main.bicep` into
`main.json`, and renders documentation without deploying or publishing.

`avm docs` uses the pinned Bicep CLI and packaged versioned Scriban template.
An explicit `documentation.template.file` in the nearest `bicepconfig.json`
must remain relative to that config and point to an exact canonical copy.
No caller config or template is required or created. Source files and compiled JSON
supply generated content; authored Notes live in an adjacent
`README.notes.md` body-only sidecar. When migrating existing Notes, move their
body into the sidecar before generating documentation. Use
`avm docs -CheckDrift` to compare without writes; `-IncludeRenderedContent`
returns generated text only in drift mode.
Trailing directory separators in `-Path` do not become part of generated
registry references or module symbols.

The registry's existing generator and CI remain authoritative until the
independent full-registry byte comparison matches every source-backed README
apart from the eight separately reported Key Vault JSON-example comments,
and verifies the source-less READMEs separately. Do not bulk regenerate or
replace the registry's generator based on component tests alone.
