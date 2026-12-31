## claude-code Package and Plugin Delivery

> **Last verified:** 2026-12-30 — both native builders measure public settings
> offline; only the Linux builder measures model suggestions. The settings check
> guards hand declarations, overrides and generated types. Unknown settings and
> stale suppressions use the shared inspector on both backends.
>
> Full lineage:
> `git show 6d2fbeef:packages/claude-code/docs/claude-code-wrapper.md`.

Claude Code ships as a **pre-built compiled binary** (a Bun single-exec). The
base package (`packages/claude-code/packages/ai/claude-code/package.nix`)
installs it directly as `$out/bin/claude`.

Both backends default `ai.claude.native.settings.env.DISABLE_AUTOUPDATER = "1"`
with `lib.mkDefault` when `ai.claude.package != null`: Home Manager writes user
settings, devenv writes project `.claude/settings.json`. Claude Code 2.1.312
applies user settings `env` through `assignFromAboveTheRepository` into
`process.env`; project settings also apply this key before trust because it is
in the pre-trust safe set. Its updater reads `process.env.DISABLE_AUTOUPDATER`
(static inspection of the pinned binary). A Nix-installed binary therefore
always gets a settings document; with `ai.claude.package = null` the default is
omitted and, with nothing else declared, no document is written. Set
`ai.claude.native.settings.env.DISABLE_AUTOUPDATER = "0"` to re-enable updates.
With a proxy selected, also set
`ai.claude.native.settings.env.CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC = ""`,
since that variable independently disables updates.

### Proxy credential suppression at launch

The base package's `$out/bin/claude` is the pre-built binary itself. With no
launcher flags it is installed bare. A selection (`ai.settings.inference` or
`ai.claude.settings.inference`) that resolves to a `cliproxyapi` backend
installs the `claude-launcher` launcher on both backends to unset
`CLAUDE_CODE_API_KEY_FILE_DESCRIPTOR` before exec; the flag comes from that
backend's lowering, so another backend's selection leaves the package unchanged
unless its lowering asks for launcher flags. Claude Code 2.1.302 caches that
descriptor before settings env applies, so clearing it in settings alone still
sends the inherited key to the proxy. The endpoint and reference-reading
`apiKeyHelper` stay in settings; no key is baked into the launcher.

Selecting an intercepting network proxy also uses this launcher. It prepares
`NODE_EXTRA_CA_CERTS` from the published certificate and the native or ambient
extra CA file before exec, so Bun sees it at process startup. The generated
settings omit the managed extra CA value. With `package = null` there is no
launcher: the native setting remains and the module warns.

Claude Code 2.1.157 and later discovers a plugin as a personal plugin at
`<configDir>/skills/<name>` (yes, `skills/`, not `plugins/`), so nothing needs a
`--plugin-dir` argument. Home Manager's own Claude module wraps the binary for
older versions; `ai.*` does not use that module or port its plugin wrapper, so a
package override older than 2.1.157 loses personal plugins.

The two cannot run side by side. With `ai.claude.enable` on, Home Manager's
`programs.claude-code.enable` or devenv's `claude.code.enable` fails evaluation
with an assertion: both modules write Claude's files, and they cannot share
them. The lookup goes through `lib.attrByPath` with a `false` default, so a
configuration that never imported the upstream module still evaluates.

Two kinds of plugin land there, both Home Manager only (personal plugins are
user-scope):

- **The MCP personal plugin** at `~/.claude/skills/home-manager/`: a real
  directory of per-file links to `.claude-plugin/plugin.json` and `.mcp.json`,
  emitted only when MCP servers exist. The manifest name is `hm`, which is the
  MCP tool namespace (`mcp__plugin_hm_<server>__<tool>`), so the directory name
  can change without renaming any tool.
- **Consumer plugins** (`ai.claude.plugins`) via `mkPluginEntry` in
  `packages/claude-code/lib/plugin.nix`, each ONE directory link. Only
  whole-directory links work for these: recursive linking materializes a real
  directory of per-file symlinks, and Claude Code's `agents/` and `commands/`
  scanners accept only regular files, so every agent and command would be
  silently dropped. `mkPluginEntry` uses the shared `lib/link-directory.nix`
  builder (exported as `lib.ai.linkDirectory pkgs name source`) for top-level
  links and synthesizes `.claude-plugin/plugin.json` when the source has none.

### `<name>` is the attribute key

`ai.claude.plugins` is an attrset (`attrsOf (either package path)`), and the key
is used verbatim as `<name>` above and as a synthesized manifest's `name`. It is
deliberately not derived from the source: `baseNameOf` turns a bare flake-input
store path into an unstable `<hash>-source` that gets renamed by every unrelated
input bump. An assertion keeps the keys disjoint from skill names and from
`home-manager`.

### The base package

`packages/claude-code/packages/ai/claude-code/package.nix` builds a
`stdenv.mkDerivation` that fetches the platform-specific pre-built binary from
Anthropic's manifest and installs it as `$out/bin/claude`. Per-platform sources
are tracked in `packages/claude-code/sources.json`, managed by the package's
`updateScript`.

`passthru.extracted` is a `runCommand` — deliberately NOT `runCommandLocal`.
`runCommandLocal` sets `allowSubstitutes = false`, and since this derivation's
input is the host's pinned release binary, that would make every PR and every
local `nix flake check` realize the ~390 MB binary to produce a ~90 KB JSON.
Swapping it changes the drv hash once; do not swap it back.

`mkClaudeExtract` runs the installed binary once or twice in the build sandbox.
It checks network isolation before starting Claude. Each call has a fresh
working directory, home and XDG directories, a clean environment and a timeout.
Neither needs credentials or a user prompt.

- `--settings-schema` describes public inputs, including `manual` for
  `permissions.defaultMode`. The extractor preserves the order of the persisted
  effort ladder and checks that hooks still have a closed event list containing
  `PreToolUse`.
- A single stream-JSON `initialize` request returns model suggestions. Only
  distinct `resolvedModel` ids count. These are current offline defaults, not a
  list of every model a user can select. Any model string remains valid. The
  `models` fact is declared for `x86_64-linux` only: on Darwin this probe
  crashes inside the sandbox (Bun trap, exit 133), so Darwin builds skip it, the
  Darwin raw has no `models`, and Darwin hosts read the Linux value.

If a consumer needs an undocumented root, add its type and a one-line reason to
`packages/claude-code/extract/internal-settings.json`. This recognizes the name
for diagnostics without generating an option. Remove the row if the public
schema gains the key. Both native measurements must agree before the merged
facts can feed the modules.

### The `native.settings` option surface is GENERATED

`packages/claude-code/extract/settings-schema.mjs` projects public inputs to the
`settings.paths` fact. Public paths become `lib.mkOption` declarations by
`packages/claude-code/lib/generateSettingsOptions.nix`. The wiring lives in
`packages/claude-code/lib/nativeOptions.nix`, which is the ONLY place the
generated set and the hand-authored exceptions are merged.

Three things follow, and each of them is a trap if you assume the old shape:

- **The hand-authored list is now an EXCEPTION table, not the surface.** Six
  rows remain (`attribution`, `effortLevel`, `enableWorkflows`, `model`, `tui`,
  `workflowKeywordTriggerEnabled`), each for a reason the schema cannot express
  — a bool coercion, a soft enum, or prose carrying operational knowledge. Its
  key set is handed to the generator as `externalPaths`, so the generator emits
  nothing for those paths rather than being overwritten by a merge. Adding a
  typed option for a key upstream already declares is usually the WRONG move;
  the generator has it.
- **`packages/claude-code/checks/claude-settings-schema.nix` polices the
  tables.** A row aimed at a key upstream renamed, or a row present in both
  tables, fails `nix flake check` instead of quietly doing nothing.
- **A key the binary does not declare passes through with a warning.** The
  shared `lib/open-keys` inspector suggests nearby declared names on both
  backends. `ai.claude.allowUnrecognizedSettings` suppresses selected dotted
  paths, including wildcard map entries; redundant entries warn as stale.
  Inspection runs after null filtering, so unset typed defaults never warn.
  Opaque schema leaves remain open, while maps and lists inspect the declared
  shape below their arbitrary entry names or elements. Unknown-key warnings do
  not weaken separate credential or ownership refusals.

### Directories from untrusted project settings

Devenv's `ai.claude.untrustedProjectAdditionalDirectories` defaults to `[]`.
Non-empty lists add a runtime argv rewrite to the same managed launcher as
inference. It reads `.projects."<launch directory>".hasTrustDialogAccepted` from
`${CLAUDE_CONFIG_DIR:-$HOME/.claude}/.claude.json` and, unless true, silently
prepends `--add-dir` per directory. Leading `~/` expands to HOME. Unset HOME
leaves argv unchanged. Home Manager has no such option because its user settings
are independent of project trust. Delegate-routing uses it for Workflow scripts.
