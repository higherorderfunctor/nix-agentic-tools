# CLIProxyAPI extraction: the v8 configuration shape

> **Last verified:** 2026-12-15 — in 8.1.27 Meta and xAI reuse the Codex key
> struct and clear the HTTP-to-WebSocket flag during key normalization.

## Why reflection also needs the v8 tables

`packages/docs/cliproxyapi-zhipuai-docs/package.nix` pins three official
Markdown documents through `webDocsLib.mkSnapshot`, shared with `kimchi-docs`
and `slack-mcp`. Its explicit URL-to-path mapping produces a recursively hashed
snapshot. The `cliproxyapi-zhipuai-docs` update target fetches the mutable URLs
on every sweep, keeps pins unchanged when the bytes match, and validates changed
pages with `extract/zhipuai.py` before publishing the content and NAR hashes.
`extract/zhipuai.py` parses the overview's chat API table, Claude Code's JSON
environment example, and the quick start's Python AST for the two base URLs.
Featured, Language and Text Models tables, including the block-quoted Language
Models table, require a known chat reference for ordinary Model API offers. A
model with an explicit Coding Plan availability and pending Model API notice
must have one row linking only to its matching official guide. Its identity is
recorded in `codingPlanOnly`. Links can be relative or absolute on
`https://docs.z.ai`. Image, tool and agent sections are excluded. Unknown
sections or references, a model listed twice within or across chat tables,
missing tables, ambiguous URLs, malformed tier bullets, or a tier pointing
outside the catalog fail extraction. The fixtures exclude prose-only model
mentions and image models.

The Claude Code page's explicitly labeled default tier bullets are parsed as
prose (the regex tier: no executable mapping or structured source exists). Later
manual JSON examples disagree with those bullets; the extractor selects the
explicit defaults, and its fixture preserves that distinction. Endpoint examples
are checked separately: identical URLs may repeat, conflicting values fail. All
three tiers must be present, so a changed or unclassified tier fails. These
facts do not alter harness environment variables.

`packages/docs/cliproxyapi-opencode-go-docs/package.nix` pins OpenCode Go's
public model catalog (`models.json`). The catalog stamps every model's `created`
with the fetch time, so the source's `normalize` filter (jq: drop `created`,
sort models by id and keys) runs before content hashing; a raw pin would change
on every sweep. `normalize` is the only mkSnapshot addition: per-source, stdin
to stdout, in both the build and the updater. `extract/opencode-go.py` copies
each catalog entry without `created` and `go` into `opencodeGo.models` and reads
`opencodeGo.monthlyLimits.<plan>.<id>` (dollars, or `"unlimited"`) from the
entry's `go.monthly_usage`, which a free model sets to null. The Go docs page
carries no per-model limits, so it is not pinned. A model with no
`go.monthly_usage`, a plan set other than `go`, `go-plus` and `go-teams`, or a
limit that is not a number fails. `checks/opencode-go.py` holds the refusal
fixtures.

To regenerate facts from the current pins, run
`nix run .#checks.x86_64-linux.cliproxyapi-extracted.passthru.regenerate`.
`cliproxyapi-extracted` joins the config and both vendor extractions and checks
their shared committed facts through `mkOwnerCheck`.

`v8Paths` contains relocated paths, not a schema. Fields already at their v8
paths, such as `routing.*` and `models.*`, have no relocation entry. Upstream
key families also change shape through `v8KeyFamilies` and `sharedKeyFields`.
Reading only the relocation table or only the reflected structs loses part of
the configuration.

`extract/config_test.go` is copied into the pinned source's `internal/config`
package so it can read those unexported tables. It reflects every YAML-tagged
`Config` field, rewrites legacy prefixes through `v8Paths` and `v8StructPaths`,
and retains unchanged paths whose roots `v8AllowedRoots()` accepts. Every
relocated current path must appear in the result or extraction fails. Scalar
roots accepted by `v8AllowedRoots()` but absent from the structs, including
`config-version`, take their key and type from the canonical template. The one
nested separately decoded exception is `server.server-id`: CPA's custom YAML
decoder reads it directly from the raw YAML node through its own `serverIDPath`,
while its `yaml:"-"` tag keeps the normal field walk from seeing it. The
extractor therefore reflects `Config.ServerID` at that production path. Every
other nested template key still requires a reflected node and remains an
extraction failure when absent.

An upstream key family becomes `api-keys.<family>[]` groups holding `name` and
`keys`; `isV8GroupKeyField` supplies the group fields to both CPA's loader and
the extractor, including Claude's provider-specific `tool-aliases` map. This
keeps accepted group fields in the generated settings type without another field
list. `isV8GroupedFamily` supplies the grouped-family decision to v8 loading,
serialization and extraction. OpenAI compatibility and passthrough keep their
group structs with `api-key-entries` renamed to `keys`. The v8 group loader does
not read `auth-index`, so those fields are omitted. In 8.1.27, Meta and xAI
reuse the Codex key struct but
[clear the HTTP-to-WebSocket flag during key normalization](https://github.com/router-for-me/CLIProxyAPI/blob/v8.1.27/internal/config/config_normalization.go#L415-L430).
The extractor advertises the flag on Codex keys only and checks that its shape
agrees with the native loader.

## Measured data

The package's `passthru.extracted` is `lib/extracted`'s `goTestExtract`: it
copies `package.src`, the `applyPatches` tree, so the facts include what the
carried allowlist, tool-shim and [passthrough](cliproxyapi-passthrough.md)
patches add to the config schema. It also copies the package's `goModules`,
installs the extractor test beside the shared
`lib/extracted/go/nat_shared_test.go` (node types, the field walk, the output)
and runs it with the package's Go toolchain. `GOPROXY=off`,
`GOFLAGS=-mod=vendor` and `GOTOOLCHAIN=local` keep extraction offline. The
YAML-specific typing (durations, `yaml.Node`, decoder probes) stays here.

Each node holds its measured `type`, its field's Go doc `description` parsed
with `go/parser`, and the `template` comment at the same path in
`config.example.yaml`. Path grammar uses `.` between keys, `[]` for a list
element and `.<name>` for a map value. Every ancestor of a node is a node: v8
sections that no Go struct declares (`server`, `access`, `upstream`, ...) are
`object` nodes carrying the template's section comment. A key the template sets
with no node fails extraction, except below an `any` node. Structs that flatten
into the same mapping join their descriptions; conflicting leaves fail
extraction. A type with a custom YAML decoder is typed by probing that decoder
through yaml.v3: try the scalar `true`, then the sequence `[]`, stopping at the
first success, which makes it `any`. Only if both reject, decode the mapping
`{}`; acceptance makes it an `object` whose reflected fields are its children,
as for a plain struct. A decoder that rejects `{}` is probed once more with
`{k: v}` and publishes the kind Go reflects: `PayloadReplacement`
(`requests.payload.replace[].replacements[]`) is a `map[string]string` whose
decoder requires exactly one entry, so it is a `map`. Rejection of both mappings
fails extraction with the path and Go type. `credentials.concurrency` and
`oauth.providers.codex.live-media-relay` decode into plain structs and are
`object`; `multimedia.disable-image-generation` reads `true` and
`plugins.configs.<name>` keeps any YAML subtree, so both are `any`. An `any`
struct still retains its known child fields: the mapping form of
`plugins.configs.<name>` has the measured `enabled` and `priority` fields.

The raw has one `config` tree. `extracted/facts.json` declares it as an opaque
`object` because its keys contain dots, with one Linux measurement because the
configuration shape is host-independent. Shared `lib/extracted` owns loading,
platform carrying and regeneration. The reconciliation reader consumes the
declared object directly.

The passthrough envelope fields `unwrap` and `usage-path` are measured through
the same extractor as the other group fields; the rendered all-fields sample
gives their paths valid values.

## Hand annotations

`extract/annotations.json` supplies reasons for credential-bearing config paths.
It contains descriptions of credentials, never credential values.
`extract/rules.nix` reconciles these rows against `config` through the shared
facts loader and `reconcile`.

A `*` pattern matches one key made of letters, digits, `_` or `-`, allowing a
single row such as `api-keys.*[].keys[].api-key` to cover every family. A stale
literal or pattern fails, overlapping rows fail, and a new credential-shaped
string path requires a reason. The shared classifier is
`lib/redact/classify.nix`.

## Checks and updates

`cliproxyapi-extracted` compares the fresh extraction with the committed facts
and checks annotation reconciliation. Regenerate from the repository root:

```bash
nix run .#checks.x86_64-linux.cliproxyapi-extracted.passthru.regenerate
```

`cliproxyapi-grouped-family` checks compatibility loading and serialization
against explicit grouped and legacy fixtures, so a grouped-family change cannot
split compatibility groups into flat keys or drop group-only fields.
