# Kimchi factory (mkKimchi)

> **Last verified:** 2027-01-01 — Kimchi 1.72.0 reads saved model thinking
> levels from user config. The extractor counts the inline property read and the
> factory leaves the preference under Kimchi's ownership. It also binds a read
> that is a branch of a conditional, counts `readJson` like `readConfigObject`,
> and skips the legacy PR-cost consent file, which is runtime state. 1.72.0 adds
> the `review` custom-lens config, written by hand from its parser's input
> shape, and removes the `teleport.compactHint.enabled` setting.
>
> **Settled — do not relitigate.** Walking `main()`'s body in place was tried on
> PR #2747 and rejected: two review rounds found false fixed-variable facts from
> early returns, reassignment, callbacks, generators, parameter defaults and
> nested helpers. Real entry.ts writes nothing inside functions.

`packages/kimchi/lib/mkKimchi.nix` is an `lib.ai.app.mkRuntime` participant,
closest in shape to `mkKiro` (dual config trees with runtime-writable user
settings). The HM and devenv modules are thin shims that apply `hmTransform` /
`devenvTransform` to the record.

Its record-level `config`, `kimchiDelivery`, serves both backends with the
merged pools supplied by `mkBackendTransform.nix`. Every surface stages content,
format and method in `ai.kimchi._generatedFiles`; the ai-module layer-1 helper
forwards them through `ai.kimchi.files` to `ai.files`. One record-level
`installPackage` likewise serves both, adding the exact-cwd guard on devenv
only.

The factory consumes Kimchi-shaped JSON from `ai.kimchi.native.settings` and
`ai.kimchi.native.harnessSettings`. The closed `ai.kimchi.settings` submodule is
the shared normalized surface. Its `reasoningEffort` field lowers losslessly to
`native.harnessSettings.defaultThinkingLevel` at `mkDefault` priority, so an
explicit native harness value wins: pi 1.6.0's `ThinkingLevel` is a superset of
the normalized enum, and pi reads the key from the merged user and project
harness settings. Locked by `module-kimchi-normalized-reasoning-effort`. On
devenv the key lands in the project harness `settings.json`, so a root effort
alone creates that exact-cwd, trust-gated file: Kimchi applies it only in a
trusted project, and the wrapper refuses launches below the devenv root. That is
the uniform consequence of any project harness setting, and the only way to
deliver effort at project scope.

Model selection is configuration Nix owns. Since 1.5.1, Kimchi moves an
Auto-entitled account to Auto on its own: it rolls back a non-Auto session model
on every fresh main launch with no CLI model choice, whatever that model's
source, and persists Auto (described at the declaration in `mkKimchi.nix`). The
next activation restores the declared leaves, but on such an account a declared
non-Auto model never survives a fresh main launch. Whenever HM manages the user
harness `settings.json` it declares:

- **The model**: `defaultProvider = "kimchi-dev"` and `defaultModel = "auto"`,
  at priority 1200 (`autoModelPriority`), below `mkDefault`. Both defaults are a
  module of the HM option _type_ (`hmHarnessDefaults`), not a definition of the
  option: an outer definition sits at normal priority, so the outer option's
  `filterOverrides` would drop a consumer's whole-attrset
  `harnessSettings = lib.mkDefault {…}` before the submodule saw it. That is why
  `native` is declared per backend. The pair is coupled: a consumer who declares
  either half at `mkDefault` or stronger, `null` included, gets neither half
  from the module, so a lone `defaultModel` on another provider never pairs with
  `kimchi-dev`, and `defaultModel = null` opts out of both. A weaker declaration
  (`mkOptionDefault`, `mkOverride` above 1200) loses to the default, and
  `mkOverride 1200` is a conflict error. The test reads each option's
  `highestPrio` inside the submodule, which looks at definition priorities and
  not values, so it cannot recurse. The shared `ai.settings` surface has no
  model field, so these two native keys are the only declaration path.
  - **Nix owns the pair.** Kimchi can persist a startup `--model`, `/model`
    set-default, the `set_model` tool, and ACP model changes, and since 1.5.1 it
    persists Auto itself on an Auto-entitled account. The next activation
    restores only the declared model leaves and preserves unrelated runtime
    state. That restore does not make a non-Auto model stick on an Auto-entitled
    account: Kimchi switches back to Auto and persists it on the next fresh main
    launch. Use `--model` at launch or `/model` during the session to select a
    different model.
  - **Project scope.** Devenv inherits the user's model choice. Supplying an
    implicit project default would create a project harness file for every user,
    subject every launch to the trust and exact-cwd checks, and override the
    Home Manager default. The account's Auto policy also applies when it starts
    a fresh main session from a project default. See
    `module-kimchi-auto-model-default`.

`packages/kimchi/extracted/` measures the two native settings surfaces and the
environment variables Kimchi and pi read, and pi’s `virtualPackages` from its
`core/extensions/virtual-modules.js` literal `VIRTUAL_MODULES` keys
(deduplicated npm package names). Consumers load the declared aggregate through
`lib.extracted`: the workflows recipe reads `virtualPackages` directly, while
`lib/extracted.nix` generates the closed `native.settings` (from
`config.keys.<name>`) and `native.harnessSettings` (from `harness.keys.<name>`)
option trees: scalars and enums map directly, objects with properties become
closed submodules, `additionalProperties` becomes `attrsOf`, and arrays keep
untyped elements unless they are scalars, because `filterNulls` does not recurse
into lists. So a key upstream adds to pi's `Settings` or to config.ts's
`readConfigExtras` becomes an option at the next re-extraction, and a key it
removes fails its consumer as an unknown option instead of writing bytes nothing
reads. Every option is `nullOr` with a null default. Config annotations may
carry `aliasFor` or `excluded`; harness annotations may carry `type` or
`excluded`. Names whose facts suffice need no row. `extract/rules.nix` defines
the config, environment and harness surfaces once, using the shared
`extractedLib` function’s `reconcile`. Recipes receive the function through
`scopeArgs`, checks through module arguments. `mkKimchi` binds
`lib.ai.extracted` independently of runtime package replacements. Consumers
merge those rows with the committed facts; extraction itself emits facts and
clones alias types from the rows' `aliasFor` references. Alias keys and inert
keys have no option. A key is inert when upstream tags its `KimchiConfig` member
`@deprecated` and no Kimchi code consumes it: nothing reads the loaded member,
and nothing outside `config.ts` reads the raw `readConfigExtras` member, while
`config.ts` still parses it to warn that it is obsolete. A release that consumes
it again clears the flag, and the key becomes an option. Secret exclusions
(`apiKey`, its alias, and `gitTokens`) live in the config rows, naming
`ai.kimchi.apiKey` or `ai.kimchi.gitTokens` as their delivery path. The option
generator takes its types from the reconciled facts. It adds a description note
to `settings.skillPaths`. If that option disappears, `report.staleNotes` reports
the unused note and `kimchi-native-options` fails. Reconcile detects stale
exclusion rows.

The sidecar's `network` fact comes from CodeQL, not `extract.mjs`, on
x86_64-linux only (`kimchi-codeql-network.md`). `extract/rules.nix` passes it
through as `results.network`, with no hand rows.

The extractor has hand-written parts of its own, each guarded only as far as
stated. Kimchi's structured harness additions remain a hand list in
`extract.mjs`. For `fermentV2`, the helper guard accepts a broad object and the
downstream parser validates its leaves. Two censuses discover keys beyond it:
every harness key config.ts parses, and every constant key passed to
config/settings.ts's `readConfigSetting`, `readConfigSettingAsync`,
`writeConfigSetting` and `writeConfigSettingAsync` anywhere in `src/`, is
matched against pi `Settings` and the additions. The read helpers' second
argument supplies the accepted type through the TypeScript predicate, including
named guards and typed array items. Incompatible predicates for one key stop
extraction with both source locations and types. A guard whose JSON kind is
disjoint from a retained pi or parser-derived shape also stops extraction; a
broad object guard can retain a parser's deeper shape. An unresolved guard for a
retained key emits a diagnostic with its read site. Writes and fallbacks supply
no accepted type. A key with no resolved read guard is emitted untyped
(`type = null`, user scope, optional), and the harness surface fails it as
`needs-human` until its row supplies a `type`, or `ignored = "<reason>"` when
Nix should not expose it. A row's `type` is a bare JSON type with no `enum`,
`items` or `properties`, so a structured addition belongs in the `extract.mjs`
hand list instead. The option generator reads only reconciled entries, so an
ignored read never becomes an option. An untyped read becomes an untyped JSON
option, which both `report.untyped` and the drift check fail until its row
supplies a `type`. As in config, a string key the classifier calls secret is
never accepted without a recorded row carrying `excluded`. Other direct readers
of the harness file are outside that census. For example,
`src/extensions/telemetry/config-snapshot.ts` reads harness settings for launch
telemetry, so a key upstream adds there meets the closed submodule as an unknown
option with no drift signal. The `modelEffortDefaults` read in
`src/config.ts:1245` remains visible in the sidecar. Its annotation leaves the
saved thinking level for each model to Kimchi's ACP writer
(`src/modes/acp/server.ts:1457`). The config.json census is separate from the
harness one. It counts a read of one named key into a local
(`readConfigObject(path)?.webFetch`), counts `readJson` like `readConfigObject`,
and binds a read in a branch of a conditional; a read used as the conditional's
condition is refused. It skips the legacy consent mirror at
`pr-cost-reporting/state.json`, matched when the last two arguments of its
`join(...)` call are `"pr-cost-reporting"` and `"state.json"`, because that file
is runtime state and any other `state.json` stays unattributable. The
config.json shapes of `gitTokens`, `webFetch`, `review` and the `surveys` record
have no declared input type, so they are written by hand and pinned to their
readers' runtime guards (`readGitToken`,
`readWebFetchAllowPrivateNetworksSetting`, `parseReviewConfig`,
`readSurveyConfig`): every scalar leaf must be `typeof`-guarded as its type, and
every guarded path must be in the shape. `review` is pinned only in part:
`readConfigExtras` hands `parsed.review` to `parseReviewConfig`, whose own
guards pin `review` and `review.lenses` as objects, but each lens entry's `name`
and `focus` are guarded one call further, in `parseCustomReviewLensConfigEntry`
and `validateLensText` (`src/extensions/review-panel/custom-lenses.ts`), which
the extractor does not follow. The entry shape follows those guard lines from
source rather than a pin, and `validateRuntimeDescriptor` does not descend into
a record's entries, so a release that retypes a lens field stops nowhere until
that second call is followed. That check also runs the generator over a fixture
sidecar with a key added, a key removed and an enum widened, and requires the
option surface to move with it.

Kimchi 1.72.0 removed the `teleport.compactHint.enabled` setting that earlier
releases wrote by hand the same way. Its reader `readTeleportCompactHintEnabled`
is absent from the release and `teleport` occurs zero times in `src/config.ts`
(raw v1.72.0 tarball), so no descriptor is derived and no option reaches the
closed submodule. The `teleport` extension and its `extensions.teleport`
resource are unrelated and stay. A hand shape whose reader the release drops
stops the extraction rather than exposing an option the binary ignores; that is
how this removal surfaced.

The sidecar also drives two rejections and one lookup. Devenv rejects
`native.settings` keys whose `project` flag is false, because Kimchi merges only
its project-honored keys from `.kimchi/config.json`. Both backends reject an
environment variable the sidecar marks not `consumerOverridable`, because
Kimchi's entry point overwrites it before anything reads it. That flag is
derived, not annotated: the extractor walks `src/entry.ts`'s top-level
statements in order and marks a variable fixed when a statement assigns it on
every path and no earlier statement reads it, counting what a callee handed
`process.env` reads from it. The process object is `process` when the checker
resolves it to the global (no extraction program has Node's types, so that
global is whatever the program declares, or nothing), `process` on `globalThis`,
or a default or namespace import of `node:process` or `process` under any local
name; the `env` of any other local binding named `process` fails.
`const { env } = process` makes `env` an alias of the environment outside
entry.ts and fails inside it. Only a write spelled `process.env` in entry.ts
makes a variable fixed; a write through any other recognized spelling fails. A
read in a form the extractor does not recognize, such as `process["env"]` or a
named import from `node:process`, stays invisible to the order check: a name
read that way before a counted write is still marked fixed, even when another,
recognized read is what discovered the name. Function bodies are not walked:
1.17 moved the async startup into `async function main()`, called as
`void main()`, so a declared function's reads count from the start, and a direct
`process.env` assignment or `delete` inside any function fails the extraction.
`PI_CODING_AGENT_DIR` is assigned too, but read and preserved first, so it stays
settable. The analysis also fails instead of guessing when a module entry.ts
statically imports reads the same name, or when an assignment follows entry.ts's
first `await`, `import()` or reference (resolved by the type checker, not by
name) to a declared function that can suspend. Every variable the factory sets
itself (`KIMCHI_API_KEY`, `KIMCHI_ENABLE_RESOURCES`, `KIMCHI_REGION`,
`KIMCHI_TELEMETRY_ENABLED`) goes through `environmentName`, which fails
evaluation if the pinned Kimchi no longer reads it or starts overwriting it.

The extractor emits every resolved environment name with `type = "string"`. A
secret name needs a recorded row stating what it controls; ordinary names may
carry optional `controls` prose. Supplied controls must be non-blank. Grouped
`environmentIgnored` names expand into `ignored = "<reason>"` rows inside
`rules.nix`, preserving facts while omitting them from the consumer view. Kimchi
1.72.0 stops reading ten names whose rows the regenerate reported as stale and
this release deletes: the ferment subsystem's `KIMCHI_ACTIVE_FERMENT`,
`KIMCHI_AUTO_GIT_INIT`, `KIMCHI_FERMENTS_DIR`,
`KIMCHI_FERMENT_DISABLE_PARALLEL`, `KIMCHI_FERMENT_LOCK_DIR` and
`KIMCHI_FERMENT_LOCK_MAX_AGE_MS`, none of which occurs in `src/`; and the
bundled-library switches `JEST_WORKER_ID`, `UNDICI_NO_WASM_SIMD` and
`__MINIMATCH_TESTING_PLATFORM__`, plus `WINDIR`. Reconcile rejects stale hand
rows or uses, missing required types or secret delivery fields, invalid or
fact-shadowing rows, and duplicate environment rows or groups. Collision rows
retain their prose and carry a field naming the collision so `bad-row` explains
it. Rows fill absent or null facts unless `replace` names a field. Ignored rows
skip required-field checks. Only strings and string-to-string maps enter the
shared classifier.

Regeneration writes the sidecar only; hand annotations are maintained
separately. Reconciliation failures remain data until `kimchi-extracted` checks
them after sidecar drift. New typed config keys become options and ordinary
environment names are accepted without empty rows. Removed names disappear; a
hand row or real consumer that still uses one makes the update fail. Pi's own
names follow Kimchi's `piConfig.name` (`KIMCHI_CODING_AGENT_SESSION_DIR`, not
pi's `PI_` default). The extractor uses the TypeScript compiler's checker for
declared keys and types and syntax tree queries for environment access sites,
while config queries cross-check compiler types against top-level, nested, and
array-element runtime validation guards. Guards inside a helper called by
`readConfigExtras` count when its argument resolves to a property path rooted at
`parsed`. The path may include nested properties, literal bracket keys, or
`const` aliases declared before use. For example,
`normalizeTuiTimezone(tc.timezone)` checks `tui.timezone` when
`const tc = parsed.tui`. The TypeScript checker identifies `parsed` and its
aliases by symbol, not name. A `delete raw.key` on a parsed object removes a key
and is not counted as a read of it. Added lines from pi patch files are
synthesized as source files and bound in isolated TypeScript programs before
alias resolution; using the main program's checker on those foreign nodes can
crash inside the compiler. A declaration is never taken by bare name when a
reference can pick it: config.ts's functions and interfaces resolve in
config.ts's own scope, pi's `Settings` comes from `settings-manager.d.ts`'s
exports, and each Settings member carries its recursively resolved type inline.
The Kimchi harness schemas still looked up by name must match exactly one
declaration among the modules reachable from `src/entry.ts`, so
`kimchi-extracted-harness-guard` introduces a second live `FermentV2Settings`
declaration and checks that extraction reports the ambiguity. Same-named
constants back a constant only where the checker finds no initializer, and only
when they all agree. Four additional hash-pinned pi declaration packages,
including TypeBox, use the versions Kimchi's `pnpm-lock.yaml` resolves for pi,
rather than the floors of pi's caret ranges. The update job reads those versions
from the lockfile. These packages resolve the settings type's external imports
through each package's declared `types` entrypoint; unresolved named leaves fail
extraction. Pi 1.3 reexports `Settings` from `settings-schema.d.ts`; the same
checker follows that alias and inherited `Omit<Static<...>>` properties,
retaining their optionality through the existing type renderer. Deep union
descriptors carry each alternative, so numeric settings with literal sentinels
produce native union types; an unresolved alternative still fails type coverage.
Default accessors that return a property such as
`SETTINGS_DEFAULTS.defaultProjectTrust` are accepted only when its checker type
is one string literal. Harness project scope recognizes reads through both
`getGlobalSettings()` and the merged `getSettings()` accessor. The inherited
`$schema` field is JSON Schema metadata (`settings-schema.js`'s JSON Schema
reference), with no settings accessor read; the ignored annotation added for pi
1.3 keeps the raw field with unknown project scope and removes it before native
options are generated. Other unread settings still stop extraction. The same
updater also pins the direct `pi-mcp-adapter` dependency for the CodeQL
database, including its root TypeScript exports and upstream patch. The
extractor (handed the lockfile as JSON through `yq`) fails when a supplied
package differs from it. The extractor also checks that the hash-pinned source
URL names the same release tag recorded in provenance; Kimchi's source
`package.json` intentionally retains the `0.0.0` development placeholder. It no
longer extracts the CLI: the wrapper passes no flags, so that surface had no
reader.

## User and project paths (the load-bearing fact)

`ai.kimchi.configDir` controls the Home Manager output root (default
`.config/kimchi`). It does not control devenv project paths. The backend split
is:

| pool             | Home Manager user path                            | devenv project path                    |
| ---------------- | ------------------------------------------------- | -------------------------------------- |
| context          | `<configDir>/harness/AGENTS.md`                   | root `AGENTS.md`                       |
| rules            | `<configDir>/harness/AGENTS.md`                   | shared root `AGENTS.md`                |
| MCP servers      | `<configDir>/harness/mcp.json`                    | `.kimchi/mcp.json`                     |
| skills           | `<configDir>/harness/skills/<name>`               | `.kimchi/skills/<name>`                |
| Kimchi settings  | `<configDir>/config.json`                         | `.kimchi/config.json`                  |
| harness settings | `<configDir>/harness/settings.json`               | `.config/kimchi/harness/settings.json` |
| permissions      | `.config/kimchi/harness/permissions.json` (fixed) | `.kimchi/permissions.json`             |
| agents           | `<configDir>/harness/agents/<name>.md`            | `.kimchi/agents/<name>.md`             |
| hooks            | none (explicit exclusion)                         | `.kimchi/hooks.json`                   |
| project trust    | `<configDir>/harness/trust.json`                  | none (rejected: user scope)            |

Project Kimchi settings, MCP servers, harness settings, permissions, agents, and
hooks are exact-cwd readers. The devenv wrapper rejects launches below the
devenv root instead of silently missing them. It does not `cd` to the root
instead, because that would also change the working directory Kimchi's tools
see. Context and skills walk ancestors, so a devenv that declares none of the
exact-cwd files leaves the launch directory unrestricted. Locked by
`module-kimchi-devenv-exact-cwd-guard`, which checks both arms.

The project harness directory is deliberately fixed. pi derives
`CONFIG_DIR_NAME` from Kimchi's packaged
`piConfig.configDir = ".config/kimchi/harness"`; its project settings watcher
resolves `<cwd>/<CONFIG_DIR_NAME>/settings.json`. This namespace does not follow
`ai.kimchi.configDir`.

Kimchi settings are ordinary **nested** JSON (`telemetry`, `llmEndpoint`,
`skillPaths`, `preferences`). The user harness contains runtime settings, MCP,
context, and skills.

Home Manager shares user `config.json` and harness `settings.json` with Kimchi.
Nix owns its declared JSON leaves and preserves every other leaf. These staged
`rw` entries use the files engine: new documents are 0600, existing modes lose
group/other access, and writes are atomic per file. Concurrent activation of the
same root is unsupported. This lets `/login`, `/model`, and changelog state
persist without releasing Nix's declared policy.

The other JSON files remain read-only copies. Kimchi's writers either rename a
temporary over the path (MCP edits and `writeConfigSetting`) or write in place
(the trust and permissions stores). Those files stage `method = "ro"`; shared
documents stage `"rw"`. The engine owns both kinds in one state. The old
directory and JSON ledgers are declared unconditionally in `legacyLedgers`,
imported once and removed, including while Kimchi is disabled:

| directory                        | Home Manager                                            | devenv                                               |
| -------------------------------- | ------------------------------------------------------- | ---------------------------------------------------- |
| `<configDir>`                    | shared `config.json`                                    | none                                                 |
| `<configDir>/harness`            | shared `settings.json`; copied `mcp.json`, `trust.json` | none                                                 |
| `.config/kimchi/harness` (fixed) | copied `permissions.json`                               | copied `settings.json`                               |
| `.kimchi`                        | none                                                    | copied `config.json`, `mcp.json`, `permissions.json` |

Home Manager always owns its declared leaves in the two shared documents and
every immutable user-global copy. devenv claims a project copy only when
something is declared. Locked by `module-kimchi-hm-owns-user-files`,
`module-kimchi-mcp-copies`, `module-kimchi-devenv-project-paths`, and
`ai-module-kimchi-settings`.

The shared document makes launch-seed defaults unnecessary. `hmHarnessDefaults`
does not declare `hideThinkingBlock`, `lastChangelogVersion`, `quietStartup`,
`retry`, or `shellProfileApiKeyMigrationDismissed`; Kimchi owns and persists
them. It keeps the actual Nix policy: the Auto model pair,
`defaultProjectTrust = "never"`, disabled install telemetry, and the
`kimchi-minimal` theme.

`hmSettingsDefaults` keeps only `telemetry.enabled = false` and the
`DEFAULT_SKILL_PATHS` integration list. Kimchi owns migration, onboarding, tips,
survey, login, and device state. `region` has no default: Home Manager
evaluation fails until the region is declared. Home Manager supplies both
settings through their leaves in the global `config.json` only.
`keep-telemetry-opt-out.patch` drops the setup wizard's unconditional
`telemetry.enabled = true` write, so that `false` survives a wizard run,
including the one Kimchi starts by itself after a 401 on a file-stored key.
Devenv emits `KIMCHI_REGION` or `KIMCHI_TELEMETRY_ENABLED` when its
corresponding setting is declared, because it never writes `$HOME` and Kimchi
ignores those leaves in a project `config.json`.

Harness `resources` toggles follow the same shape. Kimchi reads them only from
`$KIMCHI_CODING_AGENT_DIR/settings.json` or the user harness `settings.json`
(`src/resources/store.ts:11-15`). Org locks take precedence, followed by a
settings override, `KIMCHI_ENABLE_RESOURCES`, an org default, and the resource's
own default (`store.ts:78-100`). The variable lists IDs to enable. Home Manager
writes `resources` into the user file unchanged. Devenv appends the true-valued
ids, sorted and comma-joined, to `KIMCHI_ENABLE_RESOURCES` with makeWrapper's
`--suffix VAR , VAL`, keeps `resources` out of the project harness
`settings.json`, and fails evaluation on a false value. It also rejects an id
that is not `<kind>.<name>`, with the kinds read from the sidecar's `resources`
type (`src/resources/types.ts` `RESOURCE_KINDS`), or that contains a comma or
whitespace: Kimchi splits the variable on commas and trims each entry, so such a
key would enable a different id than the one declared. The variable is an
additive comma list (`store.ts:109-118`), so the wrapper must not `--set` it: a
caller's value, or an `ai.kimchi.environmentVariables` entry (which is `--set`
first), is kept and the declared ids are appended to it. The wrapper check runs
the launcher against a stub for an unset, empty and non-empty caller value
rather than grepping its text. Locked by
`module-kimchi-devenv-env-shadowed-resources` and
`module-kimchi-wrapper-builds`.

`ai.kimchi.gitTokens.<host>` takes a redact reference or null (omitted), using
`lib.redact.file`, `lib.redact.command` or `lib.redact.concat`. Literal strings
and the retired `{ file | helper }` records are refused. Kimchi reads git tokens
only from the user `config.json` and has no environment input for them
(`src/extensions/teleport/provisioning/git-token.ts`), so this branch cannot use
the ordinary value declaration: its staged `content.run` renderer exports each
token with `redact.assign` and merges it into the declaration with `jq` at
activation. This branch retains whole-file `ro` ownership and mode 0400. The
store holds only references, literal concat parts and the renderer. The engine
apply phase follows the `secrets` point on both backends, including HM's
`sops-nix`; consumers register other providers once in
`ai.activationOrder.secretNodes`. Switching an existing `rw` document to this
whole-file owner refuses while native keys remain, per the engine contract.
`native.settings` has no `gitTokens` option, which would write the secret into
the store. Devenv rejects the option by name. The API key needs no leaf: Kimchi
prefers `KIMCHI_API_KEY` over the file everywhere it reads the key
(`loadConfig`, the telemetry and mismatch paths in `src/config.ts`), and the
launcher exports it from `ai.kimchi.apiKey`. With it set, an in-app login or
logout changes nothing the next launch reads. Locked by
`module-kimchi-git-tokens` and `ai-module-kimchi-settings`.

Devenv's project copy is 0400 because Kimchi warns when a group or other user
can read `config.json` (`src/config.ts:601-613,761-764`). Its `skillPaths`
default stays unset so the project inherits the user list.

`ai.kimchi.permissions` mirrors Kimchi's `.strict()` zod schema key for key
(`src/extensions/permissions/config.ts:11-19`) with no freeform tail, because
one unknown key invalidates the whole file. The user file is hard-coded to
`~/.config/kimchi/harness/permissions.json` (`config.ts:35`), so its HM path
ignores `configDir`. `/permissions … save` writes in place and fails on either
copy.

The scalars do not inherit per key. Kimchi fills `defaultMode` and
`classifierTimeoutMs` with its defaults for any project file that exists, and
the project value wins (`config.ts:56-60,98-101`); only `classifierMaxTotalMs`
falls through to the user file. So any devenv permissions declaration resets a
user's `defaultMode` inside that project, which the option description states.
Removing the last key removes the project copy, so a `{}` never outlives the
declaration.

Home Manager can select the model that generates session titles. When migrating
from releases before Kimchi 1.40.0, replace
`ai.kimchi.native.harnessSettings.modelRoles.sessionNamer = "kimchi-dev/title-model";`
with:

```nix
ai.kimchi.native.harnessSettings.sessionNameModel = "title-model";
```

Use the bare model ID served by your Kimchi gateway. Kimchi reads
`sessionNameModel` from the user harness `settings.json` and sends the trimmed
value to the gateway. An unset or blank value uses the upstream default,
`deepseek-v4-flash-0731`. Devenv rejects the setting at project scope. The Home
Manager rendering check is `module-kimchi-session-name-model`.

`remote-feature-toggles.patch` adds `extensions.pr-watch`,
`extensions.remote-run` and `extensions.teleport` to Kimchi's resource registry.
Remote run and teleport default to true, so the package retains upstream
behavior until a consumer disables one. Home Manager can disable them
declaratively, for example:

```nix
ai.kimchi.native.harnessSettings.resources."extensions.teleport" = false;
```

PR watch defaults to false, unlike upstream. Its `pr_watch` tool is
model-callable and starts with `autoFix` true, so one call lets the model edit,
commit and push to a PR; after one accepted offer it also watches later
sessions' PRs. Enable it with
`ai.kimchi.native.harnessSettings.resources."extensions.pr-watch" = true;`,
which works on both backends: Home Manager writes it to the harness
settings.json and devenv passes it in `KIMCHI_ENABLE_RESOURCES`. Off, the
extension does not load, its session policy refuses, and the ACP server neither
advertises `prMonitoring` nor accepts or lists `/pr-watch`. The `/help` entry
remains and does nothing. `--help` still lists `--pr-watch`, but no extension
registers the flag. Outside ACP mode pi rejects it with
`Unknown option: --pr-watch` and exits with status 1. Under `--mode acp` the
flag is accepted and ignored, because nothing that reads it is loaded.
`kimchi-pr-watch-resource` runs the real resource registry and session policy
against the release and patched trees and checks the cli.ts and ACP wiring as
source.

The remote-run resource gates its extension plus every caller of
`isRemoteRunEnabled()`: ferment and permissions therefore omit their "run in
cloud" choices too. Resuming a persisted `remote_run:state` entry bypasses that
function, and the early `--ssh-proxy` argv path bypasses normal extension
startup and the teleport resource.

Context, extensions and skills use `method = "symlink"`; agents use `"ro"`.
Normalized context and rules render into one staged AGENTS.md entry on Home
Manager. Devenv contributes the same keyed units to the single root `AGENTS.md`
owner shared with Codex and Kiro, through the record's `sharedAgentsMd`;
identical rule keys and bytes deduplicate there. In either backend, the
generated body is a whole-content default at layer 1, so a consumer can replace
it through `ai.kimchi.files.<path>.content` or suppress it with
`enable = false`. When root and Kimchi-specific context are both configured,
their bodies concatenate root-first. Home Manager honors
`ai.kimchi.context.filename`; devenv always writes `AGENTS.md`.

Project config, MCP, skills, and harness settings remain inert until project
trust is established. The decision lives in the user's harness `trust.json`:
declared by `ai.kimchi.projectTrust` under Home Manager, saved by Kimchi's trust
prompt without it. Headless and ACP sessions honor that decision or the
user-global `defaultProjectTrust`. `--approve` is a run-scoped override for CLI
and TUI only: ACP resolves trust again for each session without it
(`src/modes/acp/server.ts:4700-4713`), so an unattended ACP client needs the
persisted decision or `defaultProjectTrust`. Root `AGENTS.md` is the upstream
exception: Kimchi's context loader walks ancestors directly without consulting
the project-scope gate.

The launcher, on both backends, runs `kimchi-project-trust-notice` at every
launch, so Home Manager-only users get it in any repository. It checks the
launch directory, because Kimchi reads trust-gated project files from its exact
working directory, and it warns when a readable file sits under `.kimchi/` or
`.config/kimchi/harness/` there. From `$HOME` that harness path is user scope
and is skipped when it is the user harness itself. When `configDir` moves the
harness, it is the fixed directory of Kimchi's user `permissions.json`: still
scanned, but that one file is ignored. It reads the user harness under `$HOME`:
Home Manager passes its `configDir` harness, devenv the runtime default
`.config/kimchi/harness`. It checks the nearest boolean trust entry at or above
the real launch directory, and uses user `settings.json`'s `defaultProjectTrust`
only without a persisted decision. `always` allows; `ask`/`never` deny
unattended sessions. Explicit denial wins over `always`, null entries inherit,
and project settings cannot grant trust. Missing/unreadable trust files stay
silent; without a decision, missing/unreadable settings also stay silent. Empty
or unreadable namespaces and root AGENTS.md alone do not warn. The shared
`lib/ai/launcher-preflight.nix` isolates it as it does Codex's preflight:
bounded to one second, no stdin, stdout discarded, failure ignored.
`module-kimchi-project-trust-notice` runs its fixtures through each backend's
launcher, covering both project namespaces with positive controls.

`ai.kimchi.projectTrust` (absolute path → bool) is the persisted decision,
declared. Pi v1.3.0 keeps it in `<agentDir>/trust.json`, which Kimchi pins to
its harness directory. Pi reads keys verbatim and checks `realpath(cwd)` and
then its parents (`dist/core/trust-manager.js:18-34,87-92`). So one entry covers
every project beneath it, `false` denies a subtree, and a key reached through a
symlink never matches. Home Manager stages the file as a read-only `ro` copy,
declared `{}` when nothing is set. The copy declares `content.run` rather than
`value`: `lib/project-trust.py` canonicalizes each key with `os.path.realpath`
when the writer runs, since evaluation cannot see the filesystem, and fails the
writer when two keys resolve to one directory with different answers. pi writes
the file in place under proper-lockfile's `trust.json.lock`
(`dist/core/trust-manager.js:103-105,114,189-201`), so remembering an answer at
the trust prompt fails on the copy, and the MCP trust prompt's "Trust" fails
closed for that session. The session-only answers ("Trust (this session only)",
"Do not trust (this session only)") write nothing and still work
(`dist/core/trust-manager.js:57-59,66-68`). `/trust` cannot persist a choice
under Home Manager and may exit after the failed write. A devenv project on a
Home Manager machine must have its project root or a parent declared trusted in
`ai.kimchi.projectTrust` before Kimchi reads the project's settings, skills, MCP
servers or harness settings. Check parent entries before adding a duplicate.
Devenv rejects the option with an assertion: pi reads trust only from the user
store, so that a project cannot trust itself, and devenv writes only inside the
project; without Home Manager the file is Kimchi's own. Locked by
`module-kimchi-project-trust` and `ai-module-kimchi-settings`, which executes
the renderer and engine against a symlinked fixture.

The devenv module rejects every `native.harnessSettings` key whose sidecar
`project` flag is false, the list `userScopeHarnessKeys` in `lib/extracted.nix`.
The extractor derives the flag: a pi key honors the project file only if pi
reads it through SettingsManager's merged `this.settings`, so keys read only
through `this.globalSettings` or `getGlobalSettings()` (`defaultProjectTrust`,
`httpProxy` in pi 1.3.0) are user scope, and a key it sees read neither way
stops the extraction. Every Kimchi addition is user scope, because Kimchi reads
them itself from `~/.config/kimchi/harness/settings.json`, never through pi's
merged manager. The one exception is `resources`, which devenv passes as
`KIMCHI_ENABLE_RESOURCES` (enable-only, above). It likewise rejects every
`native.settings` key whose sidecar `project` flag is false, except `region` and
`telemetry.enabled`, which it passes through the launcher environment instead.
Set the rest with Home Manager; without it, the user files are Kimchi's own.

## Agents: read-only copies

Kimchi loads installed package agents, then `<agentDir>/agents/*.md`, then a
trusted project's `.kimchi/agents/*.md`. It identifies agents by filename
(`src/extensions/agents/personas/custom-agents.ts:34-48,81-93`). In `/agents`,
Edit, Disable and Enable can write those files in place, and Create and Eject
add new ones (`src/extensions/agents/index.ts:3213-3343,3538-3539`). Each agent
stages `method = "ro"`, forwarded at `mkDefault`, and takes the engine's
read-only mode: one real file per agent in a real directory. Ungated
`migrationConfig` declares its directory ledger in `ai.kimchi.legacyLedgers`,
retaining HM's hash of `configDir` and devenv's hash of `.kimchi/agents`, so an
owner disabled at first upgrade still drains old copies. An in-place edit of a
declared agent fails; a file renamed over one is backed up and replaced at the
next activation; a file Kimchi created is an unowned sibling and is never
touched. To turn a declared agent off, set it to null. Locked by
`module-kimchi-agents` and `ai-module-kimchi-agents`, which executes the engine
on evaluated plans for both backends and default and custom directories.

`/agents` Edit, Disable and Enable cannot change a declared read-only agent;
Kimchi surfaces the failed in-place write. Create and Eject can still add an
unowned sibling, but those files are outside the Nix declaration.

The MCP adapter's scaffold, preset and install commands write their own project
`.mcp.json` or user `~/.config/mcp/mcp.json`, not the Kimchi-owned `mcp.json`.
Those destinations need their own owner if they are to be managed from Nix.
`kimchi install` writes `packages` into harness `settings.json`; under Home
Manager that write does not persist when `packages` is declared from Nix
(including via `extensions`). Declare those packages in
`native.harnessSettings.packages` instead.

A normalized record renders as `description:` frontmatter plus the instructions
body, with no `name:`. Its Claude/Copilot `tools` list is dropped (Kimchi
matches its lowercase builtins exactly, `agent-types.ts:12`, so translating it
would fail silently), which widens the agent to every tool; the shared delivery
warning names native Markdown under `ai.kimchi.agents` as the remedy. Root
`ai.agents` takes only normalized records, so Claude Markdown no longer reaches
Kimchi from the root. Markdown under `ai.kimchi.agents` or `ai.kimchi.agentsDir`
is Kimchi's own and lands verbatim. A path-like entry, a store-path string such
as a flake input's `"${src}/a.md"` included, is copied from that source by
`lib.ai.agent.fileContent`, which tests `isPathLike`; `builtins.isPath` alone
would write the path itself as the agent's text. Locked by
`module-kimchi-agent-tools-warns` and, for the string form on both backends,
`module-kimchi-agents`.

## Hooks: project `hooks.json` only

The CLI registers Bash, Claude Code, plugin package and Kimchi hook adapters
(`src/cli.ts:1018,1047,1052-1053`). The Kimchi hook adapter serves `ai.hooks`:
it reads `.kimchi/hooks.json` and `hooks.local.json` in the Claude shape,
timeouts in seconds, from a trusted project only, and never writes them
(`src/extensions/kimchi-hooks/definition.ts:31-36`). So devenv writes the shared
groups followed by `ai.kimchi.hooks` (typed over Kimchi's own 20 events) into
`.kimchi/hooks.json`, rendered by `lib/ai/hooks.nix`'s `render`, the same one
Claude's settings use. It takes the default facts and lands as a symlink.
PermissionRequest is not a Kimchi event and the reader skips unknown events
silently, so the factory leaves it out. Home Manager has no lifecycle sink it
can own. A configured pi package's `hooks/hooks.json` would make Home Manager
own the `packages` leaf in harness `settings.json` for every `ai.hooks` user,
rather than only consumers who opt into package ownership. The opt-in Claude
Code hook adapter (`extensions.claude-code-hook-adapter`,
`defaultEnabled: false`, `src/resources/definitions.ts:138-145`) reads
`~/.claude/settings.json`
(`src/extensions/claude-code-hook-adapter/definition.ts:25-28`), which Claude's
own delivery already writes. The policy row is `absent` with that reason.
`lib/hook-events.nix` supplies the native event list to both the factory and
portable-event diagnostics, which subtract it from the portable list. Non-empty
shared hook requests warn for unsupported events or backends, naming the option,
Kimchi and the reason. Non-empty `ai.kimchi.hooks` requests warn on Home Manager
too. Locked by `module-kimchi-hooks`.

The bash-hook directory (`harness/hooks/bash`, `.kimchi/hooks/bash`) is
deliberately not a sink: those scripts filter or rewrite the bash tool only, a
different contract from lifecycle events. If a user enables Kimchi's opt-in
Claude Code hook adapter, a shared hook that also reaches
`.claude/settings.json` fires twice.

## Normalized pool capability boundary

The app record's `surfaceSupport` consumes `agents`, `context`,
`environmentVariables`, `hooks`, `mcpServers`, `rules`, `settings`, `shell`, and
`skills`. Kimchi has no native path-scoped rule loader, so rules use the same
flat AGENTS.md handling as Codex. The shared `resolveOverride` result for
`ai.shell` / `ai.kimchi.shell` lowers to `native.harnessSettings.shellPath` at
default priority, so an explicit native value wins. Both backends use the staged
harness settings entry; devenv retains project trust and exact-cwd requirements.

Kimchi's replacement bash tool omits Pi's `shellPath` option upstream. The
package's `command-shell.patch` passes `getSettingsManager()?.getShellPath()`
into that tool at session start, after the existing trust-sync extension. Short
and background commands then use the same configured local operations. Patch
context drift fails the build with zero fuzz; `kimchi-command-shell` executes
the patched registration and both branches with offline collaborators. No new
environment variable is introduced.

`settings` is the uniform closed normalized namespace; its current field lowers
to `defaultThinkingLevel` in the mutable harness settings document.

The four keyed pools Kimchi consumes (`environmentVariables`, `mcpServers`,
`rules`, and `skills`) follow the shared atomic replacement rule. A
Kimchi-specific same-key value replaces the root entry wholesale; null
suppresses nullable entries before Kimchi's wrapper or file emitters run, while
`rules` uses `enable = false`.

## Gotcha: config.json is NESTED, not flat

Do **not** run `config.json` settings through `aiCommon.flattenDotKeysUntil` —
that helper is Kiro-specific (Kiro's `cli.json` wants flat dot keys like
`chat.enableTangentMode`). Kimchi's `config.json` is nested JSON; flattening
turns `settings.telemetry.enabled` into a literal `"telemetry.enabled"` string
key Kimchi cannot read. Locked by `module-kimchi-config-json-nested`.

## Gotcha: apiKey requires a redact reference

`ai.kimchi.apiKey` is nullable `redact.types.redacted`, as is each
`gitTokens.<host>` entry. Both are secrets, so cleartext strings are refused;
`maybeRedacted` would allow them into the store. Null leaves the API key
unmanaged or omits a token host. For example:

```nix
ai.kimchi.apiKey = lib.redact.file "/run/secrets/kimchi-key";
ai.kimchi.gitTokens."github.com" = lib.redact.command "${pkgs.myToken}/bin/token";
```

`redact.assign` exports the key as `KIMCHI_API_KEY` through `wrapProgram --run`
at launch; token references resolve in the activation renderer. Missing,
unreadable, empty or NUL-bearing files and failed commands abort with the option
name, never the value or command output. Commands are executable absolute paths;
concat combines literal parts and references. Secret files must be absolute
paths outside the Nix store with no string context. The store holds references
and literal concat parts, never resolved values.

## Gotcha: wrapProgram separator

Join `wrapProgram` flags with a single space — `lib.concatStringsSep " "`,
matching `mkKiro` / `mkCopilot`. A `" \<newline>  "` separator inside a regular
Nix string collapses the backslash, so with two or more env vars the second
`--set` runs as its own command → `exit 127`. The package is wrapped in **both**
backends (the wrapper owns the env vars and the credential export), so HM and
devenv stay at parity by construction. Locked by `module-kimchi-wrapper-builds`.

## Orientation-only steering

Kimchi takes a flat, always-injected user `harness/AGENTS.md` or project-root
`AGENTS.md` (orientation tier, like Codex). It has no native path-scoped loader
(no Claude `rules/` or Kiro `steering/` equivalent), so `fileMatch` rules become
scope prose or compact reference indexes in that one file. `auto` and `manual`
also use reference-backed index entries.

## Shared prep

`mkPrep` (top-level `let`) builds the wrapped launcher from the builder's
`launcherEnvironment`, the project trust notice, the credential export and, on
devenv, Kimchi's typed global-only variables plus the exact-cwd guard. It always
wraps, because the notice runs on both backends. The one `installPackage`
callback calls it; the delivery function computes its own filtered settings and
context entry, because it never installs the package. The wrapper stays a local
`symlinkJoin` rather than `lib.ai.mkLauncher`, because its `--suffix` must
follow `--set` and mkLauncher places raw flags first. It shares mkLauncher's
preflight argument, `lib/ai/launcher-preflight.nix`.

## Source packaging

`pkgs.ai.kimchiExtensions.kimchi-workflows` is an independently pinned,
source-built external pi extension. The shared `ai.kimchi.extensions` option
accepts a free-form map of derivations, empty by default. For example:

```nix
ai.kimchi.extensions.workflows = pkgs.ai.kimchiExtensions.kimchi-workflows;
```

Each key stages a directory link through `ai.kimchi._generatedFiles` and the
files layers: `<configDir>/harness/packages/<key>` on Home Manager and
`<project>/.config/kimchi/harness/packages/<key>` on devenv. The link retains
the package closure's string context. This keeps packages outside PI's
`extensions/`, `skills/`, `prompts/`, `themes/` and `.agents/skills/`
auto-discovery roots, so configured-package loading is the only route. Sorted
relative names populate `native.harnessSettings.packages` and merge with
consumer package entries. Pi reads each package's `pi.extensions` manifest.
Removing a key withdraws its link and package entry. Devenv requires approval
and launch from the project root. Kimchi discovers the package in its Plugins
tab; the user-scope resource toggle disables its extensions, including project
packages. The source move renames `plugins.package.extensions-<key>` toggles to
`plugins.package.packages-<key>`; consumers must migrate declared or saved
toggle keys. Existing links at the old path retire through Home Manager
generation cleanup or devenv's `files.json` cleanup, including when the map
becomes empty. See the source citations and smoke contract in
[external workflows](kimchi-workflows.md).

Named local packages share their npm identity across harness directories. Pi
keeps the project entry over the user entry in the final extension set; trust
bootstrap may first initialize the shadowed user copy, so both workflows copies
must carry the process-wide output-tool handoff patch. Unnamed/unreadable
packages keep path identity; explicit autoload deltas keep their user base. The
dependency-owned patch and offline regression contract are described in
[external workflows](kimchi-workflows.md).

Kimchi's source patch removes the workflows static import, managed factory
entry, and resource definition. Its locked package may still be fetched, but
workflows is unreachable from the executable module graph and no built-in
resource can load a second copy. `externalized-extensions.nix` is the single
parameterized list for these exact substitutions and the cheap source check. The
resource definition is metadata for the resource menu, not an external-loader
requirement; keeping it would advertise a toggle without a factory. See
[external workflows](kimchi-workflows.md) for the pinned source evidence,
runtime payload and CI contracts.

The opt-in `kimchi-docs` skill links the patched installed package as
`workflows`, with directions to README, docs, examples and src. Both module
backends use the repository package roots, so a host without an overlay and the
module harness's stub executable receive the same pin.

The package builds upstream's Bun executable and its Go proxy helper from the
same pinned release. That source is pinned once, as `extraction.kimchiSource` in
`sources.json`. Source patches are applied once to `patchedSource`, shared by
the build and `extract.mjs` for settings declarations. CodeQL, `scan.mjs` and
surface judgments retain the release tree and its hash pins. The extractor
checks dependency identities against the release's `pnpm-lock.yaml`; the patched
tree keeps the same package versions. `pnpmDeps` and `proxyHelper.goModules`
have independent hashes pinned beside it. `mkUpdateScript` records the version
alone (`platforms = {}`); its `extraExtract` first refreshes the
extraction-source pins, then `mkGoUpdateExtract` derives the new Go floor before
rebuilding the helper vendor hash and runs the shared pnpm hash fixer. The
standalone dependency fixers also participate in input-bump repairs. The source
checkout reports version `0.0.0`, so upstream's `set-version.js` runs before
compiling and staging the resources.

The build rewrites pi 1.6.0's shared `getToolPath()` choke point after pnpm
materializes `node_modules` and before Bun compiles the module graph. `fd` and
`rg` then resolve directly to the package inputs, ahead of pi's managed-bin,
`PATH`, offline, and download branches. The build keeps Kimchi's typecheck:
`CI=1` does not meet the script's `CI === "true"` plus `KIMCHI_SKIP_TYPECHECK=1`
skip condition.

`disable-self-update.patch` makes every update gate unconditional. The launch
auto-update path returns before probing, and `isUpdateCheckDisabled()` always
disables the shared manual workflow used by the startup nag, `/update`, and
`kimchi update`. Self-updates are managed by Nix rather than a launcher option.
`kimchi update` reaches `applyUpdate` only through that workflow's `hasUpdate`,
so it reports no update available. `/update` stops before its menu, so it offers
no toggle and no "enable auto-update" tip, and the tip rotation drops the
auto-update tip. Every gate is a one-line condition: the patch leaves import
blocks and user-facing text alone. So `--help` still lists
`KIMCHI_NO_UPDATE_CHECK`, now inert, and `/update` prints upstream's notice that
names that variable. The CodeQL environment extractor still reads the release
source and records upstream's `KIMCHI_NO_UPDATE_CHECK` environment variable.

`session-name-model.patch` resolves the title model once with Kimchi's
`readConfigSetting`. The request body, usage capture and work attribution use
that same ID. The extractor derives the user-only string option from the patched
reader's type predicate. The package runs `session-name.test.ts` to check the
override and the upstream fallback.

Upstream's `bin/` and `share/kimchi/` layout remains intact. Generic ELF
rewriting and stripping are disabled to preserve Bun's compiled module graph.
The install check requires the exact release version, a runnable helper, and the
theme, export, and bundled-skill assets. Linux and Darwin builds run in CI. The
source-build switch itself does not alter discovery or configuration behavior.

## Documentation snapshot

`pkgs.docs.kimchi-docs` uses the shared `webDocsLib.mkSnapshot` builder. The
recipe configures the published root index, allowed path tree, robots
exclusions, required substantive index and dated attribution. The shared crawler
follows same-site Markdown index links, normalizes fetched files and hashes
content before adding attribution. An unchanged complete snapshot leaves inline
pins and the capture date untouched. Attribution-only edits update the output
hash while retaining the capture date. The installed tree retains `llms.txt`,
`docs/` and `ATTRIBUTION`; its recursive hash is pinned independently of the CLI
release. Both Linux and Darwin build the same bytes, without evaluation-time
network or IFD. `checks.web-docs-fixtures` reconstructs the current complete
tree offline and verifies both upstream content identity and the final recursive
hash.

## Immutable skill discovery

The Nix patch returns individual bundled skill directories directly to Pi's
resource inventory. Pi supports those paths and resolves supporting files
relative to SKILL.md, so no temporary copy or exit cleanup is needed. Upstream's
copy preserved the store's 0555 directory modes, causing EACCES during recursive
cleanup. Filtering still omits bundled names supplied by stronger roots and now
recognizes symlinked skill directories, including broken-link tolerance.

Upstream's `requires-resource` gating also routed the skill-root list through a
cached temp copy whenever a resource toggle hid a bundled skill. The patch
instead returns each visible bundled skill directory as its own root; a fully
visible bundled dir is still one root. Pi's `loadSkillsFromDir` loads a
directory holding SKILL.md as that one skill, and discovery treats such a root
the same way. The upstream requires-resource tests that asserted the copy now
assert the in-place paths; the build runs them and the disables-skills tests.

Cross-harness duplicate discovery uses the same identity rule. Codex owns a
project `.agents/skills` Layout A directory link while Kimchi uses Layout B leaf
links. The shared recursive delivery walker points those leaves beneath the same
interpolated store root, so Pi's realpath deduplication sees one skill. Separate
leaf string contexts preserve devenv's per-file direnv inputs without changing
the link targets.
