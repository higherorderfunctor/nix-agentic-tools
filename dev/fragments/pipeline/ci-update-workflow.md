## CI Update Workflow

> **Last verified:** 2026-11-25 — the Darwin evaluation job also checks uncached
> fixed outputs outside the native package build graph.
>
> **Settled — do not relitigate.** Run `34710827449` timed out before the
> package-layout refactor. The same oxlint derivation appeared before and after
> it. Reports advanced from 39 to 48 across the failed sweeps; the unchanged
> rerun of `34729241702` finished preparation in 6m53s with cache hits. These
> failures involved cold compilation and an expired publishing token, not a
> demonstrated layout-induced cache invalidation.
>
> **Settled — do not relitigate.** Taking the first entry of a
> `status=completed` scheduled-run listing as the escalation predecessor failed:
> GitHub served a weeks-old snapshot headed by run `33844722138` (2026-09-04),
> so every hold-back read as a first offense.
>
> Full lineage:
> `git show ff610ca0:dev/fragments/pipeline/ci-update-workflow.md`.

### Independent preparation and publication

`update.yml` runs four times daily and supports `workflow_dispatch`. Discovery
pins one `main` SHA, reads root inputs from `flake.lock`, and evaluates the
owner registry's `.#.updateTargets`. The leading dot makes the attribute path
absolute: Nix skips its package namespace lookup, whose unfree filtering can
force source-derived versions through `meta.position` and `checkedBy`. Keep
`allow-import-from-derivation = false` on discovery.
`checks.update-discovery-ifd-free` runs the actual workflow step against the
real registry with deliberately cold IFD package namespaces, and verifies the
resulting matrix. Every input and package becomes one Linux matrix worker, with
eight concurrent workers and `fail-fast: false`. Workers share no state, so the
registry declares no cross-target ordering.

Each worker runs `update-input.sh`, `update-pkg.sh` or `update-lock.sh` in an
ephemeral worktree and publishes its own `update/<name>` branch. A slow or
failed worker cannot discard other workers' completed PRs. Branch names remain
stable, existing PRs are reused, and every sweep rebuilds bot changes on the
pinned main base.

**A PR must already contain its locks, source and dependency hashes, and
formatting. PR CI regenerates extracted facts and commits changes to
same-repository PR branches.** Package workers do not build the package. Input
workers retain build verification and its hash-repair pass because those repairs
can mutate the prepared branch. After successful package verification, the
`devenv` input alone must also enter its updated shell with the installed CLI
(`devenv --no-tui shell true`); failure holds the bump back. This runs inside
the existing preparation deadline. The shell's closure holds the patched Kiro,
which `pushFilter` does not catch inside a closure, so the `devenv` lane sets
`skipPush`. The `kiro-model-catalog` lane runs the unwrapped CLI for its
authenticated refresh and uses the same boundary because an unfiltered updater
root can pull Kiro dependencies into its push closure. A writable update may
open with failing build checks; an incomplete update is held back and its
existing PR is preserved. A worker whose build verification failed still
publishes and arms auto-merge, uploads its receipt, and then fails in
`Fail on failed build verification` (`update-matrix.py verdict`) with an
`::error::` naming the target, failed attributes and PR -- when that PR is new
or its patch changed. A PR that already proposed the same patch, and a branch
that is not the bot's own last push, are skips: a `::notice::`, and the lane
stays green. The required checks keep auto-merge from landing a red PR.

`update-matrix.py` requires a normal target return and exactly one final report
before permitting publication. An early rev/source commit alone proves nothing:
main-tracking packages create it before refreshing dependency hashes. A timeout
must therefore never publish that worker's partial branch. Completed siblings
publish independently; no `always()` publication of an interrupted worker is
needed. The verification verdict also requires successful preparation: a failed
or timed-out preparation never writes `prepared.json`. With that record
available, the verdict still runs if publication or auto-merge arming fails,
unless the sweep was cancelled. Diagnostics still upload on failure or
cancellation.

Each worker has a 120-minute job ceiling, with preparation and setup sharing 105
minutes from its first step. The remaining budget is reserved for publishing and
cache finalization. CI sets one build and one evaluator per runner, with a 4 GiB
evaluator ceiling and all native compiler cores. The common script's optional
evaluator caps only reduce its existing resource bounds. Rust release profiles,
fat LTO, and binary performance settings do not change.

### Authentication and experimental dispatches

Preparation uses the job's read-only `GITHUB_TOKEN` for upstream rate limits.
The workflow-level permission declaration grants repository contents read and no
pull-request write access; branch and PR mutations require the separately minted
App token. App installation tokens expire after one hour: minting one at startup
caused both public-upstream Git authentication errors and failed PR publication
in the original long sweeps. Every worker now mints its App token immediately
before publishing and runs `gh auth setup-git`. Both checkouts disable persisted
credentials so an old Authorization header cannot override the fresh helper.
App-authored PRs trigger CI automatically; using the default workflow token for
publication can require manual approval.

Automation is checked out into `automation/` from the selected workflow ref. The
repository being updated is a separate `source/` checkout of discovery's pinned
**main** SHA. Scripts run from automation with source as their working
directory. Dispatching an experimental workflow therefore cannot carry the
workflow rework itself into an auto-merging dependency PR.

All workflow refs share the same concurrency group as scheduled main sweeps
because they publish the same `update/*` branches. A newer scheduled or manual
Update run cancels the older run. Main and PR CI use a separate group per ref;
they neither wait for nor cancel Update. Merges during a sweep do not change its
pinned base or remaining target roster. The optional comma-separated `targets`
dispatch input selects a bounded subset and disables stale cleanup. The warm-IFD
and bot-identity actions accept the source checkout path explicitly; composite
actions do not inherit the workflow's run working directory.

### Renovate-style branch and cleanup protections

**The contract: the bot touches an `update/*` branch -- push, PR title edit,
auto-merge change -- only while origin's live head is exactly the SHA it expects
as its own last push.** `bot_owns` in `update-publish.sh` is that one gate. It
reads origin with `git ls-remote`, never GitHub's API. Before this run pushes,
the expected head is the one the job checked out, and that head must also carry
only commits the bot both authored and committed (a human amend can keep the bot
author) and be credited by GitHub's repository activity to the App as pusher
(`update-github.py push`), because commit identities are freely chosen. After
this run's own push, the expected head is the one it pushed.

Anything else is a skip, never red, even when build verification failed: non-bot
commits, a head GitHub does not credit to the App or has no activity row for
yet, origin moved to anyone's commits (other bot commits included), a lease
rejected because origin moved, or a PR view that disagrees with origin. Each
touches nothing and writes the reason to the receipt's `skip` field with a
`::notice::` (`skip_lane`). Only a human edit -- a head carrying commits the bot
did not both author and commit -- also gets `leave_human_edit`'s ONE comment on
the open PR per head SHA (deduped by a marker carrying the branch and SHA in the
bot's own comments), saying the branch changed since the bot last updated it and
is left alone until it is deleted (merging deletes it). Lag, a missing activity
row and another bot push are a notice alone. There are no re-read loops: at four
sweeps a day the next sweep re-reads, so lag heals itself.
`update-matrix.py verdict` turns `skip` into a notice, and
`Escalate repeated hold-backs` neither counts a skipped hold-back nor treats it
as the previous of two. The same `skip` field records an existing PR whose patch
did not change.

Red is reserved for a NEW PR or a changed patch (`new_id != old_id`) whose
verification failed, and for genuine errors: origin unreadable by
`git ls-remote`, malformed auto-merge metadata, an auto-merge event that cannot
be classified, a failed `gh pr view` (an API exception, not lag), a
`gh pr create` failure, or a push that failed while origin did not move.
`update-github.py push` exits 2 for "not the App's push" (a skip) and 1 for an
exception (an error), so an API failure is never read as someone else's edit.

`update-publish.sh` compares stable patch IDs and merge bases. It skips a push
only when the patch is identical, the remote branch already uses the current
base, and the PR is not conflicting. A behind-base or conflicting bot branch is
rebuilt and pushed. Unchanged and left PRs remain recorded as touched.

Only same-repository App-authored PRs may be edited or armed. Open PR discovery
spans every base: a PR targeting a branch other than `main`, or a human-owned PR
on the internal branch, skips the lane and leaves the shared stable branch. Fork
PRs with the same branch name are ignored. The push's force-with-lease is the
head the gate accepted (empty when the branch was absent).

Before any existing App PR can be re-armed, publication reads its latest
auto-merge timeline event. An explicit human disable is retained through a safe
behind-base branch refresh and title edit; only the re-arm is skipped. An
automatic disable with a GitHub reason, a bot disable, or a PR that has never
been armed can still self-heal, and ordinary comments and reviews that do not
block merging remain allowed. Arming passes the gate again, then reads the PR:
another repository, base, author, head branch or head SHA than expected leaves
the branch. An existing request is retained without an enable attempt. The merge
command receives `--match-head-commit`. When an enable fails, the rollback
disables auto-merge only if the App now owns the request -- auto-merge was off
when the attempt began, so that is this run's own enable; one a human enabled
meanwhile stays.

Before creating an absent open proposal, publication inspects the most recent
closed same-repository App PR for that base and stable head. A bot cleanup close
may be recreated. A human close preserves an equivalent patch, but does not
suppress a materially newer dependency patch. The publisher fetches the closed
PR's immutable `refs/pull/<number>/head` into `FETCH_HEAD` and requires it to
equal the list API's `headRefOid` before comparing patch IDs, so a fresh worker
does not depend on a deleted branch's object remaining reachable. Missing close
metadata, an unavailable pull ref, or an OID mismatch fails closed. A completed
`NO UPDATES` result means no diff from pinned main and returns without
publication; a still-needed unmerged update is reconstructed before the
unchanged-patch comparison. A PR-list, creation, or arming failure fails only
that worker and prevents its successful receipt; other matrix workers continue.
GitHub's squash auto-merge still waits for required checks and unresolved
review-thread rules.

Cleanup starts after every worker reaches a terminal state unless the sweep was
cancelled. An optional diagnostics upload failure after its successful receipt
upload still permits cleanup; the worker failure remains visible in the workflow
result. The `!cancelled()` status guard permits that failure path without
keeping stale cleanup running after a replacement sweep cancels this run.
`update-matrix.py collect` requires exactly one receipt for every discovered
target, all on the pinned base, and writes the complete-sweep sentinel. Missing,
duplicate, or foreign receipts prevent cleanup. Updated and held-back targets
must preserve their branch in the touched list. `update-cleanup.sh` refuses to
close anything without that sentinel.

Stale PRs are closed and their branches deleted only when their author, commit
authors and committers, reviews, issue comments, and inline review-thread
replies are all known bots. The thread scan paginates and preserves a PR if a
nested discussion is truncated. Human or unmapped identities preserve the PR.
Committers require the paginated REST commits endpoint because
`gh pr view --json commits` omits them. Lists that reach an API or CLI cap are
treated as incomplete and cannot authorize deletion. The PR scan explicitly
raises the CLI's default 30-item limit; a mass update must not silently hide
older candidates.

Cleanup closes the PR, rechecks activity, its head, target base, and that it
remains closed, then deletes the observed head with a force lease. A new human
comment or review during closure reopens the PR without deleting the branch. A
changed head, unknown activity, or failed deletion also reopens it. Reopening
gets three bounded attempts; a persistent failure names the closed PR and
preserved branch in the log, lets cleanup examine the remaining candidates, and
leaves the workflow red after the sweep. Bot login forms differ between App and
User API surfaces; keep both forms in the allowlist. Human engagement and commit
protection are separate checks.

### Renovate owns Actions pins

`renovate.json5` hands GitHub Actions `uses:` refs to the Mend-hosted Renovate
app and nothing else; the file's comments say what each option does. Two facts
the file cannot tell you: updates land on one standing grouped branch,
`renovate/github-actions`, refreshed across runs rather than one PR per run, and
the cleanup above only matches `update/*`, so the two never touch each other's
branches.

Hestia is excluded from Renovate's Actions manager. The `ci-hestia` package
target runs one update script that resolves the release tag to a 40-hex commit,
updates its source hash, and moves both `uses:` refs with the recipe. The pin
drift test checks the three references together.

Enabling `sha_pinning_required` is ordered: install the Mend Renovate app, widen
the Hestia allowlist entries to `@*` (`.github/repo-settings.yml`; an exact-SHA
entry makes every bump PR a `startup_failure`), merge Renovate's first pinning
PR, then set `sha_pinning_required`. Dependabot's own update jobs bypass Actions
policy per GitHub's docs; whether CodeQL default setup or Copilot's agent jobs
are exempt is unverified.

### Native package build shards

`ci.yml` distributes every eligible package across two shards per native
platform. New exports enter the sorted round-robin partition automatically. Each
runner builds one derivation at a time using all cores, with a 120-minute
ceiling for a cold shard.

`ci-packages.py` checks every selected evaluation and requires a successful
build or cache hit. Empty, failed, skipped, or incomplete results fail. Coverage
receipts must agree on the package universe and assign every package exactly
once. The existing required `build (x86_64-linux, ubuntu-latest)` and
`build (aarch64-darwin, macos-latest)` contexts check worker outcomes and
complete native coverage. Both fail if any worker fails, including a failure
after receipt upload. The two dedicated `kiro-patched` jobs,
`checks-eval-darwin`, `checks-matrix`, `gitleaks`, `jail-smoke` and `test` are
the other seven required contexts; since 2026-10-14 `checks-matrix` builds every
flake check and `test` only runs the workflow gate scripts. `jail-smoke` builds
`checks.x86_64-linux.ai-jail-live` and runs it on the runner, because bubblewrap
cannot run inside the Nix build sandbox there. The full Devenv Diagnostic
remains manual-only.

Generated documents stay in the flake checks. The Ubuntu `kiro-scope` job
decides whether Kiro validation is needed before the required `kiro-patched`
legs choose runners. Irrelevant legs run on Ubuntu and report success with their
original matrix context names; relevant legs use their native runners. Scope
failure fails both required legs. Push and dispatch events always need
validation. Kiro's scoped native jobs build the extracted-metadata drift check
and packaged KAS checks on both Linux and Darwin. They cover strict vendor patch
selection, native resources, ACP initialization and fresh/stale-cache dispatch
on macOS where the Linux-only flake check cannot; the drift check reads both
platforms' releases on Linux and compares nothing on Darwin. These jobs
explicitly enable and assert the Nix sandbox; Darwin's Nix default does not
provide that guarantee. Patched proprietary Kiro stays in those jobs without
cache publication; every Cachix step holding the token, package matrix and
update workers alike, carries `pushFilter: kiro-cli|codeql`; the second
alternative keeps the CodeQL engines (packages/codeql), whose terms forbid
distribution, out too.

The `plan-extracted-facts` job compares extraction inputs at the merge ref and
immutable base revision (see `dev/fragments/extracted/facts-contract.md`). A
shared `lib/extracted/` change or unavailable base comparison schedules every
selected HEAD owner.

Owners can declare `passthru.extractedSelectionInput` on their package for
inputs that require fact/report regeneration without rebuilding extraction.
`ciExtractedFacts` compares it as the non-system `selectionInput` key alongside
handled derivations; matrices still contain owner names only. Kimchi declares a
fileset of `generate.mjs`, `report.mjs` and `regenerate.sh` under
`packages/kimchi/extract/egress/`, plus
`checks/references/kimchi-egress-report.nix`. Changes to these report generator
inputs select Kimchi, as `scan.mjs` changes already do through its extraction
derivation. Kimchi docs, other owners' files and committed `extracted.json` or
`egress-report.json` changes alone do not change this selection input.

Linux waits for package shards' Cachix finalization but runs even after shard
failure: stale facts must not prevent their own repair. Each owner keeps its
60-minute native budget; Darwin owners run serially to share the four macOS
runners. The Kiro scope gate gates neither producer.

Producers measure the same merge ref as package shards. The collector applies
only regeneration deltas onto the immutable PR head, never whole merge-ref fact
trees: copying those would overwrite unrelated head content. Empty deltas make
no commit even when the branch's facts differ from main; conflicts fail.
Successful owners' deltas publish even after another owner fails, while that
failure still fails the required build context. Cancellation prevents
publication.

One commit per system preserves bot author, committer and App-token push credit
for `update/*` ownership. A concurrent branch move rejects the plain push.
Linux's carry must land before Darwin measures: a Linux publication or failure
skips Darwin in that run. The App push starts fresh CI and cancels the old run,
limiting fact-writing passes to Linux then Darwin regardless of owner count. An
update sweep may drop a CI facts commit and CI records it again; a human or LLM
fix freezes the branch under existing ownership checks.

Kimchi's extraction runs `scan.mjs` on the original pinned Kimchi and pi trees
and the kimchi-bridge tree, and merges commands, dependencies, Go sites and
hosts, spawned executables, path literals and `header.scan` as the `egressScan`
fact. Its delta includes the complete egress report regenerated from
`egressScan`, `network`, `environment`, `resourceDefinitions`, `regionRegistry`
and `requestGuards` through `lib.extracted`, so CI keeps scanner fields fresh
too. After regeneration, the producer builds
`checks.<system>.kimchi-egress-report` before writing the delta patch. A
rejected report stops the owner before artifact upload or commit-back;
`checks.<system>.kimchi-extracted` also gates upload. Fork heads, pushes and
dispatches upload delta artifacts and fail on changed facts; follow the
diagnostic's scratch-directory download and patch commands to avoid GitHub CLI
overwriting checkout files. CI names owner directories; the drift library
chooses the fact file.

The internal `kiro-cli-rollout-canary` patches every feature whose aggregate
vendor state needs a patch and whose measured patchability is true. Its scope
includes `rollout-canary.nix`, `extracted/*`, `extract/*` and the shared facts
library. It stays outside public package discovery and cache-writing shards.

The Cachix action owns shard uploads and its finalization remains part of the
worker outcome. Do not also start nix-fast-build's optional uploader: its
duplicate daemon required forced shutdowns in passing macOS jobs. This is
separate from the old single-user store migration deadlock, which the shared
multi-user Nix installer fixed.

### Linux check cache

The Linux `publish-hestia` job builds and publishes the patched Hestia binary
before the test and check evaluator jobs. The package shards exclude that
CI-only derivation. The `test` job installs the pinned Hestia action with that
binary before IFD warming, then runs the unchanged `nix flake check` entrypoint.
The daily `hestia-gc.yml` job bounds stale CI-only roots and packs. Cache
filters, scope and fallback limitations are documented in
`dev/fragments/flake/binary-cache.md`.

Beside it, three jobs perform eval-once check building; `checks-matrix` is a
required status context. `checks-eval` runs Hestia's matrix subaction over
`.#.ciChecks.x86_64-linux` (one row per `meta.hestia.group`). After verifying
the original plan, it combines uncached groups into at most four bundles,
balancing installable counts and rejecting plans with multiple OS labels.
`checks-build` prefetches each bundle and builds its `<drvPath>^*` installables
with `--keep-going` without flake evaluation, and `checks-matrix` fails on a
failed evaluation or a failed or cancelled worker; an all-cached plan passes.
Hestia keeps nix-eval-jobs' stdout to itself and lists only uncached rows by
their first member, so a wrapper captures the raw rows of that same evaluation.
The plan check requires the evaluated attrs to equal `checks.x86_64-linux` attr
names and the planned drvs to equal the uncached ones.

`ciCheckEvaluator` is nix-eval-jobs with worker GC re-enabled;
`dev/ci-check-evaluator.nix` records why.

### Fixture flake VM test

`service-secret-ordering` builds `checks/service-secret-ordering/flake.nix`, a
dev-only flake with its own lock so home-manager and sops-nix never enter the
root lock that consumers follow. It is not a `checks.*` attribute. It is a
required context and the only verification of the sweep's lock-kind PRs for its
`flake.lock`. A udev rule opens `/dev/kvm` to the Nix build users before the
installer starts the daemon, and `system-features` adds `kvm` and `nixos-test`;
the job asserts both. Its Cachix step holds no token, so it pushes nothing.

### Darwin check evaluation

`checks-eval-darwin` evaluates `checks.aarch64-darwin` explicitly. It is a
required context since 2026-10-18: with the lazy `checks` option nothing else
forces every Darwin check value, so this job is the only place a Linux-only
check leaking onto Darwin fails. It waits for the package shards so it does not
take a macOS runner ahead of them. Both its names step and its drvPath step gate
the job: either failure fails the job. The name list is the per-system baseline
for platform-declared checks. Forcing every drvPath has its own 25-minute
timeout because macOS swaps rather than kills an oversized evaluator. Counts,
peak RSS and wall time go to the log and the step summary; both JSON results and
both `time -l` outputs are uploaded as the `checks-eval-aarch64-darwin`
artifact. First run, 2026-10-18: 997 names in 51 s at 1984 MiB; forcing every
drvPath reached 2928 MiB in 161 s and failed on
`module-glab-keyring-sync-hm-wiring`, a Linux-only assertion no CI leg had
evaluated before. A second run reached 3064 MiB. Linux-only checks now omit
their names on Darwin; a later leak whose evaluation fails on Darwin fails the
drvPath step. This job does not build the checks.

Evaluation instantiates fixed-output derivations without checking the bytes they
will download. The cache gate reuses the check drvPaths and adds the Darwin CI
packages and the Home Manager and devenv consumer fixture. The fixture uses the
same locked Home Manager source as the service-ordering fixture, without a
producer input that downstream consumers would have to lock. The dry-run must
list the fixture-only `home-services` root; otherwise the gate cannot trust the
plan parser.

The gate uses the CI substituters and verifies planned fixed-output builds
outside the `ciPackages` closure and the checks already built by `kiro-patched`.
It skips local-only derivations and the checks' own top-level derivations;
`preferLocalBuild` alone does not exclude a fetcher. The gate disables Nix's
fallback to a local build after a substitute download fails, so that a cache
error cannot turn a download check into a compiler build.

Uncached compiler builds can mean Hydra is still catching up: they are warnings,
not builds. If a fetcher itself requires an uncached build outside the selected
fixed outputs, the gate warns and does not verify its hash. Nix reports hash
mismatches as failures; the step summary records wall time even on failure. This
protects the repository's pin, not consumers on other nixpkgs pins or overlays.

### Name evaluation budget

Both names evaluations, Linux in `checks-eval` and Darwin here, run uncached
with `NIX_SHOW_STATS` written to a file, and `check-eval-budget` fails the job
when `nrFunctionCalls` passes 6,000,000. The count is deterministic per commit,
so it never flakes on runner speed. The strict `checks` option made 54.8 million
calls to list the Linux names; the lazy one makes 2.8 million. The ceiling
catches that class, not one file reading package metadata at name time (3% of
the calls in the measured case). The measurements and the re-measure command
live in the action's description; raise the ceiling only with a new one.

### jail-nix mirror health

The `jail-nix` input tracks a GitHub mirror whose own `mirror.yml` runs two
hours before each sweep, syncs when upstream moved, and then runs upstream's
test suite (`packages/jail-nix/docs/jail-nix.md`). The sweep's `mirror-health`
job reads that workflow's runs with the default token, naming the mirror from
`flake.lock`'s jail-nix node, and fails when:

- no mirror run was created in the last 8 hours. A schedule GitHub disabled
  after 60 days without repository activity shows up here.
- the newest completed run whose `sync` job started did not succeed. A started
  job has steps. A skipped `sync` and one cancelled while queued have none,
  though the jobs API gives both a `started_at`, so neither is evidence either
  way; none in the 100 listed runs passes with a notice.

The listing has no `status=completed` filter, which has served a weeks-old
snapshot (see the settled note above). The job blocks nothing: no job needs it,
and the bump PR still opens. A failed sync stays red until upstream moves again
or its failed jobs are re-run.

### Reports and deliberate manual updates

Each worker uploads its report and preparation logs, plus a separate receipt
only after successful publication. The workflow runs the upstream Copilot SEA,
new pnpm major and patched aihubmix-mcp detectors once per sweep. The temporary
nixpkgs workaround detector is commented out in update.yml while no workaround
is active; re-enabled, it lists each repo workaround with the nixos-unstable
condition that makes it removable, and warns once that holds. They remain
informational warnings and do not open PRs. Derive compared versions from the
repository; stable pnpm detection must use `latest-<N>`, not prerelease
`next-<N>` tags. A local patch against published build output requires human
re-authoring and must not quietly become a swept hash-only update.

For receipt-based diagnosis, retry evidence, and the measured rollout baseline,
read the
[operations guide](https://github.com/higherorderfunctor/nix-agentic-tools/blob/main/docs/update-ci-operations.md).
A green sweep may contain held-back targets, but only once each, unless the
target's branch is not the bot's own last push: the hold-back path reads
origin's live head through the same gate, leaves that branch, and never counts
it. The first sweep that holds a target back warns and stays green; the
`Escalate repeated hold-backs` step fails `cleanup` when the same target is held
back on two consecutive SCHEDULED sweeps. That threshold exists because a
hold-back means no new PR or branch update was written for the attempt, so
branch CI has nothing to judge for it and the condition cannot clear itself. Any
update PR still open on a held-back target is an EARLIER proposal that
publication preserved, not the blocked one. Read receipt statuses before
claiming every update was prepared successfully.

Only the immediate predecessor's receipt is consulted, and only its ABSENCE
makes a first offense. The predecessor is the newest scheduled run created
before this one, read from a listing that includes running sweeps
(`event=schedule&branch=main`, no `status=completed`). The listing must contain
the current scheduled run, and the predecessor must be no older than one
schedule interval plus half an interval, where the interval is derived from the
cron in `update.yml`. A listing that fails either test is re-read with backoff
and then reported as `Update hold-back count unknown`, never as a first sweep.
The step runs under `!cancelled()`, so a failed cleanup step cannot skip it. The
step asks whether the receipt artifact exists before downloading it, because a
failed download alone cannot tell "no receipt" from "receipt we failed to read".
When that listing, the download or the parse still fails after `gh` retries, the
target also fails `cleanup`, titled `Update hold-back count unknown`: counting
it as a first offense would silently reset the counter and turn a repeat green.
Every annotation states which predecessor it compared against and why. Every
failing one quotes a preparation excerpt, or says why none could be read. The
excerpt is the newest nix builder block, or, when nothing was built, the log
tail with traceback frames and the pipeline's own trailer lines removed.

The Python fixture suites exercise package coverage, completion reports, cleanup
receipts, and PR publication against disposable local Git repositories. They run
inside the required `test` job without evaluating or building Nix themselves.

### Authenticated Kiro catalog refresh

Only the `kiro-model-catalog` preparation step receives `KIRO_API_KEY`; PR CI
and offline catalog checks receive no key. A `HELD BACK` result for this target
fails the lane on the first sweep, after publication preserves any existing PR
and uploads its receipt, even if the branch is preserved. Other targets retain
the existing hold-back escalation policy. The catalog contract in
`packages/kiro-model-catalog/docs/model-catalog.md` owns refresh validation and
isolation.
