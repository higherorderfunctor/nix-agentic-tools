# CPA Manager Plus 2.x release pin

<!-- cspell:ignore buildinfo trimpath -->

> **Last verified:** 2026-12-31 — `cpamp-hq/cpamp` `releases/latest` redirects
> to `v2.0.3` (commit `bf2cc8ac`), published and not a prerelease; its
> `docs/update-check.md` names the two update indexes; its three Go modules
> declare `go 1.26.12` and the updater writes their pins to `sources-v2.json`;
> nothing in `apps/` outside tests reads Go build metadata.

## Release selection

`versionCheck` in `lib/release.nix` prints the version of the latest stable 2.x
release of `cpamp-hq/cpamp` and refuses everything else. It is written as a
`mkUpdateScript` version command. It reads the tag that GitHub's
`releases/latest` redirect names, then two filters judge it:

- `stableVersion` accepts exactly one `v2.x.y` tag and prints `2.x.y`. It
  refuses a release candidate, another major, a tag without the `v` prefix,
  several tags and no tag.
- `publishedAt` accepts that tag's GitHub release object only when `draft` and
  `prerelease` are present and false and `published_at` is a UTC date-time.

GitHub keeps drafts and prereleases out of "latest", but upstream also tags
release candidates and 1.x patches, and a moved repository can change what
"latest" names. A refusal prints the refused tag and the reason on stderr and
exits non-zero; a network failure keeps curl's status. A new major fails closed
because it changes the launch and settings contract the package is written
against; moving to it means changing `releaseMajor` with that work.

Upstream's `update-index.json` (1.x) and `update-index-v2.json` (2.x) are what a
running Manager reads to offer its own updates, not this package's pin source.

Check the filters and `versionCheck` offline:
`nix build .#checks.x86_64-linux.cpa-manager-plus-release`.

## Candidate build

`lib/candidate.nix` builds `cpamp`, `cpamp-ingress` and `cpamp-launcher` from
the selected 2.x release. The published package exposes them as its passthru
`cpamp`, `cpampIngress` and `cpampLauncher`; they stay private because the facet
scanner publishes every leaf under `packages/`, and the published package stays
on 1.x until the 2.x line is promoted.

Only the update script writes `sources-v2.json`. To bump, build
`.#ciPackages.x86_64-linux.cpa-manager-plus.passthru.cpamp.updateScript` and run
it twice from a worktree; the second pass must change nothing.

The binaries are never wrapped or symlinked: the user-mode launcher executes
only a regular, non-symlink file (upstream's `resolveUserExecutable`). The
candidate runs none of upstream's `go test`: running the binaries in user mode
is its verification until the promotion selects the upstream test set.

The binaries keep buildGoModule's default `-trimpath`, unlike upstream's `cpamp`
build, because only upstream's release checks (`go version -m` in its
`Dockerfile` and `bin/release/verify-embedded-candidate.py`) read the `-ldflags`
it drops from the build metadata: at v2.0.3 nothing outside tests under `apps/`
calls `debug.ReadBuildInfo` or imports `debug/buildinfo`, and the reported
version comes from the `-X` stamp, which stays.
