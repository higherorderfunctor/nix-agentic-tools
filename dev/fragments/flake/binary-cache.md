## Binary Cache Maintenance

> **Last verified:** 2026-12-15 — main pins reference each system's public
> inventory; at most four check bundles share the evaluator manifest version and
> prefetch every installable before building with `--keep-going`; `checks-eval`
> fails when it has jobs but no manifest version.

When adding or removing flake inputs, check whether the input has a public
Cachix cache. If so, add it to:

- `flake.nix` `nixConfig.extra-substituters` and
  `nixConfig.extra-trusted-public-keys`
- `devenv.nix` `cachix.pull`

Current public consumer cache: `nix-agentic-tools`. Consumers must add it
themselves: Nix ignores a flake's `nixConfig` substituters for users who are not
trusted. README's snippet reads the substituter and key from `flake.nix`
`nixConfig` (`natCache` in `dev/generate.nix`), so change them there only. The
`follows` pattern for nixpkgs is intentional — do not remove it to chase
upstream cache hits unless the input provides pre-built binaries independent of
nixpkgs.

Semble is built on this flake's nixpkgs, alongside its three vendored Python
dependencies. The authenticated package matrix publishes those builds through
the Cachix daemon, so consumers need only the project cache and cache.nixos.org.

Extra Semble grammars already in nixpkgs remain direct consumer-owned
`pkgs.tree-sitter-grammars` inputs. Do not re-export them from this flake:
Cachix's nixpkgs follow already supplies those store paths. A future custom
grammar absent from nixpkgs must be exposed as a flake package so the
authenticated package matrix publishes it. The published Semble build always
includes the runtime-config patches. Consumer grammar, mapping and model
selections rebuild only store JSON and a bin-only launcher. The
`module-semble-extra-grammars-load` flake check parses real AWK and jq samples
with that variant's runtime config and exercises mapped-file discovery and
language selection.

This is separate from `devenv test` closure policy. `dev/ai.nix` retains
`ai.programs.semble.install = !isCI`. With Semble enabled, diagnostic mode skips
the package while selected supported runtimes keep CLI guidance. See
`dev/fragments/pipeline/generation-architecture.md` for repository runtime
opt-ins. The flake check above validates the package independently of shell
opt-ins.

### Main pins in Cachix

Cachix evicts unpinned paths once the account is over its storage limit. On a
push to main, after `publish-hestia` and `build-packages` have pushed,
`ci.yml`'s `cachix-main-pins` job (`dev/scripts/cachix-main.py`) pins what main
ships: one text manifest per system, `main-x86_64-linux` and
`main-aarch64-darwin`, each with `--keep-revisions 1`. A new revision replaces
the old one, so paths only the superseded revision held age out.

A manifest's direct references are that system's public package outputs, Linux
Hestia (`ci-hestia`) and every fixed-output input of their build graphs, which
includes every `mkSnapshot` document. The packages are the ones `build-packages`
plans; a path matching the caches' `pushFilter` (Kiro CLI, CodeQL) is dropped,
because the cache never held it. The job substitutes every path first, so an
evicted or unpublished path fails the job instead of leaving a pin that retains
nothing. It writes the manifest with `builtins.toFile` over `builtins.storePath`
strings, because a plain text store add records no references, and fails unless
`nix-store --query --references` of the manifest equals the inventory.

Pins advance only while `origin/main` still equals the run's SHA, and the job's
concurrency group keeps runs from overlapping. `cachix push` skips paths the
cache or its upstreams already hold, and cache.nixos.org paths stay external, so
pinning adds no storage: it only stops eviction of what the shards pushed.

Nothing is pushed or pinned unless the repository variable
`CACHIX_MAIN_PINS_WRITE` is exactly `true`; a preview run prints what it would
pin. To enable writes:

1. Read one full preview on main. It downloads every pinned closure onto the
   runner, so check runner disk use and cache headroom (the account was at 51/50
   GiB).
2. Prove once that the token can pin: in a trusted manual job, POST
   `{"name":"pin-permission-probe","storePath":"<cached public path>","artifacts":[],"keep":{"tag":"Days","contents":1}}`
   to `https://app.cachix.org/api/v1/cache/nix-agentic-tools/pin` with the
   masked token as Bearer auth, never on a command line, then compare
   `cachix pins get`. A push or an anonymous read proves nothing about pin
   rights; on 401 or 403 stay in preview.
3. Set `CACHIX_MAIN_PINS_WRITE=true`, then confirm both pins and that the next
   revision replaces the old one.

### CI-only check cache

The Linux `test` job installs `.github/actions/check-cache` before warming IFD
sources and still runs `nix flake check`. The helper pins Hestia's action to
v3.1.0 and supplies `ciHestia`, built from that release with a local manifest
scope patch. `dev/scripts/test-ci-cache.py` requires the action and matrix pins
to match the binary's source SHA and version. Supplying `binary:` skips the
action's release attestation; the source hash and in-repo build pin its bytes.
Its post-build hook retains check outputs and runtime closures in GitHub Actions
cache, independently of public Cachix publication. The signature filter excludes
only `cache.nixos.org-1` and `nix-agentic-tools.cachix.org-1`; retaining
devenv-signed paths is intentional. This private Actions cache deliberately
holds the CodeQL engine a check builds (packages/codeql): that is CI-internal
storage, not distribution under the GitHub CodeQL Terms. The engines' guards
(the Cachix `pushFilter`, ci-packages.py's exclusion and the `test` job's
narinfo tripwire) target public publication only.

`publish-hestia` builds `ciHestia` before the test and check evaluator jobs. Its
credentialed Cachix action publishes the Rust binary and keeps the
`pushFilter: kiro-cli|codeql` exclusion. The package shards exclude `ci-hestia`
because that early job owns its build. Jobs obtain the binary from the project
Cachix cache, configured before `check-cache`; the daily GC job also enables
that read-only substituter. On a cold main or same-repository PR run, the early
job pays one Rust build before cache consumers start. Fork PRs have no
publication token, so their test job builds the binary locally if it is absent
from Cachix.

Overlay parity imports the ordinary `nixpkgs-stable` flake source directly.
Unlike devenv's patched nixpkgs output, it requires no evaluation-time source
build or explicit Hestia registration. Nix fetches the locked input normally;
its packages use the existing `cache.nixos.org` substituter. This does not
establish a warm-cache result for evaluation-only sources.

Cold or changed inputs, eviction, and inaccessible GitHub cache scopes still
require upstream substitution or a local build. The default branch continues to
read and write `m3#N`. Other refs read its newest entry plus their own `m3pr#N`
entry and write only `m3pr#N`. GitHub's PR-first lookup can shadow an identical
prefix, so the distinct prefixes make new reads unambiguous. Refs that already
hold PR-scoped `m3#` entries keep loading those as their base until every such
entry is deleted; the orchestrator performs a one-time deletion after merge. The
merged view takes main's path and pack entries where present, keeps PR-only
entries, and merges roots with Hestia's upstream rule. For differing chunk
locations only, family loads check main's pack: live main still wins regardless
of repack counters; if main's pack is absent and own's is live, own wins. Equal
own-index published refreshes preserve those resolved locations over stale
repack counters. Reservation and wait indices count only the own family.

Drains check packs used by existing paths they would skip and chunk locations
they would reuse for newly prepared paths, through Twirp and a one-byte blob
read. Dedup does not scan unrelated manifest packs; family conflicts use the
checks above. Results are memoized within the drain. One lookup miss is
insufficient: absence requires two responses indicating a miss or blob 404,
separated by 100 ms. Other errors propagate after normal URL refresh/retry.
Known-missing locations and their dependent paths are pruned from working and
commit snapshots before merging fresh uploads, so old repack counters cannot
defeat those repairs. This applies to evaluator registration and worker drains
without relying on background verification, which runs after manifest readiness.
A later family load preserves the repaired own location while main remains
stale, and closure export can read those packs. These are checks at the time of
reuse/load, not a guarantee against subsequent eviction or locations introduced
by concurrent writers after the checks.

GC cleanup retains the highest numeric index per ref in each of `m3#` and
`m3pr#`, restricted to Hestia's cache version namespace. Superseded entries are
deleted by cache ID, since key deletion spans refs and namespaces. In both
families, an older entry is deleted only when the next-higher index in the same
family, ref and version namespace has a known creation time older than `min_age`
(one hour by default). An unknown successor creation time or missing identity
keeps the entry. A fresh higher index, including a REST-visible reservation not
yet finalized, keeps its predecessor. Cleanup runs before planning and
repacking, so slow pack work cannot starve metadata reclamation or force
planning to download the entire manifest backlog. It preserves heads and
measures reader grace from the successor's creation; planning and commit reload
their inputs. Dry runs never delete.

Pack handling still runs on the default branch, whose token cannot read
PR-scoped caches: packs only a PR references remain orphans to upstream GC and
are deleted after `min_age`; the next PR run re-uploads only paths it has
locally and supplies to the drain (including expanded local dependencies),
through the healing above. Unrelated missing paths are not reconstructed. That
was already true of PR-scoped `m3#` manifests before this patch. The daemon logs
both loaded keys. Fork PRs explicitly use read-only mode. They can restore
accessible entries or fall back upstream without needing cache write access. No
live warm-cache result or speedup is established by local validation.
`hestia-gc.yml` runs daily on the default branch with the helper in read-only
mode and `actions: write` for garbage collection, limiting stale roots and packs
within GitHub's shared cache quota. It has no explicit job timeout, matching
upstream's GC workflow: repacking and the one-second REST mutation spacing can
exceed 15 minutes. Garbage collection does not prevent GitHub's own expiry or
LRU eviction. This cache carries no Cachix publishing token.

The `checks-eval` job registers every evaluated `.drv` closure in the same cache
and verifies the original Hestia rows before bundling them into at most four
workers balanced by installable count. Plans with multiple OS labels fail. Its
workers pass the eval job's `manifest-version` through the helper's
`wait-manifest-version` input and run `hestia prefetch` before building: with
`filter-drv-closures`, the public references are omitted from the closure and
prefetch prepares them. Prefetch accepts the concatenated `<drvPath>^*`
arguments from all groups in a bundle; the manifest version covers the whole
evaluation. Each worker builds with `--keep-going` so a failing group does not
prevent the other groups from building. Only `checks-eval` registers those
closures. Hestia's matrix treats a failed registration, drain or drain timeout
as non-fatal and reports `manifest-version` 0, so `checks-eval` fails when the
plan has jobs and the version is 0. Without that, the workers start against a
manifest that lacks their closures and fail at prefetch with a 404. A successful
drain reports 0 only when every registered path was filtered as
upstream-published, which a plan with jobs cannot produce. When GitHub evicts a
pack holding one, the worker's prefetch fails with
`error decoding response body`, the hestia daemon log in the job's post step
shows `pack … is not in the cache (evicted?)`, and re-running the failed worker
hits the same stale manifest every time. Re-run all jobs so `checks-eval`
registers the closures again; the worker's error annotation says so. Fork PRs
skip that matrix, since a read-only cache cannot register the closures the
workers need.
