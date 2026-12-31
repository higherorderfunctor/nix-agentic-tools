# CLIProxyAPI typed settings

> **Last verified:** 2026-12-13 — 1184 config nodes, including the patched
> `access.key-allowlist`, give the settings type through
> `lib/extracted/options.nix`, with refinements and module assertions on the
> allowlist; the clean render passes native v8 validation and loads through CPA
> 8.1.27's `LoadConfig` in `cliproxyapi-settings`; `ai.cliproxyapi.instances`
> renders it at start, defaults its listener to loopback, turns off the
> unprompted fetches the pinned CPA has a switch for, types `server.tls.key` as
> a secret file, and derives named client keys' `access.api-keys` and
> `access.key-allowlist` entries from named upstream routes. Built-in
> `vendor = "zhipuai"` defaults upstream API-key models and APIs from pinned
> official documentation; `vendor = "opencode-go"` places each pinned OpenCode
> Go chat model on its native API. Named API-key credentials accept an optional
> integer priority, omitted when unset.

`lib/default.nix` exports
`cliproxyapi.{settingsType, render, report, refinements, sample}`. The type is
generated from `config`'s reconciled entries (`extract/rules.nix`), so a path
the extraction adds or drops moves the type with the next regeneration; the
shared rules are in `dev/fragments/extracted/typed-settings.md`.

## Google AI Ultra

CPA enables Google AI Ultra login and inference when
`oauth.providers.google-ultra` has `client-id`, `client-version`, and
`client-secret`. Declare the secret as a redact reference in typed settings. The
client ID and attribution version are ordinary strings.

## Upstream transports

Set
[`api-keys.codex[].keys[].http-to-websockets`](https://github.com/router-for-me/CLIProxyAPI/blob/v8.1.27/config.example.yaml#L897-L905)
on a Codex key to send downstream HTTP requests over its upstream WebSocket
transport. This is a per-key opt-in; Meta and xAI do not support it. Set
[`upstream.claude.upstream-request-compression`](https://github.com/router-for-me/CLIProxyAPI/blob/v8.1.27/config.example.yaml#L588-L594)
to gzip bodies of at least 4096 bytes sent to the default Anthropic host when
compression reduces their size. It is off by default and does not apply to
custom base URLs.

## Meta connections

Meta uses HTTP/1.1. Set `upstream.meta.connection-pool.enabled` to `true` to
reuse idle connections within each credential lane. When enabled, the default
idle timeout is `"60s"` and the default maximum is two idle connections per host
per lane. An explicit zero or negative maximum disables idle pooling.

## Claude caller system prompts

`upstream.claude.cloak.caller-system-as-reminder` moves cloaked caller system
prompts into the first user message to stabilize the prompt cache prefix. An
explicit value on a Claude API key takes precedence over the default.

## Local key-value storage

[`server.kv-store`](https://github.com/router-for-me/CLIProxyAPI/blob/v8.1.27/config.example.yaml#L106-L129)
defaults to synchronizing each write. Use `sync-mode = "batch"` to group
concurrent writes while still syncing each batch. `"periodic"` reduces disk
writes but can lose recent data or require rebuilding the local cache after a
crash. Its `sync-interval` defaults to `"5s"` and must be at least `"100ms"`.
`ttl-refresh-threshold` defaults to `0` (refresh every hit); a value such as
`0.5` skips refresh while at least half the requested lifetime remains. Home
mode ignores these local storage settings.

## Instances

`ai.cliproxyapi.instances.<name>` (`modules/instances.nix`, through
`packages/ai-module/lib/instances.nix`) runs CLIProxyAPI as the service
`cliproxyapi-<name>` on both backends. `port` (8317) fixes `server.port`;
`settings.server.host` defaults to `127.0.0.1` through `mkDefault`, so a
consumer can explicitly override the bind address. `stateDir`
(`<state root>/cliproxyapi/<name>`) fixes `oauth.auth-dir` to `<stateDir>/auth`,
where CLIProxyAPI writes its OAuth logins. The service launcher atomically
renders the settings to `config.json` in its per-service runtime directory at
every start, while the run script works inside `stateDir` so the `.env` and
`logs/` CLIProxyAPI resolves against its working directory are its own, and
execs `cliproxyapi --config "$CPA_CONFIG"`. CLIProxyAPI's rewrites of its config
reach only that copy and are lost at restart. `ai.settings.inference.instance`
points the harnesses at an instance by name.

`server.server-id` is the one nested setting CPA's custom YAML decoder reads
directly from the raw YAML node instead of through the flattened legacy struct.
The extracted type is an optional string. A nonempty value must be a nonzero
hyphenated UUID and is normalized to lowercase; omitted, null, and
whitespace-empty values leave identity unset. The service launcher re-renders
`config.json` at every start, so CPA allocates a UUID into that copy but an
omitted identity does not survive the next launcher start. Set a valid UUID
explicitly when an instance needs persistent identity across restarts.

`credentials` and `clientKeys` declare upstream credentials and client access
once on the Instance. Harnesses select
`settings.inference = {instance = "main"; clientKey = "claude-personal";}`.
Shape, a four-client example, required OAuth vendor/account selection and devenv
secret references and the overlapping subscription/API-key recipe using
`apiKey.priority = -1` are in `cliproxyapi-providers.md`. Priority applies to
every API served by the credential; OAuth priority belongs to CPA's login file
metadata and cannot be set through `oauth`.

For the built-in Z.ai vendor, the upstream credential needs only its secret:

```nix
ai.cliproxyapi.instances.main.credentials.zhipuai-api-personal = {
  vendor = "zhipuai";
  apiKey.key = redact.file "/run/secrets/zhipuai-api-key";
};
```

`apiKey.apis` defaults to Anthropic-compatible and OpenAI chat-compatible
endpoints, and `apiKey.models` to Z.ai's published general API chat catalog.
Override either endpoint's `base-url`, set an API to `null`, or replace `models`
with the subset your upstream credential permits. Check the key classification
and entitlements in Z.ai's
[API Key Management Guide](https://docs.z.ai/devpack/notice/api-key-management):
new Standard/Coding Plan keys determine billing across supported endpoints;
older Compatible keys retain endpoint-dependent rules. Standard usage can
consume account balance or usage bundles. The defaults describe the general API,
not a guarantee of account access. Client keys still choose this credential and
its API through `routes`; selecting `api = "chat"` lets CPA translate a Codex
CLI Responses request to chat.

The vendor also defaults `apiKey.toolAliases.ToolSearch = "ToolSearch_"` on the
Anthropic API and `apiKey.codexShellArgCleanup = true` on chat. The former
avoids Z.ai's exact-name ToolSearch interception; the latter removes redundant
approval fields from Codex shell results translated from chat. Both are
credential-scoped, and explicit `toolAliases = {};` and
`codexShellArgCleanup = false;` disable them. Other vendors omit both fields
unless requested. Validation and wire behavior are documented in
`cliproxyapi-key-allowlist.md`.

For `vendor = "opencode-go"` the credential likewise needs only its key. The
defaults select one transport per chat model from the `opencodeGo` fact
(`cliproxyapi-extraction.md`). Models advertising `chat-completions`,
`messages`, or `responses` go in the corresponding `chat`, `anthropic`, or
`responses` model list. Gemini's `generate-content` uses the native chat models'
base URL. When `gemini-4-argon` advertises both `generate-content` and
`interactions`, the credential selects `generate-content` and keeps that chat
route. A model advertising both `chat-completions` and `messages` uses its
advertised `recommended_api` to select one route. Both entries must supply valid
base URLs. The 2026-12-03 OpenCode Go catalog recommends `chat-completions` for
`minimax-m4`. CPA translates other protocols. Base URLs come from the catalog.
The Anthropic base URL drops its trailing `/v1`, which CPA's claude executor
appends. The defaults serve all pinned chat models; to keep a model off Go,
narrow the credential's models, and to refuse overlap with another credential,
set `exclusive` (see `cliproxyapi-client-keys.md`). The Responses API keeps
Grok, Muse Ember and SubQ Savant. `toolAliases` and `codexShellArgCleanup` stay
off. An API override replaces that API's whole default, so restate its
`base-url`; the flake's `lib.cliproxyapi.providers.vendors.opencode-go.apis`
holds the defaults to start from. Go refuses a request without a session header,
so the vendor sets `x-opencode-session` to CPA's own session ID
(`$CPA-SESSION-ID`) on every API.

The measured Claude Code tier mapping and timeout remain extraction data. The
existing per-client-key model list carries model IDs for picker rows, without
vendor or tier intent; it cannot safely supply Claude Code environment defaults.

## Unprompted network calls

The pinned CPA starts four background fetchers that need no request and no
credential, each at start and every 3 hours after. The instance module turns off
the ones CPA has a switch for:

| Call                                                                                    | Switch                                                         | Instance default                           |
| --------------------------------------------------------------------------------------- | -------------------------------------------------------------- | ------------------------------------------ |
| Model catalogs (general, Codex, Devin): raw.githubusercontent.com, models.router-for.me | `--local-model` flag; no setting selects the embedded catalogs | off: the run script passes `--local-model` |
| Management panel: api.github.com and a router-for.me fallback                           | `management.disable-auto-update-panel`                         | off: `mkDefault true`                      |
| Antigravity client version: antigravity-hub-auto-updater Cloud Run manifest             | none                                                           | still on                                   |
| Grok CLI version: registry.npmjs.org                                                    | none                                                           | still on                                   |

To turn one back on, set
`ai.cliproxyapi.instances.<name>.fetchModelCatalogs = true` (the run script
drops `--local-model`) or
`settings.management.disable-auto-update-panel = false`. An explicit
`settings.models.{catalog,codex-catalog,devin-catalog}` source wins over
`--local-model` and is read from its URL or file at the same cadence.

Three more calls happen only on demand and stay: the management panel download
when `/management.html` is requested and the file is missing (any request
triggers it; the download may send a GitHub token from `server.github-token` or
the service environment; `management.disable-control-panel = true` closes it),
the management API's `latest-version` and plugin-store routes, and the public-IP
lookup during an interactive OAuth login. Provider traffic for logins a consumer
added (token refresh, entitlements) is not an unprompted call.

The two calls without a switch send no credential and no request content, only a
GET for a version string, and fail soft to a pinned fallback. Silencing them
takes a patch to CPA, not a setting; that is an open decision.

## Secrets

Every path an `extract/annotations.json` row marks takes a redact reference
only: `access.api-keys[]`, `access.key-allowlist[].api-key`,
`access.key-allowlist[].credentials[].accounts[]`, `management.secret-key`,
`server.github-token`, `requests.proxy-url`, the ICE server `credential`, and
per upstream family the group and key `proxy-url`, `headers.<name>` and
`api-key`. A proxy URL or a header that holds no credential still takes a
reference (`redact.file` or `redact.command`), since the type cannot tell which
values carry one.

`server.tls.key`, the TLS private key file, is a `secretFile` node: it takes a
reference, which the service launcher writes to a 0600 file that the rendered
config names (`dev/fragments/redact/redact.md`, Secret files). `server.tls.cert`
stays a plain path.

`render settings` gives `{ content; secrets; }`: config.yaml as JSON text with
each secret a `{$CLIPROXYAPI_<PATH>}` placeholder, list positions included
(`{$CLIPROXYAPI_API_KEYS_CLAUDE_0_KEYS_0_API_KEY}`). CLIProxyAPI rewrites its
config file at load: it replaces a plaintext `management.secret-key` with its
bcrypt hash and drops conflicting legacy keys. The rendered file must therefore
be a writable copy, never the store path.

## Refinements

Each narrows a measured type using a native constraint in `internal/config/`, or
in the allowlist patch:

- `access.key-allowlist[].credentials[].accounts`: account elements are secret
  references. A module assertion refuses empty lists and null elements because
  dropping them could lift the account restriction. Named OAuth credentials
  require an account reference and use the same rendered service file as keys.
- `access.key-allowlist[].credentials[].{base-urls,ids}`:
  `nonEmptyListOf elementType`, the generated string type. The patch reads an
  empty or absent list as no restriction on that dimension, and the renderer
  drops null elements, so an empty list, or `[null]`, would widen the rule to
  every credential of its provider and kind. The type checks definitions, so
  `[(mkIf false "x")]` passes it and merges to `[]`; a module assertion
  (`modules/instances.nix`) refuses any merged empty list. Leave the option
  unset to leave a dimension open.
- `access.key-allowlist[].credentials[].kind`: `enum ["apikey" "oauth"]`; the
  patch matches a rule only when its kind normalizes to a credential kind
  (`normalizeAuthKind`), so any other value would silently allow nothing.
- `api-keys.claude[].keys[].cloak.mode`:
  `enum ["always" "auto" "never" "uncloak"]`; CPA treats any other value as
  `auto` with cloaking configured, so a typo would turn cloaking on
  (`claude_executor_cloaking.go`). The module option `apiKey.cloakMode` shares
  this type.
- `client.codex.web-search-result-cache.ttl`: measured `string`, typed as a Go
  duration, because `Validate` in `sdk_config.go` refuses a TTL that is neither
  a duration nor integer seconds; the type admits the duration form only.
- `config-version`: `enum [8]` (`config_v8.go`, "unsupported config-version
  (expected 8)").
- `credentials.in-flight.{snapshot-interval,stale-after,staging-retention}`:
  measured `string`, typed as a Go duration, because `Durations` in
  `credential_in_flight.go` refuses the config when `time.ParseDuration` fails.
- `oauth.providers.antigravity.{connection-pool.idle-conn-timeout,refresh-lead}`:
  measured `string`, typed as a Go duration, because
  `AntigravityConfig.Validate` in `config_normalization.go` refuses the config
  when `time.ParseDuration` fails.
- `oauth.providers.antigravity.refresh-mode`: `enum ["" "lazy" "proactive"]`,
  because `AntigravityConfig.Validate` refuses any other value at load.

The duration refinement checks grammar only; positivity, numeric bounds and
overflow remain native validation. `multimedia.disable-image-generation` keeps
the extracted `any` type, including native string aliases such as `"off"`. Codex
API-key groups and individual keys can override it with
`disable-image-generation`. A key override takes precedence over its group.
Omitting both uses the global value. The native loader rejects the override on
other provider families.

`access.key-allowlist` itself has no refinement. Its elements hold the secret
`api-key`, and the generator refuses a refinement row on a node with a secret
descendant. A module assertion on the merged value (`modules/instances.nix`)
refuses any null entry instead: the renderer drops nulls, so a list of only
nulls, or `[null]`, would render as `[]`, which the patch reads as no allowlist,
and enforcement would be off for every key. An explicit `[]` stays valid.

Cross-field rules stay outside the type: `stale-after` at least three snapshot
intervals, in-flight byte bounds, live media relay port ranges, trusted proxies
as IPs or CIDRs, catalogs as http(s) URLs or absolute paths.

## Check

`cliproxyapi-settings` evaluates `sample` through `settingsType`, with valid
overrides for raw JSON payload params, the Claude client-request-id mode and
cross-field rules. It renders and substitutes dummy secrets, including a proxy
URL with quotes, backslash, colon, hash, brackets, newline and a literal
placeholder. `checks/settings_test.go` validates the clean v8 sample with native
`ValidateV8Config` and rejects an unknown-key control, then injects a
conflicting legacy proxy key and calls `LoadConfig` twice on a writable copy. It
checks both raw payload rules and both payload replace rules survive (a
`target.paths` rule and a role-selector rule, which `payload_replace.go` makes
mutually exclusive), the rewritten file persists the bcrypt hash and removes the
legacy key, every other document value stays equal after JSON normalization, and
the hash and secret remain unchanged on reload.

`module-service-instances-real-daemons` starts the packaged CPA and Manager Plus
through their evaluated Home Manager instance units with runtime dummy secret
files, polls both health endpoints, and checks both listeners are on loopback.
It exists only on Linux. The stand-in instance check separately pins argv,
working directory and state-directory modes.

## Passthrough path references

The measured `api-keys.passthrough` settings also support named credentials
(`cliproxyapi-passthrough.md`). The `path` refinement accepts a nonempty string
or a redact reference, including concatenations for secret account identifiers.
Named `base-url` uses the existing HTTP(S) URL type; `unwrap` and `usage-path`
take nonempty strings. CPA validates the resolved values and group-name
uniqueness at load, with field-only diagnostics. Allowlist URL restrictions
retain nonempty-list and null refusal. Both module backends use the existing
renderer and service secrets engine. Passthrough models and credentials are
excluded from harness inference projections.
