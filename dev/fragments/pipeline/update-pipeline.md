## Update Pipeline Architecture

> **Last verified:** 2026-11-11 — version-specific fixes stay with the bot bump;
> fixes that apply on main go in a separate PR against main.
>
> **Settled — do not relitigate.** Gating the PR on a passing build was tried
> and rejected. It parks every later bump of that input behind one broken
> package — measured on PR #1527, red from 2026-09-07 to 2026-09-09 on a single
> `versionCheckHook` mismatch — and it makes the sweep, not the PR list, the
> thing a human has to poll. The Renovate shape is: the bot writes the change,
> branch CI judges it. A lane that published such a PR still goes red (decided
> 2026-10-06, after sweep 37463596606 read green while pnpm_12 failed on the
> nixpkgs lane under a `::warning::`).
>
> **Settled — do not relitigate.** The local Ninja DAG runner (`update:all`,
> `config/generate-update-ninja.nix`, `dependsOn` edges) was removed on
> 2026-10-20: CI's per-target matrix had replaced it and nothing ran it. Run
> updates by dispatching the `Update` workflow, not by re-adding a local runner.
>
> Full lineage: `git show 2914eac3:dev/fragments/pipeline/update-pipeline.md`.

### Execution model: one CI runner per target

CI uses one independent runner per input or package, discovered from the lock
and owner registry; see `ci-update-workflow.md` for publication, receipts, and
checkout isolation. Each runner's `update-matrix.py prepare` runs
`update-init.sh` to clean stale state (abort stuck git ops, delete old
`update/*` branches, clear the report file), then one target script. No target
reads another's branch. Package workers prepare versions, locks, source and
dependency hashes, and formatting without building the package. PR CI produces
extracted facts and validates the branch. Input verification reduces evaluator
workers when the core-derived count would violate the 60% memory budget. If no
viable evaluator can start, that setup failure holds the input back instead of
being classified as an executed, ordinary red build. Before each verifier
attempt, the updater enumerates `ciPackages` minus the CodeQL engines
(`EXCLUDED_PREFIXES`, through `ci-packages.py update-plan`) and builds only that
set via `--select`. The deliberately built `EXCLUDED` members, such as the Kiro
canary, stay in. The engines stay out because the CodeQL smoke check proves
them, and an engine missing from every substituter would be fetched again from
upstream on every input bump. The pinned producer must then report exactly one
evaluation per attribute, and every successful evaluation needs cached/local or
build evidence; aliases may share one build through a common derivation path.
Empty, partial, or malformed coverage is incomplete verification and holds the
input back after the retry. The retry also distinguishes Nix's fixed-output hash
mismatch from a compiler or test failure. Missing cargoDeps/pnpmDeps fixers can
still require human repair (issue #1570), but a known unresolved hash now holds
the input branch back; a fully covered update with an ordinary build failure
remains eligible for a red PR.

Verifier failures can overlap. `run_nfb_build` returns incomplete coverage (4)
before an observed fixed-output mismatch (3), so code 4 does not mean there is
nothing to repair. Keep the input worker's repair attempt before re-verifying;
skipping repair solely for code 4 can strand a repairable update. Setup failure
(2) still exits before repair because verification could not start.

Targets fall into three categories:

- **Inputs** (`update-input.sh <name>`) — `nix flake update <name>` in a
  worktree, then `devenv update` to sync `devenv.lock`, Rust toolchain pin
  refresh, and package verification with hash repair on failure. After
  successful verification, only the `devenv` input runs
  `devenv --no-tui shell true` with the installed CLI in its updated worktree. A
  failed shell entry holds the bump back before commit and publication.
- **Fixture locks** (`update-lock.sh <name> <flake-dir>`) — every
  `checks/<concern>/flake.lock`, discovered rather than registered
  (`fixture_flakes` in `update-matrix.py`) and named by its concern. The worker
  runs `nix flake update --flake <flake-dir>` and commits only that lock. It
  builds nothing: the fixture's own CI job, a required context, is the
  verification.
- **Packages** (`update-pkg.sh <name> [flags] [git-url]`) — runs `nix-update` in
  a worktree, optionally preceded by a rev bump for main-tracking packages.
  Rev-tracked packages exposing `passthru.fixGoFloor`,
  `passthru.fixPythonDependencies` or `passthru.fixRustToolchain` run those
  fixers before nix-update, including on an unchanged-rev sweep. The Beads
  binary target is a grouped package: its `passthru.updateScript` runs
  independent Beads and Dolt release updaters in sequence, so either upstream
  can move while the target still produces one branch and one PR. The paired
  Dolt remains a nested package dependency, not a second registry row. There is
  no base-checkout format/build finalizer because it cannot observe changes
  committed only on target branches.

  Semble's grouped script tracks the CLI, model2vec, vicinity and the grammar
  wheels. Human-reviewed template hashes stay unchanged: a changed template
  fails coverage until its derivative is reviewed.

### Packages are read from `ciPackages`

The public `packages` output omits unfree leaves (claude-code, copilot-cli,
kiro-cli, …), so the pipeline never reads it. Every flake attribute it builds or
evaluates by name is under `ciPackages.<system>`, the same unfree-enabled set CI
builds and pushes:

- shell scripts call `nat_attr <name>` (`dev/scripts/update-common.sh`), which
  prints `ciPackages.<system>.<name>` with the system from `nat_system`, which
  asks `nix` lazily so sourcing the script never needs it; `nix-update` gets
  `--flake "$(nat_attr <name>)"`, which it resolves as a flake-root attribute
  path;
- generated fixers in `lib/packaging.nix` use `ciAttr`;
- `verify_all_packages`, `update.yml` and the warm-ifd action evaluate
  `.#ciPackages.<system>`.

Add a new by-name read through one of those helpers, never a literal
`.#packages.` path.

### Worktree isolation

Every update target runs in its own **ephemeral** git worktree under
`$WORKTREES_DIR/update-<name>/` — a binned temp root (default
`${TMPDIR:-/tmp}/nat-update-worktrees`, override `NAT_UPDATE_WORKTREES_DIR`)
deliberately OUTSIDE the flake root: devenv/Nix enumerates all untracked +
gitignored files under the flake root on every shell entry
(`git ls-files --others`; cachix/devenv#257, #2042), so in-tree worktrees were
re-scanned on every `direnv reload`. Each worktree checks out a named branch
`update/<name>` reset to the current branch HEAD. `.pre-commit-config.yaml` is
symlinked from the main tree so hooks work in worktrees. Worktrees are torn down
on exit (`teardown_worktree`) and any registration stranded by a crash or wiped
temp is reaped by `git worktree prune` in `update-init.sh`, so nothing persists
between runs.

After each target finishes preparation (and any enabled verification), it leaves
the resulting commits on its named branch and emits a single report line. The
pipeline never merges those branches itself; the CI workflow's PR-creation step
pushes each `update/<name>` branch that has commits ahead of the base SHA and
opens (or updates) one PR per dependency.

### Rev bump flow (main-tracking packages)

For packages that track a git repo's HEAD (no tagged releases), `update-pkg.sh`
receives the repo URL as a trailing argument:

1. `git ls-remote <url> HEAD` fetches the latest commit SHA.
2. The recipe file to bump comes from the package's declared
   `config.update.targets.<name>.file`, read via
   `nix eval --raw .#.updateTargets.<name>.file`. Every main-tracking package
   declares one, so this is the live path; `resolve_recipe_file`
   (`dev/scripts/resolve-recipe-file.sh`) is a retained safety-net fallback that
   searches owner package trees for the single `.nix` recipe pinning this
   upstream by matching the fetch block's identity — either
   `fetchFromGitHub { owner = "<owner>"; repo = "<repo>"; }` or
   `fetchgit { url = "…github.com/<owner>/<repo>.git"; }` — and requiring an
   inline 40-hex revision and **exactly one** match. 0 or >1 matches ⇒ the
   target is reported `HELD BACK` (never a silent guess).
   `checks.update-targets-parity` asserts the declared `file` is byte-identical
   to what the resolver would print, so the two paths can never diverge. `sed`
   then replaces the old `rev` in that resolved file.
3. The new source hash comes from the package's own fetcher, read from the
   evaluated `src` by `source_fetch_spec`, never from recipe text or a package
   list. An archive fetcher (`fetchFromGitHub` default) uses
   `nix flake prefetch github:<owner>/<repo>/<new-rev>`. A `fetchgit`-based src
   (submodules, deepClone, leaveDotGit, LFS, …) runs nixpkgs' `nix-prefetch-git`
   with flags mirrored from `fetchgit`'s builder, so the NAR is the fetcher's
   own. A src with hooks the prefetch cannot replay (`preFetch`, `postFetch`,
   `postCheckout`, a checkout hook, `gitConfigFile`), or one that cannot be
   inspected, holds the target back with the tree untouched.
   `NAT_UPDATE_PREFETCH_TIMEOUT` (default 600 s) bounds the prefetch. A failed,
   empty, malformed response or one without a hash holds the target back before
   `nix-update` can mistake a source mismatch for a dependency hash. Recipes
   with source-version markers also require the returned source tree; every
   marker is resolved from that same prefetch using the plain
   `lib/packaging.nix` helper set. A failed version eval rolls back the
   candidate and reports `HELD BACK` with the eval error, even if eval emitted
   partial stdout.
4. `sed` replaces the old `hash` in the overlay `.nix` file.
5. `git commit` creates a commit with the rev + src hash change.
6. A package exposing `passthru.fixGoFloor` derives its recipe literal from the
   freshly pinned source and amends it into that commit. This step also runs
   when the rev is unchanged, repairing a stale floor on the next sweep. A
   package exposing `passthru.fixPythonDependencies` (`mkPythonDependencyFix`)
   likewise bumps its Python dependency sidecars to the newest stable release
   its `pyproject.toml` at the pinned rev allows, so the pin moves in the same
   target rather than on a separate branch.
7. `nix-update --version skip` runs to update dependency hashes (cargo, pnpm,
   vendor, etc.). If changes occur, they amend into the existing commit.

If the rev is unchanged, source/hash replacement is skipped but the Go-floor
fixer and nix-update still run. The target reports NO UPDATES only when neither
finds drift.

**Why the resolver is deterministic.** Step 2 replaced an earlier
`grep -rl "<repo-basename>" | head -1`, which matched any overlay merely naming
the basename (e.g. `effect-mcp.nix`'s "Mirrors context7-mcp.nix." comment) and
raced on `head -1`'s early pipe close. On 2026-07-15 that wrote context7's HEAD
rev into effect-mcp's `tim-smart/effect-mcp` fetch block, pinning a nonexistent
commit → source 404 → red CI (and silently froze packages whose mis-resolved
file had no `rev`, e.g. mcp-proxy). The `checks.update-targets-parity` flake
check now asserts every main-tracking target resolves to exactly one overlay
carrying an inline rev AND that its declared `file` matches that resolver
output, so the class fails at PR time rather than mid-pipeline.

### Hashes come from the update tooling

CI's update pipeline is the default producer of every hash; running the update
script locally to derive one is also fine. Seeding or editing a hash by hand
needs a reason worth reading. A patch for a future upstream version never ships
ahead of that version's update.

- When the pipeline cannot produce the hash (a stacked branch it never runs on,
  a dependency not yet on `main`, a held-back update, or a case you have not met
  before), bring the operator, before running anything heavy:
  - why CI automation cannot produce it, and why it cannot run locally if not;
  - what you propose instead, and its local build time, memory and disk.
- Validate a delegate's claim about any of these before it reaches the operator.
  The operator approves or vetoes; nothing is recorded afterward.

### config.update.targets (single source of truth)

The per-package update config lives in `config.update.targets`, an option-merged
registry every package contributes a row to. It replaced the flat, top-level
`config/update-matrix.nix`, which was dissolved.

- **`lib/update.nix`** — a plain module declaring `options.update.targets`, an
  `attrsOf (submodule { file; flags; git; })`, plus the sibling
  `options.update.excludePatterns`. `file` is a repo-relative POSIX path STRING
  (never a Nix path literal), `null` for binary packages; `git` is the upstream
  URL for main-tracking rev-bump, `null` for binary packages. For the reference
  submodule shape, read the sibling registry in `lib/fragments-registry.nix`,
  which uses the same `attrsOf (submodule …)` shape and separates option
  declarations from contributions. Owner registries and workspace policy now
  compose through `lib/facets/registry.nix`; see `docs/repository-layout.md` for
  the settled ownership boundary.
- **`config/update-targets.nix`** — workspace exclusion policy only.
- **`packages/<owner>/registry.nix`** — each owner contributes its update rows.
  `file = repoPath ./packages/<namespace>/<package>/package.nix` derives the
  mutable repository-relative path from the module's actual location. Binary
  rows use `--use-update-script`, with `--override-filename` when needed.
  nix-update runs the first element of `updateScript` as argv[0], so it must be
  an executable FILE: a `writeShellApplication` output is a directory and needs
  `lib.getExe`. `checks.update-script-executable` realizes argv[0] for every row
  present on the checking system and fails on a non-executable one (an absent
  row is listed, not silently skipped). nix-update first evaluates the target
  through its own `nix_update/eval.nix` with `--strict`, forcing fields a build
  never reads, such as `meta.changelog`; `checks.update-target-meta-eval` runs
  that same file from the pinned `nix-update` input over every target, so a
  field that throws (gh's `src.tag`, 2026-10) fails CI rather than the sweep.
  Multiple roles sharing a source have one update target; Python source slices
  can declare `passthru.updateSource` so completeness follows their common pin.
  Derive counts from `nix eval --json .#.updateTargets`; the sweep also includes
  root input targets, so that count is not the sweep's PR ceiling.
- **`.#.updateTargets`** — selected from `lib/facets/repository.nix`'s native
  module evaluation. It merges discovered owner registries with workspace policy
  ; ownership validation rejects competing package keys before priorities can
  hide them. `excludePatterns` remains available to the completeness check
  through the same result.
- **Consumers** — `update-matrix.py` reads `updateTargets` for the CI matrix and
  passes `flags` and `git` to `update-pkg.sh` positionally; `update-pkg.sh`
  reads `.#.updateTargets.<name>.file` for the rev-bump target.
- **`checks/packaging/update-targets-parity.nix`** — the permanent bidirectional
  CI gate for target completeness and recipe resolution (the former
  `overlay-target-resolution.nix` folded into it). Packages → targets: every
  versioned flake package must have a same-name row, share a derivation, source,
  or update script with a targeted package, declare an existing flake input
  through `passthru.updateFlakeInput`, carry a non-empty
  `passthru.updateTargetExempt` reason, or match an explicit `excludePatterns`
  exemption. The first CI run proved the reverse direction by finding two
  previously unrecorded cases: `git-branchless` is owned by its flake input.
  (The other historical exemption, the repository-local `kiro-memory-distiller`,
  was removed on 2026-09-01 — the shape it illustrated, an in-repo package with
  no upstream release to sweep, has no current instance.) Targets → overlays:
  every main-tracking target (with a `git` URL) must declare a non-null `file`
  equal to `resolve_recipe_file(<git>, overlays, packages)`, and the resolved
  overlay must carry an inline 40-hex `rev`. A positive control removes the
  real, uniquely sourced `context7-mcp` row in memory and requires that its
  package become uncovered; this proves the reverse direction can fail without
  mutating the registry on disk.

### Report format

Every target writes exactly one line to `.update-report.txt`:

- `UPDATED: <name> | <version-detail>` — successfully updated.
- `NO UPDATES: <name>` — already at latest.
- `HELD BACK: <name> | <version-detail> (<reason>)` — the update was found but
  could not be WRITTEN: the lock update failed, a hash could not be derived, the
  formatter errored, devenv shell entry failed, or the commit failed. A failing
  BUILD is deliberately not on this list — see "What holds a target back" below.

### What holds a target back

Hold back when the PR cannot be written. The `devenv` input also requires
successful shell entry after passing package verification.

| Failure                             | PR writable?                                  | Outcome                             |
| ----------------------------------- | --------------------------------------------- | ----------------------------------- |
| `nix flake update` fails            | no — no lock to commit                        | `HELD BACK`                         |
| source prefetch is incomplete       | no — source hash/markers are unresolved       | `HELD BACK`                         |
| a dependency hash cannot be derived | no — the PR needs a value that does not exist | `HELD BACK`                         |
| verifier setup cannot start         | no — validation never ran                     | `HELD BACK`                         |
| verifier result coverage incomplete | no — validation may have terminated early     | `HELD BACK`                         |
| formatter errors                    | no — tree left non-canonical                  | `HELD BACK`                         |
| devenv shell entry fails            | shell-entry preparation requirement failed    | `HELD BACK`                         |
| `git add` / `git commit` fails      | no                                            | `HELD BACK`                         |
| everything written, build fails     | **yes**                                       | `UPDATED` — red PR, then a red lane |

The last row is the whole point. A bump whose hashes all resolved is a complete,
committable change; that it does not build is a fact about the code, and the six
required checks on the PR are what report it. Withholding the PR there converts
a visible red check into an invisible line in a sweep log.

Publishing it is not the same as calling it green, though. The target calls
`record_verify_failure` (`update-common.sh`), which writes the failed attributes
to `.update-logs/verify-failed-<name>.txt`; `update-matrix.py prepare` copies
them into the receipt as `verifyFailed`. The worker then publishes and arms
auto-merge as usual, uploads its receipt, and only then runs
`update-matrix.py verdict`, which fails the lane with an `::error::` naming the
target, the failed attributes and the PR, but only when this run proposed
something new: a new PR, or an existing PR whose patch changed
(`new_id != old_id`, the patch-id comparison in `update-publish.sh`). When the
PR already proposes this exact patch -- a rebase-only refresh after `main`
moved, or no push at all -- the publisher records that as the lane's `skip`, and
the verdict is a `::notice::` naming the PR. Otherwise every push to `main`
would turn the same known-red PR into a red lane again. Other lanes keep running
(`fail-fast: false`) and `cleanup` still collects every receipt. A sweep with a
red-build PR is therefore red, where it used to stay green behind a
`::warning::`.

Only input lanes verify; package lanes leave the build to native PR CI, so they
never record a failure.

**The bot touches an `update/*` branch -- push, PR title edit, auto-merge change
-- only while origin's live head is exactly the SHA it expects as its own last
push.** This is Renovate's modified-branch rule, and the reason is practical: a
failing update usually needs an outside fix, and that fix can take more than a
day. `update-publish.sh` decides it in one gate, `bot_owns`, which reads origin
with `git ls-remote`, never GitHub's API. Before this run pushes, the expected
head is the job's checked-out head, which must also carry only commits the bot
both authored and committed and be credited by GitHub to the App's push. After
this run's own push, it is the head it pushed.

Anything else leaves the branch and PR untouched and SKIPS the lane, even when
build verification failed:

- non-bot commits on the branch, or a head GitHub does not credit to the App;
- origin moved off the expected head, to anyone's commits, including a
  `--force-with-lease` rejected because it moved;
- push-activity lag, or a PR GitHub shows with another repository, base, author,
  head branch or head SHA;
- a human closed a PR that proposed the identical patch, or the open PR is not
  the App's or targets another base.

A skip writes the reason to the lane's `skip` with a `::notice::` (green, never
escalated) and keeps the branch touched so cleanup keeps its PR. Only a human
edit -- a head carrying commits the bot did not both author and commit -- also
gets ONE PR comment per head SHA, deduped by a marker holding the SHA in the
bot's own comments. The comment says the branch changed since the bot last
updated it, so the bot leaves it alone until the branch is deleted; merging
deletes it. Lag, a missing activity row and another bot push get the notice
alone. There are no re-read loops: at four sweeps a day the next sweep gets it.

**Where a fix for a red update PR goes depends on which versions need it.** Put
a fix that only makes sense for the new upstream version on the existing
`update/*` branch with the bump, as a human/LLM commit. Rejudging Kimchi
surface-judgment evidence for that release, or changing a fixture because that
release removed a setting or option, belongs there. The resulting `bot_owns`
freeze is expected.

Put a fix that applies to current and future versions in a separate PR against
`main`: for example, enhancing an extractor with a generic version pattern
rather than a literal new model name, or correcting a bug on main that no
earlier version happened to hit. Do not copy the bump into a superseding PR:
that duplicates the bot's PR. Do not put version-specific fixes on main: they
encode behavior its pin does not have, such as dropping test coverage for an
option main still ships.

Red is only for a NEW PR or a changed patch whose verification failed, and for
genuine errors: origin unreadable by `git ls-remote`, malformed metadata, an
auto-merge event that cannot be classified, a failed `gh pr view`, a
`gh pr create` failure, or a push that failed while origin did not move.
`update-github.py push` exits 2 for "not the App's push" and 1 for an exception,
so an API failure is never reported as someone else's edit. A skip found while
ARMING comes after this run already pushed and edited the PR; it stops only the
arming and undoes nothing. A failed enable's rollback disables auto-merge only
when the App owns the request, so it never clears one a human enabled.

A human close holds only the exact patch it saw; a newer upstream version is a
different diff and is proposed again.

Hold-backs publish no new PR and are unchanged: the first one warns and stays
green, and `Escalate repeated hold-backs` fails `cleanup` on the second
consecutive sweep (see `ci-update-workflow.md`). The hold-back path reads
origin's live head through the same gate; a branch that is not the bot's own
last push is a skip and never counts.

**Errexit must stay ARMED inside a target body, and that is a property of the
SHAPE.** Bash disables `errexit` for any command whose status it tests — an `if`
or `while` condition, a `!` negation, or the left operand of `||`/`&&` — and
that suppression reaches inside a subshell and overrides a `set -e` written
there. `( … ) || rc=$?` is not a fix either; the `||` puts the subshell back in
a tested context. Only a standalone subshell works:

```bash
target_rc=0
set +e
(
  set -euETo pipefail
  shopt -s inherit_errexit 2>/dev/null || :
  …
)
target_rc=$?
set -e
```

Under the old `if ! ( … ); then` shape every bare command in a target body fell
through to the trailing `git commit`, whose success became the target's status.
A nixpkgs bump whose build verification FAILED therefore shipped as `UPDATED` —
sweep 34351134945 logged exactly that, with zero `HELD BACK:` lines in 12,274
lines of log, and it had been doing so since at least 69c00ef2 (2026-04-13).

`checks/shell/target-subshell-shape.nix` fails the build if the shape regresses,
and carries a positive control so it cannot pass vacuously when a body is
renamed or removed. **That gate is the rule; this paragraph only explains it.**
The rule lived as prose first and was broken twice within two days of being
written, each time caught by a reviewer rather than by a tool — shellcheck has
no diagnostic for it. The explicit `exit` calls still in those bodies are now
belt-and-braces, not the mechanism.

### Key files

| File                                            | Role                                                           |
| ----------------------------------------------- | -------------------------------------------------------------- |
| `checks/packaging/update-script-executable.nix` | Flake check: every `--use-update-script` argv[0] is executable |
| `checks/packaging/update-target-meta-eval.nix`  | Flake check: nix-update's eval.nix forces every target         |
| `checks/packaging/update-targets-parity.nix`    | Flake check: declared `file` == resolver output + inline rev   |
| `config/update-targets.nix`                     | Workspace update exclusions                                    |
| `dev/scripts/resolve-recipe-file.sh`            | Deterministic recipe resolution (fetch-block identity + guard) |
| `dev/scripts/update-common.sh`                  | Shared functions (worktree, version, report, colors)           |
| `dev/scripts/update-init.sh`                    | Pipeline initialization (clean stale state)                    |
| `dev/scripts/update-input.sh`                   | Per-input update script                                        |
| `dev/scripts/update-lock.sh`                    | Per-fixture-flake lock update script                           |
| `dev/scripts/update-pkg.sh`                     | Per-package update script (rev bump + nix-update)              |
| `lib/update.nix`                                | Declares `config.update.targets` (the option declaration)      |
| `packages/<owner>/registry.nix`                 | Owner update targets, source paths, and cache metadata         |
| `.github/workflows/update.yml`                  | CI workflow (Renovate-style per-dependency PRs)                |

### Authenticated Kiro catalog refresh

`kiro-model-catalog` keeps the existing custom update-script lane with a stable
package version. Its script changes committed facts directly, so a changed
catalog is a source update even when the version stays the same. The updater
validates JSON from the pinned unwrapped CLI before replacement and preserves
suggestions on failure. See the catalog contract in
`packages/kiro-model-catalog/docs/model-catalog.md` and the workflow credential
and failure handling in the "Authenticated Kiro catalog refresh" section of
`dev/fragments/pipeline/ci-update-workflow.md`.
