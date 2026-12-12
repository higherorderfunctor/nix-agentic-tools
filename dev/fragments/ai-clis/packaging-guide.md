## AI CLI Packages

> **Last verified:** 2026-11-24 — Kiro CLI 3.6.0 embeds treatment-group rows
> alongside the rollout manifest. This repository owns the payload and Linux FHS
> env. Two native package shards per system exclude patched Kiro; its required
> validation legs use Ubuntu when kiro-scope finds no relevant changes. The
> committed devenv package lists contain no kiro-cli entry with either CI
> setting; local runtime opt-ins are separate.

### Overview

AI coding CLI recipes live at `packages/<owner>/packages/ai/<name>/package.nix`:

- **chatgpt-codex** — OpenAI Codex CLI, compiled from the GitHub source by
  overriding nixpkgs' `codex`, including its source-built voice host
- **claude-code** — Claude Code CLI, pre-built binary
- **copilot-cli** — GitHub Copilot CLI, pre-built SEA binary fetched from GitHub
  releases
- **kimchi** — Kimchi coding-agent CLI (Cast AI), built from release source with
  Bun and a Go proxy helper
- **kiro-cli** — Kiro CLI, pre-built binary fetched from AWS release channel
- **kiro-gateway** — Python proxy API for Kiro IDE and CLI, built from source
  with a Python runtime environment

Packages live under `pkgs.ai.*` and are flattened to top-level flake outputs
(`chatgpt-codex`, `claude-code`, `copilot-cli`, `kimchi`, `kiro-cli`,
`kiro-gateway`).

claude-code, copilot-cli, kimchi-docs and kiro-cli are unfree, so they are not
in `packages.<system>`: `nix flake check` forces every drvPath there, and this
flake never enables unfree for a consumer. Consumers get them from
`legacyPackages.<system>` (or the overlay, or the modules) with their own unfree
opt-in. Repository code reads them from `ciPackages.<system>`.

### Build Patterns

**Owned payload binary** (kiro-cli): builds its own `stdenv.mkDerivation`
payload from the per-platform release tarball pinned in `sources.json`, then on
Linux wraps it in this package's own `buildFHSEnv` (see "Owning the payload and
the Linux FHS env" below). Nothing is taken from nixpkgs' `kiro-cli`.

**Source override** (chatgpt-codex): `pkgs.codex.override` swaps in
`mkRustPlatform {inherit pkgs sources sourcesFile; pname = "chatgpt-codex"; sourceRoot = "codex-rs";}`,
selecting the sidecar's source-declared channel from the locked rust-overlay.
`overrideAttrs` pins `buildCommit`, `version`, `src` and `cargoHash` from
`sources.json`. nixpkgs' vendor derivation reads those final attributes and
disables bundled Opus so voice links against its `libopus`. The recipe retains
nixpkgs' `nix-package-layout.patch` and `nix-voice-runtime.patch`: daemon
validation and the voice loader accept the declared store-linked rg, bwrap and
GStreamer files. While the pin is ahead of nixpkgs, the layout patch's
`replaceVars` derivation takes
`packages/chatgpt-codex/patches/nix-package-layout.patch` as its `src`: the copy
rebases with the version bump, and nixpkgs still supplies the substituted paths.
It filters only `no-daemon_auto_start.patch`, since modules declare that setting
explicitly while the binary retains upstream's default.

- nixpkgs installs the complete package at `$out`: `codex-package.json`,
  `bin/codex`, `bin/codex-code-mode-host`, `codex-path/rg`, Linux
  `codex-resources/bwrap`, and `codex-resources/voice`. The CLI and voice host
  build from the same source with `CODEX_BUILD_COMMIT` and `STABLE_GIT_COMMIT`
  set to `buildCommit`. Voice is enabled on Darwin and GNU Linux, covering
  `aarch64-darwin` and `x86_64-linux`; its private runtime links nixpkgs'
  GStreamer libraries and plugins. Public executables follow the upstream
  package's CLI and code-mode host; Cargo's auxiliary `logs_client` SQLite
  viewer is excluded.
- `packages/chatgpt-codex/lib/packageLayout.nix` names `.` as the package root.
  The daemon selector pins `<package>/.` and releases only that literal shape.
  The layout check starts and stops the real daemon through nixpkgs' patched
  package validation; `chatgpt-codex-voice-runtime` reuses nixpkgs' framed
  handshake and GStreamer initialization test. See
  `packages/chatgpt-codex/docs/codex-daemon.md` for daemon policy.

**Standalone binary** (copilot-cli): there is no nixpkgs base to inherit, so it
is a fresh `stdenv.mkDerivation` over a per-platform release tarball selected
from `sources.json`, installing a single SEA binary (`copilot`). On Linux it
runs `autoPatchelfHook` to repoint the interpreter/rpath at the nix glibc.

**Bun source build** (kimchi): `fetchPnpmDeps` supplies the locked dependencies
to the same pnpm 10 used by the build. Upstream compiles the CLI with Bun and
stages `bin/kimchi` plus `share/kimchi/`; a separate `buildGoModule` compiles
`proxy-helper` from the same source. Preserve this layout and disable generic
ELF rewriting and stripping of the compiled Bun graph.

**Python application** (kiro-gateway): Built with `mkDerivation` using a
`python.withPackages` environment. The source is fetched via inline `rev` +
`hash` with `fetchFromGitHub`.

### Version Tracking

These packages pin versions in their recipe or release `sources.json` sidecar.
Each uses an update strategy managed by `config.update.targets` (see owner
`registry.nix`):

- `chatgpt-codex` — `sources.json` {buildCommit, cargoHash, librustyV8,
  rustToolchainChannel, srcHash, version} + `mkUpdateScript`; version via
  `ghLatestVersionCmd` with `tagPrefix = "rust-v"` (openai/codex cuts several
  tag series, so the prefix is load-bearing). The script resolves `buildCommit`
  from the `rust-v<version>` tag (dereferencing annotated tags), reads the `v8`
  crate version from `codex-rs/Cargo.lock` at that commit and prefetches the
  matching rusty_v8 archive and prebuilt binding per system into `librustyV8`,
  then runs `rustPlatform.passthru.rustUpdateExtract`. That script restores the
  source hash, extracts the Rust channel from `codex-rs/rust-toolchain.toml`
  into `rustToolchainChannel`, then restores the Cargo vendor hash. The recipe
  overrides nixpkgs' `librusty_v8` and `librusty_v8_src_binding` from
  `librustyV8`, falling back to them only while the key is absent. The pin is
  written even when nixpkgs' pin matches: nixpkgs bumps codex and its V8
  together, so following its pin would break our unchanged codex on the next
  nixpkgs input bump (the binding's symbol names change with the crate, failing
  rustc with E0425 in crate `v8`)
- `copilot-cli` — per-platform `sources.json` + `mkUpdateScript` fetches latest
  GitHub release and prefetches per-platform binaries
- `kimchi` — `sources.json` + `mkUpdateScript` records the latest GitHub release
  tag; the same update pins the matching release source (shared by the source
  build and the extractor), exact pi npm package, and pi declaration
  dependencies; its extractor uses nixpkgs' TypeScript compiler API. The update
  derives the Go floor before the proxy-helper vendor hash, and refreshes pnpm
  dependencies
- `kiro-cli` — per-platform `sources.json` + `mkUpdateScript` fetches latest
  version from AWS manifest endpoint
- `kiro-gateway` — inline `rev` + `hash`; `update-pkg.sh` tracks the main branch
  from the `git` URL in its `registry.nix` target; version via `mkVersion`

The `lib/packaging.nix` file provides `ghLatestVersionCmd`, `mkUpdateScript`,
and `mkVersion` helpers consumed by each owner recipe. `ghLatestVersionCmd`
reads the `releases/latest` redirect rather than the GitHub API, so it needs no
token and cannot be rate-limited; prefer it over a hand-rolled
`curl … api.github.com | jq -r .tag_name` version check.

### Kiro never reaches the public cache — TWO credentialed paths, not one

No Kiro binary is ever pushed to the public cache: `kiro-cli` is always a local
vendor download, and a patch is always a local patch of it.
`ciPackages.<system>.kiro-cli-rollout-canary` is an internal validation target,
built with `kiro-cli.withRolloutFeatures` for every feature whose extracted
vendor state needs a patch and whose measured patchability is true, matching
consumer package selection. `extract/rollout-coverage.nix` owns the shared
restriction predicate. Its recipe lives outside the discovered public package
tree and is exposed only in `ciPackages`. The parity check verifies it stays
absent from the overlay and public outputs. Consumer
`cli.features.<name>.enable` patches only features whose extracted vendor state
needs it; workflows are GA since 2.26.0 and select the stock package. Long
feature sets use a bounded derivation suffix with a feature count and digest;
short sets retain readable names. The extractor locates each manifest root and
parses its JSON, copying every entry field except the unused description.
Missing manifests and disagreeing copies fail extraction. State readers reject
unknown fields; internal treatment must also be 100% to preserve the stock
package. A rollout site starts with `"<name>": {`. The matcher skips the
treatment-group rows introduced in Kiro CLI 3.6.0 when the whole row contains
just a `treatment` field with a list of strings, which may be empty. The match
is layout-exact, so a compact or re-indented treatment row still counts as an
unmatched site and fails closed. `rolloutPatchability` records whether all
remaining sites match the shared entry regex and counts any unmatched sites. An
unpatchable feature is rejected at module evaluation with its name and the
extracted flag if it needs a patch. Counts remain per platform; modules read
only the aggregate flag. A patched canary contains modified proprietary bytes,
so it must never be republished.

**Excluding it from `ci.yml`'s native package shards is necessary and NOT
sufficient.** That was the whole mitigation from #665 (2026-08-01), and the
patched 2.17.0 binary was live in the public cache on 2026-08-12 anyway — eleven
days later, so `ci.yml` provably was not the source. That incident involved two
workflow paths holding `CACHIX_AUTH_TOKEN`, only one of which was covered. The
current token-bearing producers all need the filter:

| job                             | builds patched?                     | pushes?                  |
| ------------------------------- | ----------------------------------- | ------------------------ |
| `ci.yml` build-packages         | no — `ci-packages.py` exclusions    | token → **`pushFilter`** |
| `ci.yml` cachix-main-pins       | no — substitutes only               | write mode → audit       |
| `ci.yml` publish-hestia         | no — builds `ciHestia` only         | token → **`pushFilter`** |
| `ci.yml` test                   | no                                  | no token                 |
| `extracted-facts.yml` produce   | owner extraction closures           | token → **`pushFilter`** |
| `kiro-patched`                  | when scoped                         | no token                 |
| `update.yml` devenv             | no — committed Kiro opt-in disabled | token → **`skipPush`**   |
| `update.yml` inputs             | **yes — `verify_all_packages`**     | token → **`pushFilter`** |
| `update.yml` kiro-model-catalog | no — updater runs unwrapped Kiro    | token → **`skipPush`**   |

`ci-packages.py` removes its `EXCLUDED` names before partitioning the native
package set into two shards per system and emits a positive `--select`
expression for each shard. Keep the patched variant in that exclusion set; the
dedicated native jobs validate it without cache credentials when the Ubuntu
`kiro-scope` job outputs `needed=true`. Push and dispatch events always need
validation. Irrelevant PRs report both required matrix contexts on Ubuntu
without reserving a macOS runner. The unpatched `kiro-cli` stays in the shards:
they build it as a check, and the `pushFilter` is what keeps it out of the
cache.

`verify_all_packages` (`dev/scripts/update-common.sh`) builds
`.#ciPackages.<sys>`, Kiro's patched canary included, on every input bump; only
the CodeQL engines are left out of its `--select` (see the codeql fragment).
Building Kiro there is deliberate and stays: `postInstallCheck` runs
`kiro-cli --version`, so the build is a genuine runtime smoke test of the patch,
and the owned payload sets `doInstallCheck` so the phase really executes. The
fix is therefore at the PUSH, not the build — `pushFilter: kiro-cli|codeql` on
every `cachix-action` step that holds the token (`ci.yml` publish-hestia and
build-packages, and the `update.yml` update step). One spelling, copied
identically: Actions cannot share an action input across workflows, and
`test-ci-packages.py` fails if any credentialed step lacks it. The lanes whose
commands realize Kiro as a dependency rather than as a filtered root — `devenv`
and `kiro-model-catalog` — additionally set `skipPush`.

**The generalizable lesson: `cachix-action` with a token runs a watch-store
daemon that pushes every path realized in the job.** Reasoning about which
_command_ builds what tells you nothing about what gets published. Audit by job
credential, not by build invocation.

Supporting properties:

- **`pushFilter` EXCLUDES matching paths** — cachix-action's `action.yml` says
  "Regular expression to exclude derivations from being pushed". It reads like
  an allow-list and has already been misread as one in review; inverting it
  would publish ONLY kiro. It is also ignored outright if `pathsToPush` is set.
- **`pushFilter` drops ALL kiro, not just the patched variant.** Nothing is lost
  — the unpatched package is a vendor download anyone can fetch — and it covers
  the layers naming cannot reach (below). `ci.yml` used to publish the unpatched
  package on purpose; it no longer does.
- **It is not a guarantee on its own**: "paths may still be pushed if they are
  part of another path's closure". The committed devenv package lists contain no
  `kiro-cli` entry with or without `CI=1`; contributors opt into Kiro in ignored
  `devenv.local.nix`. The `devenv` and `kiro-model-catalog` lanes keep
  `skipPush`, pinned by `test-ci-packages.py`; the former's shell-entry check
  published a patched closure through the then-enabled shell on 2026-10-17
  (sweep `39032289943`), and the latter's updater executes the unwrapped CLI.
  The package shards and the other update lanes build the patched output only as
  its own `kiro-cli-…` root, and every layer inside it matches the regex — a
  property of the current graph that fails silently. The tripwire below is the
  actual guarantee.
- **Patched derivations are RENAMED so a leak is self-identifying.** Both
  variants used to be `kiro-cli-unwrapped-<version>`, differing only by store
  hash, which is exactly why one sat unnoticed in a cache listing. The patched
  build is now `kiro-cli-unwrapped-rollout-<features>-<version>`, gated inside
  `optionalAttrs (rolloutFeatures != [])` so the default derivation is
  untouched. The exported package is renamed `kiro-cli-<rolloutSuffix>` as well:
  on Linux through the `name` of the own `buildFHSEnv` (the rollout branch
  only), on Darwin through the `pname` of the payload's `overrideAttrs`. The
  default keeps `kiro-cli`.
- **The FHS env's intermediates name themselves.** `-bwrap`, `-fhsenv-rootfs`
  and `-init` come from `buildFHSEnv`, which names them from the env's
  `pname`/`name`, not from the payload's `pname`. Their store paths already
  differ per variant, because the rootfs and the init reference the selected
  payload. Nothing asserts how they are named, which is why the filter matches
  every kiro-named path rather than picking layers.

Both knobs are configuration, so the `kiro-patched` job's "Assert the patched
output is not published" step asserts the OUTCOME. It enumerates the patched
closure, selects the paths whose basename names kiro, and hands them to
`dev/scripts/assert-not-published.sh`, which the CodeQL tripwire in the `test`
job shares. That script refuses an empty path list, checks `nix-cache-info`
first as a positive control, and counts only a 404 as absent: every assertion is
"not fetchable", so a typo'd host or an empty list would satisfy all of them,
and a tripwire that can only pass is worse than none.

Getting that step right took wrong versions, and each failure mode is worth
keeping because none is specific to Kiro:

- **Assert on the WHOLE patched closure, FHS pieces included.** The step used to
  subtract the unpatched closure, because the FHS pieces of the earlier upstream
  wrapper (dispatcher, `-init` script, `-fhsenv-profile` tree) were
  byte-identical across variants and had been published before the filter
  reached `ci.yml`, so they did not read as leaks. The operator purged them
  (2026-10-10, every kiro path in the pinned closure answers 404), so the
  subtraction is gone and any kiro path that answers 200 fails the step.
- **An emptiness guard is not enough.** A large, well-formed, entirely useless
  list passes `[ -z ]` and makes the loop ask nothing. The step requires the
  patched closure listing to contain a kiro path, so a shape change is one loud
  line instead of a silent pass. Entries are compared by BASENAME
  (`${path##*/}`), since nix versions differ on whether a store path prints with
  its `/nix/store/` prefix.

Sources are filtered too, and gain explicit versioned names
(`kiro-cli-source-<version>-<system>.tar.gz`). The release basenames
(`kirocli-x86_64-linux.tar.gz`, `kirocli-universal-darwin.tar.gz`) carry no
version, so a several-hundred-MiB blob could not be attributed to a release.
Caching them bought nothing regardless: the version comes from the committed
sidecar, not IFD, so **eval never needs the source and nix fetches `src` only
when it must BUILD** — anyone with a cache hit never touches it, and anyone
without is building from source anyway.

KAS outputs are named `kiro-cli-kas[-patched]-<version>`, so the same upload
filter excludes them. They are unfree release data (agent metadata declares
`AWS-IPL`), not an independently sourced open-source package. The CLI's runtime
closure contains its one selected KAS, so the full-closure cache exclusion check
also covers that payload. Native package and KAS share the fetched source; KAS
extracts directly from it, avoiding a dependency cycle. See the Kiro launcher
fragment for archive validation, patch selection and runtime checks.

### Owning the payload and the Linux FHS env

kiro-cli no longer overrides nixpkgs' `kiro-cli-unwrapped`: since 3.0.0 the
release ships one `kiro-cli` binary in a `kirocli/` tarball on both platforms,
while that derivation's install phase still names the pre-3.0 files
(`kiro-cli-chat`, `kiro-cli-term`, a Darwin `.app` from a DMG).
`packages/kiro-cli/packages/ai/kiro-cli/package.nix` therefore owns the payload
with `stdenv.mkDerivation` (`sourceRoot = "kirocli"`, `versionCheckHook` with
`doInstallCheck = true`) and, on Linux, builds its own `pkgs.buildFHSEnv` around
it (targets: the payload, `stdenv.cc.cc.lib`, `wl-clipboard`; the runScript
execs the payload's `kiro-cli`), so `bin/` holds exactly one command. The
updater (`packages/kiro-cli/lib/release.nix`) reads Kiro's
`latest/manifest.json` once and picks each Nix system's entry by `targetTriple`
and `fileType`, since the musl tarballs share every other field with the glibc
ones. It writes the entry's URL to `sources.json`, which the package fetches, so
a renamed file is followed through the manifest. An entry that no longer matches
its selector, matches twice, or sits outside the manifest's version fails the
update naming the system, its selector and the manifest's downloads.

The earlier thin `overrideAttrs` shape degraded to a SILENT no-op — not an error
— when nixpkgs f13ff45a split `kiro-cli` into `kiro-cli-unwrapped` plus a public
FHS wrapper: the public derivation has no `src`, and its `buildCommand` never
reaches the unwrapped package's `fixupPhase`, so the pin AND the `postFixup`
both evaporated while the build stayed green. The public package-selection
contract is topology-stable: `unwrapped` always names the direct payload (a
valid no-op selection on darwin), and `useFhsSandbox = false` selects that
payload explicitly instead of changing the public package's default meaning.

Read the "When the attribute stops being the derivation" section of the
overlay-pattern fragment before adding another `overrideAttrs` package — it
carries the two commands that detect this class.

### Building and Updating

```bash
nix build .#chatgpt-codex       # Build OpenAI Codex CLI
nix build .#kimchi              # Build Kimchi CLI
nix build .#kiro-gateway        # Build Kiro Gateway
# Unfree packages are not in `packages`; build them from the internal set
nix build .#ciPackages.<system>.copilot-cli   # Build Copilot CLI
nix build .#ciPackages.<system>.kiro-cli      # Build Kiro CLI
gh workflow run update.yml      # Dispatch the CI update sweep over config.update.targets
```
