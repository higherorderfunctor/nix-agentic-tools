## Overlay Grouping under `pkgs.ai`

> **Last verified:** 2026-12-30 — tsgolint patches the `typescript` submodule
> from its own `postPatch`; kiro-cli owns its payload derivation and its Linux
> FHS env; pnpm_12 fetches and configures its dependencies with upstream's
> prebuilt build pnpm, and its update script re-pins that pnpm from the new tag
> before repairing the dependency hash; a hand hash edit needs a reason.
>
> **Settled — do not relitigate.** Full lineage, including why pnpm 12 once left
> the shared builder:
> `git show 4705317b:dev/fragments/overlays/overlay-pattern.md`.
>
> - **Do not build the exported overlay on the consumer's `final` again.** #2197
>   (D11) tried it and D12 reverted it on 2026-10-03: a devenv consumer
>   (kimchi-kb, nixpkgs `34ca302a`) lost every cachix hit for the guards' rumdl,
>   and recipes that borrow nixpkgs recipe text, patches or fetchers (kiro-cli,
>   bruno, beads, the pnpm fetchers, Go `vendorHash`, git-branchless) can fail
>   outright on a foreign nixpkgs. `follows` is the supported way to rebuild on
>   your own nixpkgs.
> - **Do not forward the consumer's license config into this flake's nixpkgs.**
>   The first D12 cut copied a fixed list of 14 check-meta keys (`gateKeys`)
>   into a per-consumer instantiation and gated it with a scan of nixpkgs'
>   check-meta sources. The operator rejected it on 2026-10-04: modelling
>   nixpkgs' key set is a list that drifts on every bump. The consumer's own
>   `mkDerivation` judges a probe instead.
> - **Do not skip derivations in the overlay claims check's `valuesEqual`.**
>   Issue #2809 proposed it to stop the check forcing sibling `outPath`s. It was
>   rejected on 2026-10-21: an overlay that replaces an existing derivation must
>   still count as writing that leaf. The composer deep-merges sparse
>   contributions and walks only the names they set instead.

`lib/facets/repository.nix` discovers native package trees below
`packages/<owner>/packages/` and exposes them through `overlays.default`. AI
CLIs live directly below `pkgs.ai`; supporting categories are `devTools`,
`generic`, `gitTools`, `lspServers`, and `mcpServers`. Content packages keep
their existing top-level names. Flat flake outputs come from leaf basenames with
collision validation; adding a recipe requires no root import entry.

The outer directory is ownership; the inner tree is the public namespace.
`generic` remains a temporary category for supporting packages awaiting a
clearer role. A later namespace change should move the inner recipe path, while
renaming the outer owner leaves the public namespace unchanged.

Recipes receive a package set as `pkgs`, together with `inputs`, plus every
entry of `scopeArgs` in `lib/facets/repository.nix`: `extractedLib`,
`fragmentsLib`, `generatedLib`, `gitToolExtraction`, `packageLib`, `repoPath`
and `traceSource`. Apply the extraction functions with `{inherit pkgs;}`; owner
checks receive them through module arguments. Owners must not import shared
extraction helpers by a relative path: owner relocation would break it. Keep
source sidecars, patches, extraction helpers, and declarative registrations with
the owner. `registry.nix` declares update/doc entries;
`repoPath ./relative/path` derives mutable paths from their actual location. See
the package-ownership fragment for the native composition boundaries.

tsgolint empties nixpkgs' `prePatch` and replaces its `postPatch`. The
replacement applies the selected source's `patches/*.patch` in filename order
from the `typescript` submodule checkout, whose Go module is `typescript/tsc`,
with the shared `packageLib.patchFlags`. It then copies the non-test files of
that module's `internal/collections` package into the source root. A checkout
without `typescript/tsc/go.mod` fails the build.

### Who builds a package: `buildOverlay` and the exported overlay

`lib/facets/repository.nix` has two overlays. Do not confuse them.

- **`buildOverlay`** is the recipe-level overlay. It builds every claimed
  package on whatever `final` it is given. It is used in three places:
  `natSets`, the repository's devenv shell (`devenv.nix`; devenv.yaml pins the
  same nixpkgs with `allowUnfree`, so one evaluation gives the same drvs), and
  the exported overlay's fallback.
- **`overlay`** is exported as `overlays.default`. It does not build. For every
  claimed leaf it reads the attribute from `natSets.<system>`, wraps it with
  `checkedBy final`, and merges it over `prev` the same way `realizeOverlay`
  does, so a consumer's neighbours in a shared namespace survive.

`natSets.<system>` is the only `import inputs.nixpkgs` that builds packages: one
instance per supported system, with `allowUnfree = true` so every leaf evaluates
for CI and checks. No consumer config reaches it, so a store path never depends
on who asks.

**Unfree is the receiver's own nixpkgs check.** Nothing leaves `natSets`
unwrapped except `ciPackages`. `checkedBy pkgs value` recurses lazily through
attrsets that are not derivations and wraps each derivation with
`lib.extendDerivation`: drvPath, outPath and passthru are unchanged, but drvPath
and outPath first assert a probe, a never-built `pkgs.stdenvNoCC.mkDerivation`
with the leaf's name, pname, version, outputs and meta. The receiver's nixpkgs
runs its own meta checks on it, with its own config and key names, and refuses
with nixpkgs' own message ("Refusing to evaluate package 'claude-code-…' in
…/package.nix:…"). Nothing here lists config keys, and nixpkgs' `check-meta.nix`
is never imported, so there is nothing to keep in sync on a nixpkgs bump. `meta`
is unchanged except `meta.available`, which is the probe's, so
`builtins.filter (p: p.meta.available)` behaves as it does for nixpkgs.

The probe judges only the leaf's own meta. Its dependencies were judged when
`natSets` evaluated them, with `allowUnfree`, so a free leaf that interpolates
an unfree dependency would be handed out without the consumer's opt-in. Gate B
guards that: every free leaf must also evaluate on this flake's nixpkgs with no
config. For the same reason the consumer's `allowBroken` or
`permittedInsecurePackages` cannot unlock what `natSets` refused; moot in
practice, since CI forces every `ciPackages` drvPath.

Predicates (`allowUnfreePredicate`, `allowInsecurePredicate`, ...) receive the
probe: name, pname, version and meta, which is what `lib.getName` and
`meta.license` need. A predicate reading any other attribute (`src`, ...) does
not see it.

Limitation, accepted: a consumer with `checkMeta = true` on a nixpkgs older than
this flake's can reject meta keys only the newer one computes (measured on
nixos-25.05: `key 'meta.identifiers' is unrecognized`). It fails loud with
nixpkgs' own error and cannot admit unfree. `checkMeta` is a nixpkgs-CI setting,
default false, and this is the same class as any newer-schema package reaching
an older nixpkgs, so the keys are not filtered.

The probe is forced through `meta.available`, which answers without
instantiating anything; only a refusal forces the probe's drvPath, whose own
assertion throws before a `.drv` is written. Measured 2026-10-04: forcing a
valid probe's drvPath writes a `.drv` and instantiates stdenvNoCC (0.27 s vs
0.13 s for one probe), the `meta.available` route writes none. The cost:
warn-level problems the consumer configures are not shown for an available
probe.

`.override`, `.overrideAttrs` and `.overrideDerivation` are wrapped too, so
their results are checked again: without that, a consumer's
`pkgs.ai.claude-code.overrideAttrs` would be evaluated by this flake's
`allowUnfree` instance and skip their opt-in. Those three are every override a
derivation here carries; other passthru functions (`mkSkill`, ...) hand out
unchecked derivations.

| Output           | Checked by                                        |
| ---------------- | ------------------------------------------------- |
| overlay          | the consumer's `final`                            |
| module defaults  | the module's `pkgs` (`rootsFor`)                  |
| `packages`       | plain `import inputs.nixpkgs { inherit system; }` |
| `legacyPackages` | plain `import inputs.nixpkgs { inherit system; }` |
| `ciPackages`     | nothing: CI, checks, repo docs, devShells.ci      |

- `packages` filters out every `meta.unfree` leaf, because `nix flake check`
  forces every drvPath there and an unfree one throws.
- `legacyPackages` is one rule: every leaf under its flat name and every root
  (`ai`, `docs`, …) nested. `nix run <flake>#claude-code` resolves there and
  needs the caller's opt-in (`NIXPKGS_ALLOW_UNFREE=1 --impure`), as in nixpkgs.
- `ciPackages` is the full flat set CI builds and pushes to cachix (Kiro paths
  are filtered out of the push), plus the CI-only Kiro rollout canary outside
  public package discovery. Everything that reads a package by name (CI,
  warm-ifd, update scripts, checks) uses it. Naming `ciPackages` is an explicit
  opt-in, like `checks`.

**Fallback.** `natSystemOf pkgs` returns the system only when it is in
`config/systems.nix` and both build and host platform triples equal the system's
native triple. Otherwise the overlay uses `buildOverlay final prev`: an
unsupported system (aarch64-linux, x86_64-darwin), a cross build, or a
non-default libc/ABI on the same system string (`pkgsMusl`, `pkgsStatic`). The
test is the triple because the cache is keyed to it, so `pkgsLLVM` and a
`hostPlatform.gcc.arch` tune keep the triple and get this flake's gcc-built
re-export. The fallback needs no probe: `final`'s own `mkDerivation` checks. The
choice is made per attribute value: attribute names come from static
`rootNamesFor`, because deciding at the top level recurses through
`final.stdenv`.

**Module defaults.** `rootsFor pkgs` gives every claimed root (`ai`, `docs`, the
`*-content` packages): `pkgs.<root>` when the overlay is applied (so a
consumer's `pkgs.ai.X` override still flows), else `natSets`' wrapped with
`checkedBy pkgs`, else `pkgs.extend buildOverlay`'s on the fallback. The
wrappers inject it as `ai.internal = repository.moduleInternals`; modules read
`config.ai.internal.roots` (`.packages` is its `ai`). See the module-conventions
fragment.

**`follows` is the opt-out.** It rewrites `inputs.nixpkgs` at lock time, so
`natSets` rebuilds everything on the consumer's nixpkgs and still agrees with
the module defaults. The consumer then owns the recipe breakage above.

### `checks.nat-overlay-parity`

Eval-only; every assertion compares drvPath or out path strings, or whether one
evaluates. The foreign set imports the `nixpkgs-stable` flake input
(`nixos-26.05`), independently locked from this flake's unstable nixpkgs and
from devenv. Each import retains its caller's license configuration. The hello
drvPath positive control fails if the two package sets stop differing.

- **A** the overlay over the foreign nixpkgs gives `ciPackages`' drv for every
  claimed package leaf, and the claim list equals the `ciPackages` leaves except
  the named CI-only rollout canary, whose absence from public surfaces is
  asserted. A leaf an owner `overlay.nix` claims (the checks context's
  `overlayClaimedPaths`) has no `ciPackages` counterpart and need not be a
  derivation, so A asserts only that the overlay carries it, with and without an
  opt-in; B and C skip it.
- **B** `packages` and `legacyPackages` give `ciPackages`' drvs for public
  leaves; CI-only leaves remain absent, and only unfree leaves are missing from
  `packages`, and they refuse in `legacyPackages`; every free claimed leaf
  evaluates on this flake's nixpkgs with no config. The refusal rows assume pure
  evaluation: `--impure` with `NIXPKGS_ALLOW_UNFREE=1` or a user `config.nix`
  allowing unfree fails them.
- **C** over the foreign nixpkgs with no opt-in, every unfree claimed leaf
  refuses and every free one gives `ciPackages`' drv; with `allowUnfree`, and
  separately `allowUnfreePredicate = _: true`, `ai.claude-code` gives
  `ciPackages`' drv; a predicate naming claude-code admits it and not
  copilot-cli; `.overrideAttrs` and `.overrideDerivation` refuse without the
  opt-in; `meta.available` is false for claude-code and true for every free
  leaf; `rootsFor` over the same nixpkgs refuses claude-code and gives
  `ciPackages`' rumdl. Disabling the probe, any override re-check, the
  `meta.available` copy or `rootsFor`'s `checkedBy` fails C (measured
  2026-10-04).
- **D** foreign `hello` differs from this flake's `hello`.
- **E** every module package default, both backends, over a base with none of
  this flake's roots (the harness's `injectAi = false`), equals `ciPackages`,
  and with the overlay equals the overlay attribute. Sites that build from a
  root (skills of stacked-workflows, delegate-routing and kimchi-docs, the
  mcp-servers bridge launcher) are pinned by source: equal to the value with the
  expected roots forced, and changed by a marker root. The guard program is
  checked in the claude tree and, on devenv, in the shared AGENTS.md writer's.
- **F** `pkgsStatic` takes the fallback.
- **G** no module file reads `pkgs.<root>` for any claimed root. A new module
  that passes the unmodified `pkgs` to a factory is not caught by G, only by
  adding its row to E. `lib/ai/**` is not scanned: its public factories take the
  caller's `pkgs` by design.

### Recipes still take toolchains from `pkgs.ai.generic`

`bun` and `pnpm_<N>` are pinned under `pkgs.ai.generic` so recipes build and run
against them. A bare `pkgs.bun` or `pkgs.pnpm_10` is whatever set the recipe was
given: under `follows` or the fallback that is the CONSUMER's, and a devenv
consumer on bun 1.3 broke kimchi that way under #2197. Take them from
`pkgs.ai.generic.*` everywhere a recipe uses one, including runtime wrappers and
`fetchPnpmDeps`. An owner check that mirrors a recipe's build reads the
toolchain off the package (oxlint's uses `package.pnpmDeps.pnpm`) rather than
naming it again. A bare attribute stays correct for an owner's thin-override
base and for inputs this repository does not pin. `checks.toolchain-provenance`
applies `buildOverlay` (not the exported overlay, which ignores `final`) over a
set whose `bun` and `pnpm_<N>` carry marker versions, then fails any package,
passthru helper or `pnpmDeps` that references a marked one DIRECTLY. It does not
walk the closure (a marked toolchain behind an unexposed intermediate derivation
passes) and does not audit owner checks. The markers keep it working where a
thin override collapses to the nixpkgs drvPath at version parity.

### Absorption is about CADENCE. Never re-open it on a version comparison

**A package is absorbed so it tracks upstream on this repo's 4x/day sweep. That
is the entire justification. It is never a version delta, a store-path delta, or
a derivation-quality delta against nixpkgs — and "nixpkgs already has this
version" is NOT a reason to skip, defer, or drop an overlay.**

This is a STOP rule, not a consideration to weigh. If you find yourself writing
"nixpkgs is already at the same version, so this may not be worth carrying",
delete the sentence and build the overlay.

The reasoning, once, so it does not need re-deriving: parity today is a
SNAPSHOT. What absorption buys is bounded LATENCY on the _next_ release, and
that latency can be weeks regardless of where the two happen to sit right now.
The measurement and the property are different quantities, and only one of them
is the decision.

A parity measurement is still worth taking — it tells you what carrying the
package costs, and whether nixpkgs' derivation is worth overriding rather than
reimplementing. Those are the only two questions it may open. It may not open
"should we carry this at all".

Corollaries, each learned the hard way:

- **Override, do not copy.** When nixpkgs has the better derivation, take it — a
  thin `overrideAttrs` carrying `version`/`src`/hash from our sidecar. We get
  their implementation and our cadence. See "Thin overrides of a nixpkgs
  package" below.
- **Our `src` and `version` always win**, whoever owns the rest. That is the one
  thing an overlay may never inherit from nixpkgs.
- **Assume the latest release is in hand** when assessing anything. Do not build
  a decision table around whether to own a package, and do not report a fix as
  unavailable because nixpkgs has not picked it up. Take upstream's latest
  release (or main HEAD where that is the tracking choice) as the version you
  are designing against.
- **Build it, do not note it.** Write the overlay in the same change when the
  package is already CONSUMED here — it appears in `devenv.nix` `packages`, in a
  module's or wrapper's package / `runtimeInputs` list, as an `ai.*` option
  default, or in owner `registry.nix` — or when the operator named it. Being a
  transitive dependency alone does not qualify. If it fails all of those, say
  which one it fails and stop. A version or store-path comparison against
  nixpkgs is never a ground to decline, defer or drop an overlay.

`pnpm_10` / `pnpm_11` are the worked example: one sat at exact nixpkgs parity at
landing and was absorbed anyway, precisely so the pair is carried the same way
when the channel next moves. The several-majors section below repeats the rule
for majors of one package; this is the general form.

### Semble's source build and roles

Semble uses `buildPythonApplication` with this flake's nixpkgs. Its three
vendored dependencies stay let-bound. Four source sidecars feed one grouped
`--use-update-script` target. The MCP SDK is a separate supporting package at
`pkgs.ai.generic.mcp`, owned by `packages/mcp`. It overrides nixpkgs' Python SDK
without extending the Python package set. Its owner groups the SDK, transport
and versioning-tool source pins under one update target. `mcp-types` shares the
SDK source and version, while `httpcore2` shares HTTPX2's; those exact-version
pairs cannot drift independently. The private versioning tool also needs a newer
Dunamai. The shared `pythonDependencyVersionCmd` selects the newest stable
release satisfying runtime requirements from PyPI, build requirements from
pinned `pyproject.toml` URLs, or a local `pyproject.toml`'s
`[project].dependencies`; `mkPythonDependencyFix` uses the last form for a
rev-tracked package's own pins, and
`checks/packaging/python-dependency-fixer.nix` runs it against a mocked PyPI and
prefetch. MCP updates run in parent-first order: SDK, HTTPX2,
uv-dynamic-versioning, Dunamai. PR CI detects the changed Semble extraction
derivation after an MCP pin bump and regenerates its SDK-generated schemas.
These scoped dependencies leave nixpkgs' MCP 1.x consumers intact.

When one derivation ships multiple role binaries, expose secondary roles with a
plain attrset/meta overlay. `semble-mcp` changes only `meta.mainProgram`, so
`lib.getExe` selects the MCP binary while `drvPath` and `outPath` remain
identical to the CLI output.

Shared update helpers require an explicit `sourcesFile`. Pass
`sourcesFile = repoPath ./relative/sources.json`; there is no
directory-dependent default. Use the injected `packageLib` rather than importing
a root-relative helper path from a deeply nested recipe.

Each version-tracked package must be covered by the bidirectional update-target
check. Locally pinned packages normally own a same-name `config.update.targets`
row; direct external derivations name their flake-input owner instead.

These are package properties, not a second name registry:
`passthru.updateFlakeInput = "<input>"` is accepted only when the named root
flake input exists, while `passthru.updateTargetExempt = "<reason>"` must carry
a non-empty explanation. The latter is for a derivation whose version labels an
in-tree implementation with no upstream release to sweep. Its only instance, the
repository-local `kiro-memory-distiller`, was removed on 2026-09-01, so
`updateTargetExempt` currently has no consumer.

### Thin overrides of a nixpkgs package

Most supporting entries (`btop`, `bun`, `fblog`, `gh`, `glab`, `oh-my-posh`,
`otel-tui`, `pnpm_10`, `pnpm_11`) are not fresh derivations but
`pkgs.<name>.overrideAttrs` over the nixpkgs one, moving only `version`, `src`,
`passthru.updateScript` and — for the Go ones — `vendorHash`. `gluetun`,
`iron-proxy` and `pipelock` are the exceptions, and only because nixpkgs does
not carry any of them; `bruno` is deliberately absent from that list because
`overrideAttrs` cannot express its override at all (see the `.override` section
below). `glab` IS on the list and belongs there — `buildGoModule` reads
`vendorHash` and `src` off `finalAttrs`, so composing on the output works — even
though it shares bruno's SIDECAR contract, because that contract is about where
the hash comes from, not about which override seam is correct. Two rules that
are not obvious from reading such a file:

- **Namespaced-only.** The overlay writes `pkgs.ai.<group>.<name>` and NEVER a
  top-level `pkgs.<name>`. Shadowing a nixpkgs attribute would turn this from an
  additive overlay into one that silently re-points every unrelated consumer of
  that package; the additive contract is what lets consumers apply the overlay
  without auditing it.
- **An identical store path is EXPECTED, not a bug.** While our sidecar pin and
  nixpkgs' pin name the same version, a thin override yields the byte-identical
  derivation — a fixed-output `src` path follows its hash, not its fetcher, so a
  `fetchzip` of the repo-archive tarball lands on the same path
  `fetchFromGitHub` does. The package still earns its place: it rides this
  repo's 4x/day update sweep instead of a nixpkgs channel bump, and the paths
  diverge the moment upstream moves. Do not "clean up" such a package on parity
  grounds.
- **What nix-update reads off a target must evaluate.** An `overrideAttrs` over
  a `finalAttrs` recipe inherits every `finalAttrs.src.*` read in it, and `meta`
  is where they hide. nixpkgs 6cce080774 made gh's `meta.changelog` read
  `finalAttrs.src.tag`; our bare `fetchzip` had no `tag`, so gh still built and
  passed `nix flake check` while nix-update, which forces `meta.changelog`,
  failed every sweep. `checks.update-target-meta-eval` now evaluates
  nix-update's own `eval.nix` against every update target, so the next such read
  fails CI instead of the sweep. That check is the rule, not the `src` shape:
  thin overrides that swap in a `fetchzip` `src` (oh-my-posh, otel-tui, btop)
  pass it today, because nothing they inherit reads `src.*`. When the check does
  fail on an inherited `src.*` read of a tagged release, switch to
  `fetchFromGitHub { owner; repo; tag; hash; }`: without fetchgit-only arguments
  it fetches the same archive tarball, so the hash `ghArchiveUpdateScript`
  records still matches and the output path does not move. Rev-tracked packages
  (git-revise, oxlint) have no tag to carry and keep their `meta.changelog`
  override pointing at the rev.

Measured for `pnpm_10` at landing: `pkgs.ai.generic.pnpm_10` and plain
`pkgs.pnpm_10` share both `drvPath` and `outPath` (`…-pnpm-10.34.5.drv` /
`…-pnpm-10.34.5`), and `nix build .#pnpm_10` substitutes straight from
`cache.nixos.org`. That is the parity rule above working exactly as designed,
not a redundant package.

`passthru` is NOT a derivation input, which is what lets a thin override add an
`updateScript` without moving the store path. Merge it
(`passthru = (prev.passthru or {}) // { … }`) rather than replacing it: nixpkgs
hangs real API there (pnpm alone carries `configHook`, `fetchDeps`,
`majorVersion`, `nodejs-slim` and `tests`) and replacing the set drops all of
it.

### `.override` the builder, never `overrideAttrs`, on an `extendMkDerivation`

The thin-`overrideAttrs` shape above works because `cmake`/`buildGoModule` read
`version` and `src` as ordinary attrs. It does NOT transfer to a builder written
with `lib.extendMkDerivation`.

**Sort the attr into INPUT or OUTPUT — that makes the rule decidable in advance
instead of a per-package surprise.** `lib.extendMkDerivation`
(`lib/customisation.nix`) builds the derivation as
`constructDrv (final: removeAttrs previous excludeDrvArgNames // extendDrvArgs final previous)`,
so `extendDrvArgs` runs exactly ONCE, at call time, over the INCOMING args;
`overrideAttrs` is plain `stdenv.mkDerivation`'s and only ever composes on the
merged result. Therefore:

- An attr the builder **derived** (`cargoDeps`, `npmDeps`) IS movable through
  `overrideAttrs` — you are replacing the finished value.
- An attr the builder **consumed** to derive one (`cargoHash`, `npmDepsHash`) is
  NOT: the derived value already exists, computed from the old input. Neither
  hash is listed in `excludeDrvArgNames`, so the new value is not even dropped —
  it lands in the final attrs as a dead env var nothing reads.

Read out of the pinned nixpkgs (26.11) rather than inferred:
`pkgs/build-support/rust/build-rust-package/default.nix` and
`pkgs/build-support/node/build-npm-package/default.nix` are both
`lib.extendMkDerivation`, and each computes its vendor derivation inside
`extendDrvArgs` — `fetchCargoVendor { … hash = args.cargoHash; }` and
`fetchNpmDeps { … hash = npmDepsHash; }` respectively.

**How that failure PRESENTS is builder-specific — do not generalize one
measurement.** Both take the hash from the incoming args, but they differ in
where the vendor derivation's OTHER inputs come from:

- `buildNpmPackage` reads `src`, `postPatch` and `name` for `fetchNpmDeps` from
  the destructured **args** as well, so an `overrideAttrs` bump moves NOTHING in
  the deps derivation and the build succeeds SILENTLY against the old dependency
  set. Measured on bruno:

  ```nix
  pkgs.bruno.overrideAttrs (_: { version = "4.0.0"; npmDepsHash = <fake>; })
  #  version              = "4.0.0"                  <- moved
  #  npmDeps.name         = "bruno-3.5.2-npm-deps"   <- did NOT
  #  npmDeps.outputHash   = sha256-4VsSXiHj/…        <- 3.5.2's hash
  ```

  That builds 4.0.0 source against 3.5.2's dependency set and reports no error
  at all.

- `buildRustPackage` reads `name`/`pname`/`version`/`src`/`sourceRoot` for
  `fetchCargoVendor` from **`finalAttrs`** — the overridden fixed point — while
  still taking `hash` from `args.cargoHash`. The same bump therefore vendors the
  NEW source against the OLD hash and fails LOUDLY on the mismatch.

The seam is the same either way: wrap the BUILDER —
`pkg.override (_: { buildNpmPackage = args: realBuilder (finalAttrs: (lib.toFunction args) finalAttrs // { … }); })`
— which puts the new values in the incoming args where `extendDrvArgs` reads
them.

`lib.toFunction` is load-bearing in that snippet: upstream expressions come in
both `attrs` and `finalAttrs: attrs` flavors, and it normalizes them.

Two worked examples in this tree, both moving an INPUT hash — cite either:

- `packages/git-absorb/packages/ai/gitTools/git-absorb/package.nix` —
  `cargoHash`, via
  `pkgs.git-absorb.override (_: { rustPlatform.buildRustPackage = … })`. It
  PREDATES bruno.
- `packages/bruno/packages/ai/generic/bruno/package.nix` — `npmDepsHash`, via
  `pkgs.bruno.override (_: { buildNpmPackage = … })`.

Bruno 4.1.0 adds a second builder-ordering constraint to that same wrapper. Its
new `packages/bruno-sqlite` workspace declares `prepare = "npm run generate"`;
npm invokes it during `npmConfigHook`'s dependency installation, before the hook
patches the freshly installed `node_modules/.bin/tsx` shebang. The sandbox then
fails on tsx's `/usr/bin/env node`. The overlay version-gates two coupled
changes at 4.1.0: `postPatch` replaces only that early `prepare` with a no-op,
and `preBuild` invokes the workspace's normal build after the npm hooks have
patched shebangs. Its upstream `prebuild` regenerates the artifacts before
Rollup. Do not keep only half: suppressing `prepare` without the later build
ships a workspace without build artifacts, while moving the build before shebang
patching restores the failure. The shim is active only while the desired version
is 4.1.0+ and the nixpkgs base is older than 4.1.0. Once the base crosses that
boundary, the overlay delegates lifecycle handling to it and full build
verification remains authoritative; the version is a retirement boundary, not
proof that the base adaptation works. The threshold also keeps 4.0.0's builder
inputs unchanged; the update script, not this compatibility shim, continues to
derive both hashes.

The same builder input also carries a lock repair for Bruno 4.2.0 and 4.2.1.
Both releases' three Bruno workspaces require `qs ^6.15.2`, but their nested
lock entries still pin 6.14.1. Offline `npm ci` then asks for registry metadata
despite the required 6.15.3 tarball being cached. `postPatch` checks the exact
lock and manifest shape, then removes those stale nested entries so npm can use
the root 6.15.3 copy. `fetchNpmDeps` and the package build both consume this
`postPatch`; changing the lock repair requires recalculating `npmDepsHash`.
Every other release sets `npmDepsFetcherVersion = 2` instead, because 4.3.0
ships the same stale entries: fetcher version 2 caches the registry metadata npm
asks for, so no lock repair is needed. Both are gated on the same release list,
which keeps the pinned 4.2.x derivation and its committed hash unchanged and
leaves the new hash to the bump's update script.

`packages/git-branchless/packages/ai/gitTools/git-branchless/package.nix` is a
plain `overrideAttrs` and is CORRECT as one: it sets `cargoDeps` — an
`rustPlatform.importCargoLock` (from `vu.mkRustPlatform`) over the pinned src,
i.e. the derived OUTPUT — and never `cargoHash`. Do not cite it as a
builder-wrap example, and do not "fix" it into one.

One trap in the git-absorb spelling:
`.override (_: { rustPlatform.buildRustPackage = … })` REPLACES the whole
`rustPlatform` argument with a one-key attrset. It is safe there only because
nixpkgs' `git-absorb` expression reads nothing else off `rustPlatform`. Check
the package's argument list before copying that shape.

### When the attribute stops being the derivation

The two sections above both assume `pkgs.<name>` IS the derivation carrying
`src` — they only disagree about which seam reaches an attr. A third failure
mode breaks that assumption outright: upstream splits the package and leaves the
public name pointing at a **wrapper**.

nixpkgs f13ff45a (2026-08) did exactly that to `kiro-cli`. The real
`mkDerivation` moved to `kiro-cli-unwrapped`, and `kiro-cli` became a
`symlinkJoin` over three `buildFHSEnv` sandboxes (upstream's fix for the TUI
extracting a generic-glibc `bun` at runtime). nixpkgs 9ddfd8a later consolidated
those into one shared FHS environment behind three thin command wrappers. Both
topologies leave the source-owning derivation under `kiro-cli-unwrapped`. Our
overlay kept calling `pkgs.kiro-cli.overrideAttrs`, and **everything it set
became a no-op**:

- `src` / `version` — a `symlinkJoin` has neither attr, so the nightly pin was
  simply discarded. Measured 2026-08-10: `.#kiro-cli` produced upstream's
  **2.16.1** while `kiro-cli-sources.json` said **2.16.2**.
- `postFixup` — stdenv returns from `genericBuild` the moment it sees a
  `buildCommand`, so `fixupPhase` never runs. The TERM default, the darwin argv0
  fix and the rollout patch all vanished.

**The build stayed GREEN through all of it.** No seam on the public attribute
could have helped: `.override` reaches the wrapper's arguments, not the
unwrapped derivation's attrs, and `overrideAttrs` reaches a derivation that has
nothing we wanted to change. The fix was to re-point the BASE at
`kiro-cli-unwrapped`. Kiro 3.0.0 then changed the release layout that
derivation's install phase names (one `kiro-cli` binary, a Darwin tarball
instead of a DMG), so the overlay now OWNS the payload derivation and builds its
own Linux FHS env around it:

```nix
# packages/kiro-cli/packages/ai/kiro-cli/package.nix
# … pinned = pkgs.stdenv.mkDerivation { … sourceRoot = "kirocli"; … } …
# then, on Linux, an FHS env of our own that execs the payload and keeps the
# route back to it (metadata/name handling omitted here):
pkgs.buildFHSEnv {
  pname = "kiro-cli";
  runScript = "${pinned}/bin/kiro-cli";
  targetPkgs = p: [pinned p.stdenv.cc.cc.lib p.wl-clipboard];
  passthru = pinned.passthru // {unwrapped = pinned;};
}
```

Two properties of that shape are deliberate:

- **Keep an FHS env on Linux** rather than exporting the unwrapped derivation
  directly. Silently dropping the runtime support the generic-glibc `bun` needs
  while still publishing the attribute under its normal name is the invisible
  divergence this fragment family exists to prevent. A named consumer option may
  deliberately select `passthru.unwrapped`, but the public package must not
  change meaning implicitly.
- **Carry the payload's `passthru` onto the env.** `unwrapped` is the only
  supported route from the public attribute back to the real binaries. On
  darwin, where the public package is already direct, `unwrapped` is a valid
  no-op selection.

**How to detect this class before it costs a release.** A silent-drop split
produces no error anywhere; the only tell is that the package's own facts stop
matching its sidecar. Two cheap probes:

```bash
# Does the exported version still match the pin we wrote?
nix eval --raw .#ciPackages.x86_64-linux.kiro-cli.version
jq -r .version packages/kiro-cli/sources.json

# Did our postFixup actually run? (no wrappers => fixupPhase never happened)
ls -a "$(nix build .#ciPackages.x86_64-linux.kiro-cli --no-link --print-out-paths)/bin"
```

The derived lesson generalizes past kiro: **a thin `overrideAttrs` does NOT
"pick up upstream changes automatically" — it picks up upstream changes to the
attribute it was written against.** When upstream restructures which attribute
that is, a thin override degrades to a no-op rather than to an error. Anything
downstream that reads the package's own binaries (`passthru.extracted` here)
should therefore locate them by content, not by a name the wrapper chain owns.

### Sidecar or inline: what actually decides it

A version-tracked overlay records its pin either INLINE in its `.nix` file
(bumped by plain `nix-update` — the shape most `config.update.targets` rows use)
or in a `<name>-sources.json` SIDECAR written by a custom `updateScript`. The
choice usually gets read as a question about the source shape. It mostly is not.

- **HARD CONSTRAINT, decides by itself: per-platform fanout.** `nix-update`
  models exactly ONE `src` and structurally cannot express N systems, so a
  package needing per-platform sources REQUIRES a sidecar. Not a preference —
  there is no inline form of it.
- **Otherwise it is a COST TRADE on the NO-OP sweep**, not a shape mismatch.
  Both shapes are correct. They differ in what a sweep that finds nothing costs.
  Inline + `nix-update` re-derives every hashed dependency on EVERY run, because
  it prefetches with `outputHash = ""`, which normalizes to an all-zeros hash
  whose store path is never registered valid — uncacheable by construction, so
  nothing carries over between sweeps. A sidecar's version-equality early exit
  pays zero: one HEAD against `releases/latest` and it stops.
- **So the deciding variable is the SIZE of the fetched dependency tree**, not
  the source shape. Measured on bruno, whose npm dependency set is 607 MB
  (roughly 40x anything else here): ~28 s and ~642 MB per sweep inline, against
  ~1 s and 0 bytes on the sidecar. At 4x/day that is ~2.5 GB/day for zero
  information, which is what tipped it. A package whose only hash is a small
  `src` is fine inline and costs less code — the inline rows here are not an
  oversight.
- **State the counter-cost honestly.** A sidecar's package update script alone
  does NOT self-heal a hash invalidated WITHOUT a version bump: it early-exits
  on version equality and never re-derives. An input update follows a separate
  repair path: failed verification discovers `fix_sidecar_hashes`, derives the
  hashes through the package's passthru fixers, and retries once. Those fixers
  build against the recorded hash, so they re-derive it only when the old output
  cannot be substituted; a cached path reports `ok`. An out-of-band same-version
  change still needs the standalone fixer (`passthru.fixNpmDepsHash`,
  `passthru.fixPnpmDepsHash`, `passthru.fixVendorHash`,
  `passthru.rustUpdateExtract`) as an explicit escape hatch. Hashes are derived
  by those fixers; a hand edit needs a reason worth reading (see the update
  pipeline fragment). Inline re-derives every sweep and therefore self-heals
  without that repair path. **Neither shape fails silently**; do not write that
  one does.
- **Record the inversion.** It corrects a belief this repo held: the rows still
  on plain `nix-update` are paying that uncacheable per-sweep cost TODAY, so
  "sidecars are legacy overhead from an older design" is close to backwards.
  Noted as unexamined rather than as a migration proposal — for a small `src`
  the cost is small, and the counter-cost above is real.

One sidecar consequence worth knowing before reaching for
`ghArchiveUpdateScript`: it records the hash of a `nix-prefetch-url --unpack`,
which is only the right value when the src is a plain fetch of that URL. An
overlay that re-points an upstream fetcher carrying a `postFetch` gets a hash
over the POST-`postFetch` tree, and the two differ — measured on bruno v4.0.0,
where `postFetch` runs `npm-lockfile-fix`: `sha256-uZsw…` from the prefetch
versus `sha256-M4oN…` from the fetcher. Recording the prefetch value puts a
plausible, wrong hash in the sidecar. Such a package passes `platforms = {}`
(version only) and lets an `extraExtract` fixer scrape both hashes out of a real
build.

### Carrying several majors of one package

`pnpm` is carried at three majors (`pkgs.ai.generic.pnpm_10`,
`pkgs.ai.generic.pnpm_11`, `pkgs.ai.generic.pnpm_12`) and the shape generalizes
to any versioned attribute family:

- For the JavaScript majors 10 and 11, one shared builder
  (`packages/pnpm/lib/mkMajor.nix`) takes the major as an argument; the
  per-major files are two-line delegations. They exist because each major needs
  its own path for `--override-filename` in owner `registry.nix` and its own
  sidecar beside it — not because the logic differs.
- The version check reads the registry's PER-MAJOR channel (npm's `latest-<N>`
  dist-tag), not the global latest, so a major never bumps itself out of its own
  attribute.
- **Guard the major at eval time.** Anything in the upstream expression that
  reads the ARGUMENT `version` rather than `finalAttrs.version` does not follow
  an `overrideAttrs` bump — for pnpm that is `passthru.majorVersion`, the
  `postInstall` completion branch, and nixpkgs' own `updateScript`. A sidecar
  pointed at the wrong major would therefore build a working derivation that
  lies about which major it is. `pnpm-major.nix` throws instead.
- Expect exactly one of the majors to sit at nixpkgs parity and the others to
  carry a delta; which one is which rotates as channels move. Parity is not
  evidence that a major should be dropped.
- **Share a builder only across matching upstream expressions.** pnpm_12
  overrides nixpkgs' separate source-built `generic-rust.nix`; the operator
  prefers compiling. `.override` moves the argument version, source/cargo hashes
  and locked Rust platform; `overrideAttrs` merges our loader preparation,
  install checks and update passthru. It adds no `postPatch`: nixpkgs' own
  `postPatch` (nixpkgs `214068de1f`, pnpm_12 12.3.4 -> 12.9.0, 2026-10-03)
  deletes upstream's `pnpm-managed cargo sources` block from
  `.cargo/config.toml`, which redirects the node-semver-rs git source to
  `.pnpm/crates` and which cargo rejects as a duplicate of the same source in
  cargoSetupHook's config. Do not re-add our own deletion that asserts the
  markers: it runs after nixpkgs' and fails patchPhase with no output, because
  the block is already gone. The shared `prePnpmInstall` deletes the workspace
  `cargo` block for both `fetchPnpmDeps` and `pnpmConfigHook`, then rejects any
  remaining top-level `cargo` key: Nix supplies Rust. The argument version
  controls the GitHub tag and major selector, so an attrs-only bump would retain
  the old source tag. The vendor FOD name includes the version.
- pnpm_12 generates `cas-loader.mjs.inc` with upstream's
  `pnpm/esm-loader/scripts/bundle-runtime.mjs` in `preBuild`, preserving the
  inherited Cargo phase. Its `fetchPnpmDeps` and `pnpmConfigHook` use the same
  build pnpm and `@pnpm/esm-loader` workspace selection. Both installs disable
  the global virtual store: otherwise upstream's `virtualStoreType: global` puts
  package files under the dependency fetcher's store, and nixpkgs' JSON
  normalization tries to parse non-JSON fixtures. The configure hook installs
  dependencies offline with lifecycle scripts disabled; the explicit bundle step
  performs the required preparation afterward. Both installs pass `--no-runtime`
  so upstream's platform-specific Node runtime entries stay in the frozen
  lockfile but are not downloaded or linked; the bundler uses Nix's build Node.
  Without it, a dependency store fetched on Linux contains only Linux's managed
  Node and offline Darwin configuration tries to download its own runtime.
- **pnpm_12's build pnpm is upstream's prebuilt release binary, never a
  from-source stage.** pnpm_12 itself is compiled; only the pnpm that fetches
  and configures its JavaScript dependencies is unpacked. Its version is the one
  the pinned tag names in `package.json` `packageManager`, which is the pnpm
  upstream builds that release with, so it reads that tag's workspace settings
  and lockfile. A from-source builder does not keep up: pnpm 12.16+ includes
  catalogs and policies from `.config/pnpm/*.yaml`, which nixpkgs' pnpm_12
  cannot read, and upstream commits a 13.0 lockfile from 12.20.0, which the
  frozen 12.15.0 stage used until 2026-11-18 could not read. Each such move
  needs another frozen stage, and a stage built by pnpm_11 changes pnpm_12 on
  every pnpm_11 bump. The mechanism is `buildPnpm` in
  `packages/pnpm/packages/ai/generic/pnpm_12/package.nix`: the `builder` object
  in `packages/pnpm/sources-12.json` pins the version and one release-tarball
  hash per system, and the recipe's `builderAssets` table gives the URL and
  `meta.platforms`, so the sidecar cannot re-point the fetch. The tarball's
  `pnpm` and `dist/` stay side by side. Linux patches the interpreter and
  `libgcc_s` with autoPatchelf; the Darwin binary is left as upstream signed it,
  and neither is stripped. The install check requires the binary to report the
  pinned version. It takes `nodejs-slim` from nixpkgs' pnpm_12, because
  `fetchPnpmDeps` reads it. `prePnpmInstall` fails both the fetch and the
  configure when the source's `packageManager` is not the pinned builder, so a
  release bump cannot keep the previous release's build pnpm.
- pnpm_12 keeps version/source/cargo/pnpm pins, `rustToolchainChannel` and the
  `builder` pin in its sidecar, with `mkUpdateScript`'s cheap no-op exit. A
  dependency FOD's output path depends on its name and hash, not on the pnpm
  that fetches it, so changing the build pnpm at an unchanged release
  substitutes the recorded output. The build pnpm first fetches when the Update
  sweep moves the version, giving the FOD a new name; the hash fixer then
  derives `pnpmDepsHash`. `mkUpdateScript` rewrites the sidecar with the version
  alone, so a bump runs three steps in order. A source-only hash fixer restores
  `srcHash`. `fixBuilderPin` then builds that source, reads `packageManager`
  from its `package.json`, refuses anything but `pnpm@<major>.<minor>.<patch>`,
  prefetches that release's tarball for every system in `builderAssets` and
  writes `builder`. It must follow the source hash because it builds `.src`, and
  precede the pnpm hash repair because that repair runs the build pnpm.
  `rustUpdateExtract` runs last: it finds the source hash restored, records the
  source's channel through `fixRustToolchain`, then restores Cargo and pnpm
  hashes. An input update runs `rustUpdateExtract` alone, because the release
  and its `builder` have not moved. npm's `latest-12` dist-tag picks the release
  and the source fixer fetches the matching GitHub tag. Earlier binary and
  JavaScript-placeholder measurements are historical:
  `git show 58e27237:packages/pnpm/packages/ai/generic/pnpm_12/package.nix`.

Rust packages take `rustPlatform` from `vu.mkRustPlatform`. Literal recipes pass
their recorded `rustToolchainChannel` as `channel` and give `recipeFile` for its
writer; sidecar recipes pass `sources` and `sourcesFile`. Both pass `pname` and
`pkgs`, merge `rustPlatform.passthru` into the package's passthru, and pass the
platform through `.override` so the source-declared compiler builds it. `fblog`,
which has no upstream toolchain file, explicitly passes `override = "latest"`.
Rust releases (`fblog`, `rumdl`) keep their version, source and Cargo dependency
hashes, and `rustToolchainChannel` in sidecars. Their owner update targets pass
`--use-update-script`: `mkUpdateScript` runs
`rustPlatform.passthru.rustUpdateExtract`, which restores the source hash,
records the channel with `fixRustToolchain`, then repairs the Cargo dependency
hash. Their
`cargoDeps = rustPlatform.fetchCargoVendor { inherit (finalAttrs) pname version src; hash = …; }`
follows oxlint's naming: `pname` and `version` prevent a stale hash from reusing
the previous release's vendor set. `buildRustPackage`'s inline `cargoHash` is
the equivalent shorthand used by agnix and git-absorb. Git-branchless retains
`importCargoLock` against its flake input, which is readable without realizing a
derivation.

### Go packages: the vendorHash goes in the SIDECAR

Go archive updates need an explicit vendor-hash repair; `go.sum` does not supply
a Nix vendor-tree hash. It goes in the sidecar (`beads`, its nested paired Dolt,
`gh`, `glab`, `gluetun`, `iron-proxy`, `kimchi`, `oh-my-posh`, `otel-tui`,
`pipelock`), never inline, and the mechanism is worth understanding before
touching it. Kimchi is the odd row: the recorded hash covers its nested
`proxy-helper` rather than a top-level Go build, and everything below still
applies to it unchanged.

- `mkUpdateScript` rebuilds the sidecar FROM SCRATCH on every write
  (`jq -n --arg v "$latest" '{version: $v}'`), so any key it does not itself
  produce is DESTROYED. `vendorHash` is exactly such a key.
- Therefore each Go overlay reads `sources.vendorHash or lib.fakeHash` — the
  `or` covers the window between the sidecar write and the fix — and threads
  `extraExtract = "${goUpdate.extract}"` so the vendor fixer built by
  `vu.mkGoUpdateExtract` runs immediately after. The fixer builds
  `<attr>.goModules` through the flake's `ciPackages` output (`ciAttr` in
  `lib/packaging.nix`) and writes back the `got:` hash from a `-go-modules`
  mismatch only.
- It is also `passthru.fixVendorHash`, because a nixpkgs or Go-toolchain bump
  can invalidate a vendor hash with no version bump at all — and `extraExtract`
  fires only on a VERSION bump, so nothing else would re-derive it.
  `fix_sidecar_hashes` (`dev/scripts/update-common.sh`) discovers this attr
  across `ciPackages.<system>` and runs it when an input bump's build
  verification fails, so that case self-heals into the same commit instead of
  parking the input update as HELD BACK. Until 2026-07-25 the standalone had NO
  caller and `lib/packaging.nix` claimed a re-run that did not exist; if you
  unwire it, fix both.
- `passthru` must be MERGED. `buildGoModule` hangs `goModules` and
  `overrideModAttrs` there, `build-support/go/module.nix` warns loudly when an
  overlay drops them, and the fixer resolves `.goModules` through that very
  attrset.

Beads is the one grouped owner. Its public `fixVendorHash` runs the normal Beads
and nested Dolt fixers in sequence, so an input bump repairs both sidecars
before retrying the package build. Its public `updateScript` likewise runs two
ordinary `ghArchiveUpdateScript` children. Each child performs its own
latest-version check, so a Dolt-only release does not wait for a Beads release;
the grouping is at the target/branch/PR boundary, not at upstream change
detection. The Dolt helper paths use `beads.dolt` through the flake package,
which is the exact dependency nixpkgs' inherited Beads wrapper puts on `PATH`.

### The update chain of a sidecar-pinned Go package is generated, not written

`vu.mkGoUpdateExtract` emits the whole `extraExtract` chain in the one legal
order, and every Go overlay calls it instead of composing fixers by hand:

    [src fixer] -> floor fixer -> vendor fixer -> [extraAfter]

The floor fixer precedes the vendor fixer because `mkUpdateScript`'s
`buildCandidate` rebuilds the sidecar from scratch (`jq -n '{version: $v}'`), so
during `extraExtract` the floor is not stale, it is **absent**; it reads as
`goFloorUnknown` ("0"). `mkGoToolchain` refuses that input when selecting the
compiler, so the floor fixer must restore the source requirement before the
vendor fixer builds `.goModules`. The floor selects the compiler; a release
missing from the locked overlay fails with `nix flake update go-overlay`
guidance. Until 2026-09-01 the hand-written vendor-before-floor order held glab
and oh-my-posh back on every sweep.
`checks/packaging/go-floor-extract-order.nix` gates the order, with a positive
control, and fails a package that carries `fixGoFloor` but no `goUpdateExtract`
— i.e. one that went back to hand-rolling the chain.

`glab` is the one Go package where the SRC hash goes in the sidecar too, so it
is the only `srcFromSidecar = true` caller. The reason is the one that also
keeps bruno off the plain prefetch path: nixpkgs' `glab` fetches with
`leaveDotGit = true` and a `postFetch` that records the short commit into
`COMMIT` and then strips `.git`, so the recorded hash is over the
POST-`postFetch` tree and `nix-prefetch-url --unpack` cannot reproduce it. It
pairs `platforms = {}` with a chain that restores `srcHash`, derives the floor,
then restores `vendorHash`.

The hash fixers (the vendor and src fixers `mkGoUpdateExtract` builds
internally, and `mkNpmDepsFix`) are one body — `vu.mkHashFix` — parameterized by
an ordered list of `hashFixTargets` entries, each a
`(attrPath, drvPattern, key)` triple. Add a target to that attrset rather than
open-coding a fourth `writeShellScript`; the derivation-name patterns are
load-bearing (see `fodHashFixFn`) and a copy is how they drift.

`glab` also does NOT use the `gh` shape for its version check: it is hosted on
gitlab.com, which has no `releases/latest` redirect to read a tag out of, so
`vu.glLatestVersionCmd` makes an unauthenticated API call to
`releases/permalink/latest` (which, like GitHub's "latest", excludes upcoming
releases) and reads `.tag_name`. It takes a URL-ENCODED project path —
`owner%2Frepo` — and does not encode for you, so that a caller which already
encoded is not silently mangled.

Two traps, both measured on `oh-my-posh` while landing it:

- **`postPatch` is an INPUT to `goModules`.** module.nix threads it into the
  vendor derivation, so which test files you remove changes the vendor set —
  nixpkgs' list drops `cli/image/image_test.go`, the only importer of
  `golang.org/x/image/font/gofont/gomono`, and `vendor/modules.txt` loses that
  line. A vendorHash therefore does NOT transfer across a `postPatch` change.
- **"It built" does not validate a vendorHash.** A fixed-output path is
  content-addressed, so an identically-named path already in the local store
  (e.g. built by a sibling repo with a different `postPatch`) is accepted
  without building anything. That is precisely how a wrong vendorHash passed a
  full local build and would then have failed CI on a clean store. Force the
  real computation: perturb the sidecar's version so `mkUpdateScript` takes the
  prefetch-and-write path, run the update script, and confirm the regenerated
  file is byte-identical.

### Meta-only overrides can still fork the hash (`mainProgram`)

`overrideAttrs` is NOT free when it touches `meta.mainProgram`. Current nixpkgs
injects `NIX_MAIN_PROGRAM = meta.mainProgram` into the **build environment**
(`pkgs/stdenv/generic/make-derivation.nix`), so `mainProgram` is a derivation
input — an `overrideAttrs` that re-points it re-runs `mkDerivation`, re-derives
`NIX_MAIN_PROGRAM`, and forks the output hash. For a package whose base build
produces several role binaries (e.g. `agnix` builds `agnix` / `agnix-lsp` /
`agnix-mcp` in one derivation), exposing the role variants via `overrideAttrs`
therefore triggers a FULL, redundant rebuild per variant — invisible when
cached, but multiplied on every cold / toolchain-bump build.

Expose such variants with a plain attrset overlay instead, which does not re-run
`mkDerivation`:

```nix
# packages/agnix/packages/ai/lspServers/agnix-lsp/package.nix
{agnix}: agnix // {meta = agnix.meta // {mainProgram = "agnix-lsp";};}
```

`//` overrides only the eval-time `meta` that `lib.getExe` reads, so all
variants share ONE derivation and ONE build while `getExe` still resolves the
correct per-role binary. The variant retains `type`, `drvPath`, `outPath`,
`passthru`, and the base package's override functions. Those functions remain
bound to the base package; further overrides do not automatically retain the
role's metadata. `packages/agnix/checks/role-identity.nix` asserts that all
three roles share one `drvPath`, so a regression back to `overrideAttrs` fails
the check.

### Go and Rust toolchains come only from the locked overlays

`lib/facets/repository.nix` merges the plain `lib/packaging.nix` helpers with
`lib/toolchains.nix {inputs}` into `packageLib`. Toolchain helpers apply
`inputs.go-overlay.lib.mkGoBin pkgs` and
`inputs.rust-overlay.lib.mkRustBin {} pkgs` to each recipe's supplied package
set. Recipes never instantiate nixpkgs themselves.

`vu.mkGoToolchain {floor ? null, override ? null, pkgs, pname, recipeFile ? null}`
returns `{go, buildGoModule, overridePackage, passthru}`. For recipe callers,
`go` matches the recorded floor: the higher upstream `go` or `toolchain`
directive. An exact stable floor such as `1.26.7` selects that release from
`(inputs.go-overlay.lib.mkGoBin pkgs).versions`; a bare minor such as `1.26`
selects the newest stable patch of that minor when no exact key exists. Missing
or `"0"` floors fail compiler selection unless the recipe explicitly passes
`override = "latest"` or an exact stable version. Once a floor is detected, any
override is stale and fails; remove it from the recipe. A required release
absent from the locked overlay fails with `nix flake update go-overlay`
guidance. `mkGoToolchain` never selects nixpkgs' `go`; prereleases are excluded
because Nix sorts `1.27rc1` ABOVE `1.27.0`.

`vu.mkRustToolchain {channel ? null, extensions ? [], override ? null, pkgs, pname}`
selects the recipe's recorded `rustToolchainChannel` from
`(inputs.rust-overlay.lib.mkRustBin {} pkgs).stable` and adds the requested
extensions. An exact channel such as `1.96.0` selects that release; a bare minor
such as git-branchless's `1.86` selects the newest patch of that minor.
`mkRustToolchain` strips a host suffix such as `1.86.0-x86_64-unknown-linux-gnu`
only for selection, choosing `1.86.0` while preserving the source spelling for
drift checks. Extraction therefore records the declared channel unchanged.
`vu.mkRustPlatform` feeds the same selected compiler to `makeRustPlatform` for
both Cargo and rustc. A literal recipe passes `channel` and `recipeFile`; a
sidecar recipe passes `sources` and `sourcesFile`. Callers passing both or
neither `recipeFile` nor `sourcesFile` fail with a named error. Both also pass
`pkgs` and `pname`, with optional `override` and `sourceRoot` (default `"."`).
The platform owns its `passthru`: `rustToolchainChannel`, `fixRustToolchain`, an
optional `rustToolchainOverride` and `rustToolchainRoot`, and, for sidecars,
`rustUpdateExtract`. Recipes merge that passthru rather than restating its
metadata or constructing a second writer. Sidecar update scripts pass
`extraExtract = "${rustPlatform.passthru.rustUpdateExtract}"`; extra hash
repairs such as pnpm_12's pnpm dependencies use the platform's `targets`
parameter, whose default is the Cargo vendor target.

The pinned Pydantic core crate declares no Rust channel. Its sidecar records an
empty string, and the Python stack selects the latest stable compiler in the
locked rust-overlay. Use that platform for maturin and core, and give the
maturin build hook the same tools. The nixpkgs hook takes Cargo, rustc and
maturin from its host package set even when the caller supplies a Rust platform.
The grouped updater runs the platform's `fixRustToolchain` before refreshing
each crate's vendor hash in its own sidecar.

Rust updaters extract `channel` from `rust-toolchain.toml` or `rust-toolchain`
at the recipe's crate/workspace root, using `codex-rs` for `chatgpt-codex`.
`mkRustToolchainFix` reads that root through `sourceRoot` (default `"."`), using
the shared `rustToolchainFn` parser. `chatgpt-codex`, `fblog`, `pnpm_12` and
`rumdl` store `rustToolchainChannel` in their sidecars; `agnix`, `airlock`,
`ci-hestia`, `git-absorb`, `git-branchless` and `oxlint` store updater-owned
literals of that name. The rev/input update workers refresh the rev-tracked
literals before dependency hashes or generated facts;
`dev/scripts/update-ci-hestia.py` refreshes `ci-hestia`'s after rewriting the
recipe; `dev/scripts/test-ci-cache.py` verifies that order at the Nix boundary.
`airlock` has no update target, so its drift check is the only signal and its
fixer runs by hand. For sidecars, `mkRustPlatform` composes
`mkRustReleaseUpdate` internally and exposes the flat `rustUpdateExtract`
script: source hash repair, `fixRustToolchain`, then Cargo hash repair. Source
extraction reads `.src` without selecting a compiler, so a missing channel can
be repaired. The extractor records an empty string when neither toolchain file
exists or its `[toolchain]` table omits `channel`, so drift checks and the
recipe override path remain reachable. An empty or comment-only file, which
rustup rejects, malformed TOML and duplicate channels still fail. `Cargo.toml`'s
`rust-version` is the MSRV, so the extractor never treats it as a toolchain pin.
A missing channel fails selection with the caller's `pname` and
`fixRustToolchain` guidance unless that recipe explicitly passes
`override = "latest"` or an exact version. A numeric channel, including a
host-suffixed exact or minor channel, makes any override stale and fails until
the caller removes it. Named channels (`beta`, `beta-YYYY-MM-DD`, `nightly`,
`nightly-YYYY-MM-DD`, `stable`) require an explicit latest or exact override;
the recorded channel remains unchanged for drift checks. An unavailable numeric
channel or exact override fails with `nix flake update rust-overlay` guidance;
neither helper selects nixpkgs' `rustc` or `cargo`.

The approved no-pin callers (`agnix`, `airlock`, `fblog`, `git-absorb`, Hestia
and the development shell) explicitly pass `override = "latest"`. The shell
requests `rust-analyzer` and `rust-src`, and isolates `CARGO_HOME` under
`config.devenv.state` so host-installed Cargo subcommands cannot shadow the
shell's toolchain. The Rust language module and Cargo state are disabled by the
existing `isCI` gate for the manual diagnostic.
`checks/packaging/toolchain-provenance.nix` fails when a Go package lacks the
compiler selected for its own floor or override, a Rust package lacks the
compiler selected for its recorded channel or override, or either carries a
nixpkgs compiler.

The Rust checks cover separate boundaries:

- `checks/packaging/rust-toolchain-drift.nix` compares every recorded channel
  with the toolchain file at its source root. Its declared-list check requires
  every Rust package with `cargoDeps` to carry channel metadata and the writer
  for its declared destination. Sidecar checks require source/channel/Cargo
  repair order and prove the update script reaches that chain through its
  closure; their positive control rejects missing or misordered stages.
- `checks/packaging/rust-toolchain-fixer.nix` exercises recipe and sidecar
  writes from a nested crate root, preserving unrelated fields and the other
  destination. It rejects callers that omit both destinations or pass both
  `recipeFile` and `sourcesFile`.
- `checks/packaging/rust-toolchain-parser.nix` runs the shared parser against
  TOML and legacy files, records absence when neither exists or the toolchain
  table omits its channel, and rejects simultaneous files, malformed TOML and
  duplicate channels.
- `checks/packaging/rust-toolchain-selection.nix` verifies exact, bare-minor and
  host-suffixed selection, extensions and explicit overrides against fixture
  releases and a locked-overlay release. It rejects missing channels, overrides
  of detected versions, named channels without an explicit override, unavailable
  releases, bare-minor overrides and ambiguous platform destinations.

Recipe callers retain the source-derived floor even when its release is already
locked: a stale-LOW floor selects the wrong compiler. A recipe needing an
explicit compiler choice when no floor is available passes `override` to
`mkGoToolchain`, which rejects that override once a source floor is detected.

**EVERY owned Go package carries the seam** — `beads`, `gh`, `github-mcp`,
`glab`, `gluetun`, `iron-proxy`, `mcp-language-server`, `oh-my-posh`,
`otel-tui`, `pipelock`, `tsgolint` — and so do Beads' nested paired Dolt
derivation and kimchi's `proxy-helper`. Scoping it to "whatever broke most
recently" is how the same defect gets rediscovered per package: when `glab`
broke, `gh` had ALREADY silently required Go >= 1.26.5.

Three ways to apply it:

- `toolchain.overridePackage nixpkgsPackage` for a recipe that overrides a
  nixpkgs Go package (`beads`, `gh`, `github-mcp`, `glab`,
  `mcp-language-server`, `oh-my-posh`, `otel-tui`, `tsgolint`). It finds the
  single `buildGo<N>Module` argument in the package's `.override` callback, so a
  versioned constructor and its package-specific defaults survive while its
  compiler changes. Zero or several builder arguments throw.
- `toolchain.buildGoModule` when the recipe calls the builder directly
  (`gluetun`, `iron-proxy`, `kimchi`, `pipelock`).
- `toolchain.go` when a derivation needs the compiler itself (`glab`'s
  schema-dump extract, which compiles upstream's `internal/config`).

**The toolchain is a BUILDER argument, so `.override` is the only seam that
reaches it.** `overrideAttrs` cannot: `version`/`src`/`vendorHash` are attrs
`buildGoModule` reads off `finalAttrs`, but `go` is consumed when the builder is
called. Packages needing both apply `overridePackage` first, then
`.overrideAttrs (…)`.

`checks/packaging/go-toolchain-floor.nix` covers the selection, the throws and
the builder contracts. `checks/packaging/toolchain-provenance.nix` walks every
Go and Rust package (including nested Go helpers) and fails when its
`nativeBuildInputs` do not hold the compiler selected for that package. It also
scans every derivation-valued `passthru` attr of every package, such as glab's
`extracted` schema extractor, and fails when one carries a nixpkgs compiler.

#### The floor itself is DERIVED, never hand-written

A hand-maintained floor literal is still a pin. A stale-LOW floor selects a
compiler below the source requirement and can fail inside the Go build. Both
storage modes below are therefore written by automation from the pinned source.

So the floor is extracted from the pinned source's go.mod, by mechanism:

- **Release mode (sidecar-versioned: `gh`, `glab`, `gluetun`, `iron-proxy`,
  `kimchi`, `oh-my-posh`, `otel-tui`, `pipelock`)** — `vu.mkGoFloorFix` runs as
  `extraExtract` and writes a `goFloor` key into the sidecar. Correct home for
  it because the floor is a function of the pinned version, so it changes only
  when the version does — unlike `vendorHash`, which can be invalidated with no
  version bump and therefore also needs a standalone `passthru` escape hatch.
  Kimchi chains its pnpm dependency fixer after the Go stages; input-bump repair
  also discovers its `passthru.fixPnpmDepsHash`.
- **Trunk mode (rev-pinned: `github-mcp`, `mcp-language-server`, `tsgolint`)** —
  `vu.mkGoFloorFix` writes the literal in the recipe. Each package passes
  `recipeFile` to `mkGoToolchain` and merges its `passthru`, which carries
  `goFloor` and `fixGoFloor`; `update-pkg.sh` runs the fixer after the rev and
  source hash move, before nix-update derives `vendorHash`. It also runs when
  the rev is unchanged, so a stale literal self-heals on the next sweep.

**ORDER: hash fixers first, then the floor.** `mkGoFloorFix` builds `.src`, so a
package whose `srcHash` also lives in the sidecar (`glab`) must have that
restored first.

Overlays read `sources.goFloor or vu.goFloorUnknown`, but `goFloorUnknown`
(`"0"`) cannot select a compiler without an explicit recipe override.
`mkGoFloorFix` must still reach the package's `.src` to repair the missing key;
source extraction therefore remains independent of compiler selection.
`checks/packaging/go-floor-drift.nix` compares every recorded floor against the
real go.mod and names the package, actual requirement and automated fixer when
it fails.

The drift and extract-order check names come from one declared table,
`checks/packaging/go-floor-packages.nix`, so listing names never forces package
values. `go-floor-declared-list` compares the drift subjects to
`self.ciPackages.<system>` filtered for `passthru.goFloor`, and the
extract-order subjects to packages whose
`passthru.fixGoFloor.goFloorDestination` is `sidecar`, including nested
`beads.dolt`. A new Go package omitted from the table therefore fails CI. The
table keeps gluetun Linux-only, matching the package set. Drift shares
`vu.goModFloorFn` with the writer, so gate and writer cannot disagree about what
the floor is. `goModPath` is a parameter, not a constant — `oh-my-posh` keeps
its module under `src/`.

### A genuinely platform-specific package is gated at the ATTRIBUTE

`gluetun` is the only one so far: `internal/routing` uses `unix.RT_TABLE_MAIN` /
`RT_TABLE_LOCAL`, Linux-only constants (measured by cross-compiling
`GOOS=darwin GOARCH=arm64`). A restrictive `meta.platforms` is NOT sufficient —
the attribute still exists on darwin and forcing its `drvPath` throws "not
available on the requested hostPlatform", which both `nix flake check` (it
evaluates every system) and the required darwin CI leg do. So the recipe's
sibling `platforms.nix` declares `["x86_64-linux"]`. Native discovery excludes
the leaf on other systems, from both scopes and outputs.

Before adding a `platforms.nix` restriction, prove the package cannot build on
the excluded system. A sidecar missing an artifact that upstream ships is stale:
add the missing `{url, hash}` entry instead of gating the attribute.

**The CI IFD warm step DOES cover that kind of IFD — since it started forcing
`drvPath`.** `.github/actions/warm-ifd` pre-realizes sources by evaluating
`p.drvPath or p.name or "unknown"` across the package set, which puts every
package through `derivationStrict` and so forces every IFD on its path,
`cargoLock.lockFile` included.

A sidecar version alone need not force every build input, so `drvPath` remains
the forcing boundary. Rust release packages use `fetchCargoVendor` and do not
read fetched locks at evaluation; git-branchless reads its flake-input lock. See
the ifd-patterns fragment for the measured cost of the wider forcing and why the
`or` chain does not swallow a throw.

## Recipe and overlay signatures

Native package recipes take named arguments, for example
`{pkgs, packageLib, repoPath, ...}: ...`, and return one derivation. Named
formals matter: native `callPackage` discovers dependencies with `functionArgs`;
a bare `args:` lambda receives no implicit dependencies. A multi-role owner can
use one native package as the source build and sibling recipes as selectors.

An ordinary overlay contribution is different: `overlay.nix` declares static
`claims` and an `overlay = final: prev: ...` extension. Keep claim discovery
independent of package evaluation, and let the shared composer handle ordering,
exclusive ownership, and consumer policy. Package recipes do not use the former
three-argument overlay curry.

Return only the leaves you claim, for example
`{ai.devTools.example.mkThing = ...;}`. The composer deep-merges the result into
`prev` with `mergeContribution` in `lib/facets.nix`, stopping at derivations,
which it replaces whole, and the claims check walks only the names the result
sets. Do not re-emit `prev` (`ai = prev.ai // {...}`): it still merges, but the
check then compares every carried sibling with `==`, which forces both
`outPath`s of every sibling derivation. The `overlay-re-emit-forcing` probe in
`checks/facets/facet-mock.nix` pins that hazard.

<!-- cspell:ignore maturin -->
