# CPA Manager Plus 2.x Linux user-mode launcher

<!-- cspell:ignore GOGC GOMEMLIMIT -->

> **Last verified:** 2026-12-31 — read at `cpamp-hq/cpamp` `v2.0.3` (commit
> `bf2cc8ac`): the launcher's `user_external_mode.go`, the Manager's config
> loader, the Fresh health and Ingress control tests.

`cpamp-launcher --mode=native-user --home=<dir>` (upstream's
`linux-user-external`, since v2.0.2) runs the Manager `cpamp` and the Ingress
`cpamp-ingress` as the calling Linux user for an External CPA it never starts.
It refuses euid 0, installs no binaries and records no slots.

`<home>/.cpamp-user-mode.json` decides the instance. It must be a 0600 regular
file owned by the caller, opened without following a symlink, with no unknown
field, `deployment_mode` `user-external`, the caller's `owner_uid` and
`owner_gid`, loopback `manager_addr` and `ingress_control_addr`, and three
distinct ports. A set `CPAMP_RUNTIME_*`, `CPAMP_LAUNCHER_CONTROL_URL` or
`CPAMP_LAUNCHER_TOKEN_FILE` is refused.
`cpamp-launcher user-config-check --home=<dir>` runs the same validation alone.
A start needs the data directory that `cpamp initialize` fills.

The launcher binds the Manager and control listeners and hands each child its
own as file descriptor 3. A child receives only PATH, HOME, TMPDIR, TZ, LANG,
LC_ALL, the SSL certificate and proxy variables, GOMEMLIMIT and GOGC from the
caller, plus its own addresses and control token file; the Manager also gets
`CPAMP_DEPLOYMENT_PROFILE=linux-user-external` and the Ingress
`CPAMP_INGRESS_DISABLE_GATEWAY=1`. No `CPAMP_CONFIG` reaches the Manager: it
looks for `config.json` beside its store executable, finds none and, with
`CPAMP_DATA_DIR` set, creates none. `CPAMP_MANAGER_BIN` and `CPAMP_INGRESS_BIN`
name the binaries, which must be regular non-symlink files.

`run/launcher.ready` appears once the Manager answers `/health` and its
Bootstrap discovery and the Ingress `/health` and the token-gated
`GET /internal/routing/fresh`. SIGTERM drains the Ingress, stops both children,
exits 0 and removes the pid, ready, drain and token files. Each child's pid file
holds `pid=`, `start=`, `binary=` and `command=` lines; the launcher fills
`start=` and `command=` by running `ps` from its own PATH, so a PATH without
procps leaves them empty rather than failing.

`checks.<system>.cpa-manager-plus-user-mode`, on each Linux system, pins this
with the candidate binaries, after `initialize` and before the setup claim: the
refusal table, the launcher's only children, the Fresh health body, the 404
retired Manager route, the fail-closed 503 for a browser opening
`/management.html` (the candidate embeds no Full Web build yet, so there is no
Bootstrap UI to redirect to), the control endpoint's 401 and 200, the child
environments, no `bin` or `slot-state.json`, a clean stop and a restart. It
binds no CPA and cannot exercise the root refusal; on a root builder it fails.
