# Semble integrations

> **Last verified:** 2026-10-29 — indexing discovers files before chunking; the
> parent resolves mapped languages for spawned workers; the SDK uses the scoped
> MCP overlay; CLI and MCP indexing default to four spawned workers; PR CI
> regenerates Semble's extracted surface after CLI or MCP dependency pin
> changes.
>
> Full lineage: `git show 3dc3057b:packages/semble/docs/semble.md`.

> **Settled — do not relitigate.** Semble left the external package input in
> 2026-10. #2220's `ciAttr` prefix broke check-path regeneration, and the D12
> rule requires first-party builds; upstream byte identity is no longer a useful
> contract. Do not restore the external input.

Semble provides local semantic and lexical code search through a CLI and an MCP
server. This repository builds it from source with its own nixpkgs and adds
matching Home Manager and devenv convenience modules for Claude, Codex, and
Kiro. The MCP entry point uses `pkgs.ai.generic.mcp`, an independently tracked
Python SDK overlay; nixpkgs' own Python SDK stays available to other consumers.

The published package always carries both patches; with the default config,
search behaves like upstream, but an index written by a non-Nix `semble` in the
same cache is rebuilt once.

## Umbrella configuration

```nix
{
  imports = [inputs.nix-agentic-tools.homeManagerModules.default];
  nixpkgs.overlays = [inputs.nix-agentic-tools.overlays.default];

  ai.programs.semble.enable = true;

  # Runtime selection configures integrations but does not enable a CLI.
  ai.claude.enable = true;
  ai.codex.enable = true;
  ai.kiro.cli.enable = true;
}
```

The same `ai.programs.semble` option tree is available through
`devenvModules.nix-agentic-tools`.

## Per-feature and per-runtime configuration

```nix
ai = {
  programs.semble = {
    enable = true;
    grammars = with pkgs.tree-sitter-grammars; [
      tree-sitter-awk
      tree-sitter-jq
    ];
    package = pkgs.ai.semble;
    # First match wins: list narrower patterns first.
    pathMappings = [
      {
        language = "bash";
        content = "code";
        patterns = [".envrc" "checks/hooks/pre-edit"];
      }
      {
        language = "json";
        content = "docs";
        patterns = ["docs/*.json"];
      }
      {
        language = "json";
        content = "config";
        patterns = ["*.json" "flake.lock" "devenv.lock"];
      }
      {
        language = "markdown";
        content = "docs";
        patterns = ["*.md.fixture"];
      }
    ];

    cli.instructions.enable = true;
    mcp.enable = true;
    subagent = {
      enable = true;
      interface = "mcp";
    };
  };

  # Program-level on/off replaces runtime lists.
  programs.semble.runtimes.claude.enable = false;
  programs.semble.runtimes.codex.subagent.enable = true;
  programs.semble.runtimes.kiro.mcp.enable = false;
};
```

Every runtime override leaf is nullable: null inherits the corresponding
`ai.programs.semble` value, while a non-null runtime value wins. After that B4
resolution, MCP selection applies specificity in this order: an explicit runtime
feature value, an explicit runtime program value, the portable feature value,
then the portable program value. CLI instructions and the subagent are portable
boolean opt-ins instead: a runtime program `false` retracts them, a runtime
feature value can differ, and runtime program `true` does not turn them on
implicitly. This makes `ai.programs.semble.runtimes.<runtime>.enable = false`
the replacement for removing a runtime from the former selector even when a
portable feature is explicitly enabled; an explicit runtime feature value can
still make just that feature differ. There is no `runtimes` selector. Program
options exist only for Semble's declared capability set: Claude, Codex, and
Kiro.

The content values are `code`, `docs`, `config`, and `all`. A scalar is accepted
as a one-element list and several categories may be combined. Empty lists,
duplicates, and `all` mixed with a specific category fail evaluation. The
module's MCP entry passes no arguments: the server takes its default content
from the package (`defaultContent`, below), and each tool call may pass one
scalar `content` that replaces it for that call.

There is no root-exposure option. It is derived: with `mcp.enable = false` and
an MCP-backed subagent (`subagent.enable = true`, `interface = "mcp"`), the
server exists only inside Kiro's `semble-search` agent and not in the root MCP
pool. Kiro's agent receives `tools = ["@semble"]`, `includeMcpJson = false`, and
its own `mcpServers.semble` entry whether the root server exists or not. Claude
and Codex cannot scope a server to one agent, so that combination fails
evaluation there; the integration does not emulate it by weakening the root
boundary.

`ai.programs.semble.grammars` extends Semble with nixpkgs Tree-sitter grammar
packages. Each package must expose its canonical `language` attribute and the
compiled library at `${grammar}/parser`, which is the shape produced by
`pkgs.tree-sitter.buildGrammar` and exported through
`pkgs.tree-sitter-grammars`. The package always includes the extra-grammar
patch, which tries the configured store-backed parsers after its bundled grammar
lookup. This keeps the upstream bundle intact and avoids its mutable extraction
cache.

`ai.programs.semble.pathMappings` assigns files with non-standard names to a
language and to one of Semble's `code`, `config`, or `docs` indexes. It is an
ordered list of `{ language; content; patterns; }` entries. Each `language` must
be one Semble knows: a grammar it bundles, an alias of one (such as `zsh`, `py`
or `terraform`), the language of a `grammars` package, or any other language in
its extension map (such as `caddy` or `nginx`), which Semble indexes with line
chunking. `language = null` indexes the matched files with line chunking and no
language at all, even when their suffix names a parsed language: the patched
`detect_language` returns the mapping's `None`, and upstream's `chunk_source`
skips the parser lookup for `None` and goes straight to `chunk_lines` (about 750
characters per chunk), so nothing is logged. Anything else fails evaluation,
checked against the declared language facts, which is what turns a misspelt
language name into an error instead of a silent line-chunked mapping. That file
describes the pinned Semble; a consumer who overrides `package` with another
version is validated against the pinned one. Extra grammars must not reuse a
bundled name or alias, since Semble would never load them. The same language may
appear in several entries, so one language can split across content categories
by path.

A pattern without `/` matches a basename at any depth; a pattern containing `/`
matches the path relative to the indexed repository root. Path matching uses
`fnmatch` semantics, where `*` can span `/`; use an exact relative path when
directory depth matters. Entries, and the patterns within an entry, are tried in
list order and the first match wins, so the consumer controls precedence. A
pattern may appear only once across the whole list. A runtime override replaces
the whole list. A match overrides both suffix-based language detection and
content categorization. Mappings participate in file discovery, parser
selection, and cache validation, so mapped files are indexed and changes to them
invalidate the relevant index normally.

The extracted extension map is used for validation and documentation only. It is
not merged in as default mappings: that would re-declare every built-in suffix
and drift from upstream's own detection.

Index creation discovers and stats files with an `os.scandir` walk before
chunking them. The customization patch passes content selection through
`_stat_files` into the walker and resolves each stale file's language against
the indexed repository root in the parent. Chunking jobs carry that resolved
language, including `None`, into `_chunk_file`. The CLI and MCP server default
to 4 spawned workers for at least 200 stale files; `SEMBLE_INDEX_WORKERS=0`
keeps chunking serial. Display paths do not affect root-relative mappings. The
`semble-worker-mappings` check compares serial and spawned indexing of mapped
files, including null languages and content selection. The
`module-semble-extra-grammars-load` check runs the configured launcher and
exercises grammar loading, mapped discovery, and cache fingerprints;
`module-semble-null-language-runtime` indexes null-mapped files against a
fixture model and searches them. Static Python modules read the JSON named by
`SEMBLE_NIX_CONFIG` once, failing if the file is missing. Python computes a
SHA-256 fingerprint over its grammar and mapping config, writes it into index
metadata, and rejects caches created by a different config. The HM and devenv
modules additionally clear their owned cache root when the underlying Semble
package changes.

Shebang-based inference is deliberately out of scope. Extensionless scripts must
be listed through `pathMappings`; the integration does not read file contents to
guess their language.

Active runtimes whose settings render the same store JSON share one installed
launcher and cache. When those settings render several configs, the module
installs one collision-free aggregate: its ordinary `semble` command targets a
stable canonical variant, while runtime-generated guidance uses
`semble-<runtime>` and each MCP entry points directly at its own variant.
Distinct variants use config-keyed cache subdirectories, so incompatible
customization fingerprints never alternate in one index. Variants selecting the
same base package share its Semble build. Config filenames include package
identity, so explicit per-runtime package overrides remain distinct even with
equal settings. Named MCP entries plus the Claude, Codex and Kiro normalized
subagents use a whole-entry `mkDefault`, so an ordinary consumer value replaces
the generated record atomically and `null` suppresses it for that runtime. The
CLI rule instead defaults each content field: a consumer's higher-priority
`text` overrides the packaged `source`, which remains visible on the resolved
rule. Set `ai.<runtime>.rules.semble.enable = false` to retract it at the
normalized pool, or disable
`ai.programs.semble.runtimes.<runtime>.cli.instructions` at its package gate.
Kiro takes the same portable record on `ai.kiro.agents.semble-search`, plus its
native fields (capability-tag `tools`, and for the MCP interface
`includeMcpJson` and the agent-scoped server) on
`ai.kiro.native.agents.semble-search`, one `mkDefault` per field. Consumers
replace those native fields there. A Kiro `null` on
`ai.kiro.agents.semble-search` removes the subagent and its native fields
together. Claude writes the guidance as the always-on rule file
`.claude/rules/semble.md`, and Codex inlines it in AGENTS.md. Kiro receives the
same named rule: Home Manager writes it to `.kiro/steering/semble.md`, while
devenv, where Kiro shares the repository AGENTS.md, inlines it there beside
Codex's identical copy. The rule key `semble` is public API, so a repository
that also keys an architecture rule by it should rename its own (this
repository's is `semble-integration`). `ai.programs.semble.install = false`
skips the launchers and the cache guard and nothing else, so the rules, and any
committed file that carries them, do not depend on whether the package is
installed. It is portable-only: installation is one decision per backend.

Home Manager fixes the global cache at `${config.xdg.cacheHome}/semble`, even on
Darwin where Semble's platform default would otherwise be `~/Library/Caches`.
The devenv integration uses `${config.devenv.state}/semble-cache`. Both bake
`SEMBLE_CACHE_LOCATION` into every entry point of a launcher wrapper, so
`semble`, `semble-mcp`, and their invalidation guards cannot disagree, and the
value never enters the surrounding user or project shell. Consumer override of
the variable through `env` is deliberately gone: devenv/Nix is the only config
path.

Semble is a Python application, and the module installs a launcher set: a `bin/`
of `makeWrapper` launchers and nothing else, no `lib/` and no `nix-support/`. A
Python application propagates its whole closure and the interpreter
(`nix-support/propagated-build-inputs`), and Python's setup hook turns that into
PYTHONPATH in any shell that contains Python. Installing the base derivation in
a devenv shell put Semble's dependencies (numpy, tokenizers, huggingface-hub,
...) on the project's PYTHONPATH, ahead of its own virtualenv, even in
non-Python projects. Home Manager profiles run no setup hooks and never leaked.
The package recipe unsets PYTHONPATH in its own entry points because nixpkgs
appends application site-packages after the caller's PYTHONPATH. The first-party
package and launchers built on it therefore resist a caller's shadow `semble`
module; a consumer `package` keeps whatever PYTHONPATH handling its own recipe
has. `module-semble-launcher-python-isolation` checks both backends, including a
multi-variant install, and confirms the fake module shadows a direct Python
import. `lib.ai.mcpServers.mkSemble` points at whatever package it is given and
does not add these launchers.

Both backends record the underlying Semble package store path in its assigned
cache directory. A single active config keeps the established cache root;
multiple configs use stable config-keyed directories below `variants/`. The
shared module declares `ai.semble.activation.semble-cache-guard` after
`materialized`, lowered to `ai-semble-cache-guard` on Home Manager and
`ai:semble-cache-guard` on devenv. Home Manager activation checks the
user-global cache family; devenv shell entry checks only that project's
relocated cache family. A missing or changed package stamp clears the indexes in
that variant directory before recording the new identity. Grammar and mapping
changes leave the package stamp unchanged and invalidate indexes through their
runtime fingerprint. Savings data and the separate upstream bundled-grammar
extraction cache are left alone.

The devenv relocation is unconditional: a project-local index is the point, and
nothing about it is Codex-specific. Until 2026-08-10 it read otherwise, because
the environment write lived inside the Codex cache hook and so was gated on
Codex being selected — Semble for Claude alone got the XDG default, while the
same project with Codex on got the project-local one. Codex had simply inherited
the write path by sitting next to it.

The writable-root grant IS still conditional, on a selected feature targeting
Codex with `sandbox_mode` set to `workspace-write`. That gate is about Codex's
sandbox rather than about where Semble keeps its index. The module does not
choose a sandbox mode.

## Embedding models

`models` routes searches across embedding models by content. Each entry names a
model directory (a package, never a Hugging Face id) and the content set it
serves, with an optional description shown to agents:

```nix
let
  files = ["config.json" "model.safetensors" "modules.json" "tokenizer.json"];
  # passthru.files lets evaluation check the layout (see below).
  hf = args:
    inputs.nix-agentic-tools.lib.packaging.fetchHuggingFaceModel ({
        inherit pkgs files;
        passthru = {inherit files;};
      }
      // args);
in {
  ai.programs.semble = {
    enable = true;
    models = [
      {
        model = hf {
          repoId = "minishlab/potion-code-16M-v2";
          rev = "e9d2a44ca6a05ac6685f3b23709ea57eb7352d5b";
          hash = "sha256-EPzwepPyhcrNmU6lrmx2F5iCSbeSoKg5qZbErEEYHvw=";
          license = pkgs.lib.licenses.mit;
        };
        content = "code";
      }
      {
        model = hf {
          repoId = "minishlab/potion-base-32M";
          rev = "1e5a03f8eeb2c98b928fbbd846f22f816360919f";
          hash = "sha256-d9bGAm1XdYCwF63uODq5eD5Ow7utLaoxaxCYtVrqMTU=";
          license = pkgs.lib.licenses.mit;
        };
        content = "docs";
        description = "Prose: READMEs, design notes, architecture docs.";
      }
    ];
    # The defaults, shown for reference.
    defaultContent = ["code"];
    defaultModel = null;
  };
}
```

A search's content set is its `--content` (or an MCP call's `content`), which
replaces `defaultContent` wholesale, or else `defaultContent`. It uses the
enabled entry whose content set equals that set exactly, and otherwise
`defaultModel` (null is Semble's built-in model). `all` counts as
`code config docs`. Different content sets use different indexes, and so a
different cache, by design.

- Enabled entries must have distinct content sets, so `["all"]` and
  `["code" "config" "docs"]` collide.
- Evaluation warns when `models` has entries but none matches `defaultContent`:
  a plain `semble search` then uses `defaultModel`.
- The CLI prints a one-line stderr warning on every call that falls back to
  `defaultModel`, but only while `models` has entries. A setup without models
  stays silent.
- An MCP call's `content` is one category or `all` (upstream's
  `ContentSelection`), and a call without it searches `defaultContent`. So over
  MCP a model is reachable only when its set is a single category, `all`, or
  `defaultContent`. Evaluation warns for any other enabled entry while MCP or an
  MCP-backed subagent is selected; only the CLI can select it.
- A runtime override replaces the whole `models` list.
- When a model package lists `passthru.files`, evaluation checks them against
  model2vec's three folder layouts. `lib.packaging.fetchHuggingFaceModel`
  forwards `passthru` unchanged, so pass `passthru = { inherit files; }` as the
  example does; without it the check does not run.

### Mechanism

The recipe always applies `patches/extra-grammars.patch` followed by
`patches/models.patch` and installs static modules from `runtime/`:

- `customization.config` renders store JSON with `defaultContent`,
  `defaultModel`, `grammars`, `models`, and `pathMappings`. The package's
  wrapper supplies the empty default config with
  `--set-default SEMBLE_NIX_CONFIG`; configured launchers use `--set` for both
  `semble` and `semble-mcp`. Grammar symbols and parser paths are rendered by
  Nix, and parser/model store references remain in the JSON's closure.
  `semble_models.py` exposes `DEFAULT_CONTENT`, `DEFAULT_MODEL`, and `MODELS`
  from this JSON (enabled entries only, content expanded and sorted).
  `utils.route_model(content)` looks up the exact set.
- `cli.py`: `--content` defaults to None and resolves to `DEFAULT_CONTENT`.
  `search` and `find-related` route the resolved set, print the fallback
  warning, and set `SEMBLE_MODEL_NAME` in-process when the route names a model.
  `semble-mcp` uses `DEFAULT_CONTENT` as its default content.
- `mcp.py` routes per call. The index cache key is (repo, content set, model).
  Models load lazily, once each, as shared tasks; `serve` preloads the model for
  the default content as upstream preloads its one model.
- `cache.py`'s `find_index_from_cache_folder` appends `@` and 16 hex characters
  of `sha256(model name)` to the index directory when the index's own model is
  not Semble's default: `<cache>/<repo-hash>/index-<scope>@<modelhash>`. It
  takes the model from the index (or the lookup), never from the process
  environment, because one MCP process serves several models. The default model
  keeps upstream's exact path, and `semble clear index` still reaches every
  model's index, so the cache guard needs no change.

Changing grammars, mappings or model routing rebuilds only the JSON and a small
launcher. The package advertises `passthru.sembleConfigSchema = 1`; a nondefault
config with an unpatched consumer `package` fails evaluation because that
package would silently ignore `SEMBLE_NIX_CONFIG`. Default configs can still use
a consumer package without that schema.

### Routing guidance

While `models` has enabled entries, the CLI rule and both CLI subagent prompts
open with one routing block: which content a plain `semble search` uses, then
one line per enabled entry with its `--content` and description, then the
fallback rule and a reminder to pass `find-related` the same `--content`. A
changed `defaultContent` without models renders only the first line. The
subagent description lists what the configured models cover, so delegation can
match prose questions too. The MCP subagent's description spells each entry as
an MCP call would (`content: "docs"`, or "a call without `content`") and leaves
out entries MCP cannot reach. A vanilla setup emits no block and keeps the
packaged rule source.

`ai.programs.semble.finalPackage` is the read-only package built from the
portable config, with the module's cache location baked in. It is declared
outside the program factory, so it has no runtime override.

## CLI rule and subagent content

`cli.instructions.enable` installs one named `semble` rule containing committed
CLI guidance, without the non-Nix `uvx` fallback. It defaults false even when
the program is enabled. The named subagent also defaults false and selects one
of two committed prompts: `interface = "cli"` uses shell/read tools and the CLI
prompt; `interface = "mcp"` uses the MCP prompt and restricts Claude/Kiro to
Semble's two tool names (Codex omits its unsupported tool allowlist natively).
Keeping separate files prevents a global CLI rule and an MCP-only agent from
carrying mixed access instructions.

Both derivatives adopt Semble 0.6.0's searches across repositories: several
positional paths for CLI calls, or a scalar/list `repo` for MCP calls. Labeled
result paths resolve through the returned `repos` map for reading, but remain
labeled for related searches with the same repositories and content selection. A
source URL identifies a repository, not a local checkout.

The local prompts and agent descriptions deliberately omit upstream's blanket
preference over read/search tools and its bans on repeated searches. Results are
candidates requiring source verification; similarity does not prove an
exhaustive caller list. MCP-only subagents return locations and verification
needs to the caller when they cannot read source themselves. The upstream
snapshot remains verbatim for provenance.

## Upstream template review gate

The `templates`, `instructions` and `mcpTools` facts in
`packages/semble/extracted/` record the four pinned agent templates, the two
bodies upstream renders into them, the installer block, and a JSON-RPC
`tools/list` response through the package's single `passthru.extracted`
derivation. Each agent template is frontmatter plus a `{body}` slot that
upstream fills with `body_cli.md` or `body_mcp.md`, so the templates and both
bodies retain human-reviewed hash pins. The extractor installs into an empty
home without the MCP server, so the installer block is the CLI guidance. Its
prose is no longer a reviewed hash dependency: a mechanical provenance assertion
instead requires its embedded `semble[mcp]==<version>` fallback to match the
packaged version. The exact MCP surface is reviewed separately, and every tool
and argument named by the committed MCP prompt must remain present. Module
evaluation reads only committed files and does not introduce IFD.

## Language knowledge facts

`packages/semble/extracted/` records what the pinned Semble knows about
languages. `facts.json` declares every key as static and required on
x86_64-linux; one raw is committed because both Python extractors return the
same answer given the artifact. `lib/extracted.nix` reads the aggregate through
`load`, `get` and `children`, without IFD. Two packages decide how a file is
treated:

- **semble** maps a file suffix to a language (`extensions`). A suffix outside
  that map is not indexed. `contentTypes` holds the language sets behind
  `--content code|docs|config`; `code` is upstream's remainder after docs,
  config and `dataLanguages`.
- **semble-grammars** decides which languages get tree-sitter parsing
  (`grammars.bundled`, after its `grammars.aliases`, so `zsh` parses as `bash`).
  Every other indexed language falls back to line chunking. `parsedLanguages`
  joins the two.

semble-grammars ships one wheel per platform, each with its own manifest, and
`available_languages()` reads that manifest. The extractor
(`extract/extract-languages.py`) imports the real modules under Semble's own
interpreter and fails unless the platform manifest equals the
platform-independent manifest semble-grammars bundles as
`grammars/sources.json`. So the committed file is the same on every system, and
the drift check (`semble-extracted`) catches a platform that drops a grammar. It
runs on Linux inside `nix flake check`, which skips Darwin, so CI's
aarch64-darwin package job builds it separately (shard 0, before the receipt
upload, so it gates the required `build` context). PR CI produces the committed
measurements on x86_64-linux. On 0.1.2 the linux-x86_64 and macos-arm64
manifests both list the same 77 grammars as that bundled manifest.

The single `semble-extracted` drift check uses the shared `mkOwnerCheck`
builder. A mismatch prints a sorted JSON diff naming the host's side of the
committed file and the command
`nix run .#checks.<host>.semble-extracted.passthru.regenerate` to restore and
format it. Darwin compares its fresh extraction against its projection of the
same unforked file. The check validates the facts reader while leaving
`passthru.extracted` buildable for regeneration. Template coverage remains a
separate review gate reading the combined facts.

Semble's grouped `--use-update-script` target tracks the CLI in `sources.json`
and model2vec, model2vec-rs, semble-grammars and vicinity in
`<dep>-sources.json`. Each vendored dependency selects the newest stable PyPI
release satisfying the pinned parent's non-extra `requires_dist`. The CLI runs
before its dependencies, and model2vec runs before model2vec-rs, so both sets of
bounds apply in the same sweep. The Rust bindings build from the PyPI source
distribution with its Python crate lock; the updater refreshes its Cargo vendor
hash when that pin changes. MCP dependency pins also change Semble's
`passthru.extracted` derivation because the SDK generates the `mcpTools`
schemas. Human-reviewed template hashes remain a separate approval gate.

## Direct configuration

The convenience module is optional. The exported helpers can be composed with
native runtime configuration, including Copilot:

```nix
let
  nat = inputs.nix-agentic-tools;
in {
  ai.codex = {
    mcpServers.semble = nat.lib.ai.mcpServers.mkSemble {inherit lib pkgs;} {
      content = ["code" "docs"];
    };
    agents.semble-search = nat.lib.ai.semble.mcp.semanticAgent;
    rules.semble = nat.lib.ai.semble.rule;
  };

  ai.kiro = {
    mcpServers.semble = nat.lib.ai.mcpServers.mkSemble {inherit lib pkgs;} {};
    native.agents.semble-search = nat.lib.ai.semble.mcp.kiroAgent;
    rules.semble = nat.lib.ai.semble.rule;
  };
}
```

For package-only composition,
`lib.ai.semble.customizePackage { inherit lib pkgs; } package { grammars; pathMappings; models; defaultContent; defaultModel; }`
returns a bin-only configured launcher; every field is optional and takes the
option's shape. Its `passthru.sembleConfig` points at the rendered JSON and
`passthru.unwrapped` at the shared Semble build.
`lib.ai.semble.forCli { command; routing = { models; defaultContent; }; }`
renders the CLI records with the routing block.

The package roles are `pkgs.ai.semble` and `pkgs.ai.mcpServers.semble-mcp`. They
share the first-party source-build derivation; the latter changes only the
evaluation-time `meta.mainProgram` used by `lib.getExe`.

Semble 0.9.0 replaces BM25 with the Shimmer sparse model. Search uses it
alongside the dense model selected for the content scope. Semble downloads
`minishlab/shimmer` into the Hugging Face cache on first use, including when
every dense model is configured locally. For offline use, seed the Hugging Face
cache or set `SEMBLE_SPARSE_MODEL_NAME` to a local Shimmer-compatible sparse
model directory.

The new index format is 3. Searches against a source path rebuild old cached
indexes automatically. Recreate explicitly saved version 2 indexes from their
original source before searching them.

Unless every search routes to a configured model, Semble downloads its built-in
embedding model into the user cache on first use. The Nix package does not
vendor the weights. The `semble-real-default-model` check fetches a pinned copy
of the int8 weights, seeds a Hugging Face cache, and verifies that Semble's
default loader can use them offline to produce normalized embeddings.
