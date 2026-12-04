## ai.settings.inference: selecting an inference endpoint for AI harnesses

> **Last verified:** 2026-12-03 — explicit working windows are independent of
> endpoint selection and bounded by the selected client's known route limits.

### Architecture decisions

- **Inference selection is runtime library code.** Inference proxy owners add
  their instances to one registry, `ai.internal.inferenceInstances`, by ordinary
  module merge and claim each name in `ai.claims.inference-instance`;
  `lib/ai/inference` names no owner except one: an external `url` + `key`
  selection has no registry entry, so it lowers as `cliproxyapi`, named once in
  `externalBackend`. An instance's `clients` are optional, so an owner whose
  instances take no client key registers none. Root `ai.settings.inference`
  copies its set fields down to `ai.<runtime>.settings.inference` at default
  priority, so a runtime value wins field by field; a runtime selecting the
  other form (`instance` vs `url`) inherits none of the root's fields of that
  form; `instance = null` opts a runtime out. The selected instance's backend
  picks the one lowering a runtime runs, and a runtime without that lowering
  fails an assertion naming the backend. Everything a backend sets, launcher
  flags included, lives in its lowering. Lowerings set native values at default
  priority, so a consumer's own native value wins. Only the selected backend's
  settings apply, so a runtime selecting another backend never gets CPA's base
  URL, `apiKeyHelper`, auth clearing or picker rows; an unknown instance fails
  evaluation. Vetted 2026-10-28. This keeps a second proxy owner a module merge
  rather than an edit to a shared owner table, and keeps a consumer's override a
  plain definition. See `lib/ai/inference/default.nix`,
  `lib/ai/app/mkBackendTransform.nix`, `packages/claude-code/lib/inference.nix`
  and `packages/chatgpt-codex/lib/inference.nix`.

`ai.settings.inference` selects a registered proxy instance or an external
CLIProxyAPI endpoint for a harness. The selected instance's backend determines
how that harness consumes the endpoint. `ai.mcpServers.<name>.proxy`
(lib/ai/mcpProxy.nix) is an unrelated MCP credential proxy. This setting
controls model inference only; it provides no network proxy for other runtime
traffic.

### Shape

- Library: `lib/ai/inference/default.nix`. Options, the registry, validation,
  `resolve` and `forRuntime`, which binds a runtime's lowering to its assertion,
  live there. It names no proxy owner but one: an external `url` has no registry
  entry, so it lowers as `cliproxyapi`, named once in `externalBackend`.
- `sharedOptions.nix` registers the root option and
  `ai.internal.inferenceInstances` and asserts the root selection.
- `inference` is a field of the normalized `settings` surface. Claude and Codex
  list it in `surfaceSupport.settings.fields`; other runtimes get the standard
  unsupported-setting warning for a populated selector or window map. Empty
  defaults produce no warning, and unconsumed normalized inference stays null.
- `mkBackendTransform.nix` copies root selection fields into
  `ai.<runtime>.settings.inference` only for those consumers. The shared
  settings schema uses the selection type for inputs and the resolved endpoint
  type for `ai.<runtime>.normalized.settings.inference`. Callbacks receive the
  endpoint through `resolvedSettings.inference`. Harness selection publishes no
  keys, rules or claims; these belong to the selected instance.

### Explicit working windows

`compaction.models` maps exact served IDs to positive token windows and defaults
to empty. Each root entry copies at default priority, so a runtime override
keeps its siblings. `resolveCompaction` accepts that policy and selected route
evidence. Callbacks receive its `windows` and `warnings` as
`resolvedCompaction`, separate from the endpoint. Opting out drops the
endpoint's bounds, not the policy. Direct and external consumers declare IDs
themselves; a closed grant admits only listed IDs, while OAuth picker rows do
not restrict grants. The smallest known input or total caps the window. Subtract
a planned reserve from total only when the caller supplies it; maximum output is
not a reserve. CPA capacity stays unchanged.

### Registry

A proxy owner adds each instance to `ai.internal.inferenceInstances.<name>` by
ordinary module merge: `{backend; enable; url; clients;}`. `backend` is the
owner's name (`ai.<backend>`). `clients.<clientKey> = {...}` holds the
attributes that backend's lowering reads for each named client; an owner whose
instances have no clients leaves `clients` null, and its instances are selected
by name alone. The owner also claims each name in `ai.claims.inference-instance`
(`ai.<owner>.claims.inference-instance`), so two owners registering one name
fail evaluation through the claims registry. The registry is internal: a root
option would count as a consumer surface and fan out. CLIProxyAPI's instance
entries and client routes are described in
`packages/cliproxyapi/docs/cliproxyapi-client-keys.md`. A client's routed
credentials list only chat-protocol credentials a harness can call: CLIProxyAPI
leaves passthrough routes (non-chat JSON upstreams) out of `clients`, while the
client key keeps its CPA allowlist rules for them.

### Selection and the resolved endpoint

A selection is `url` + `key` for a CPA configured by hand, or `instance` for a
registered instance; `url` and `instance` are mutually exclusive. An instance
that declares clients needs `clientKey` naming one of them; a clientless
instance refuses one. Unregistered or disabled instances, unknown or unwanted
client keys, and incomplete selections fail as assertions at either scope,
outside the runtime enable gate. An external selection without a key is rejected
because the harness would send its own login token, if any, to the proxy.

Each set root field copies down to `ai.<runtime>.settings.inference` at
`mkDefault`, so a runtime value wins field by field: root `instance = "a"` with
`ai.claude.settings.inference.instance = "b"` gives Claude `b` with the root's
`clientKey`. A runtime opts out of an inherited selection with `instance = null`
(or `url = null` for an external one); the fields it leaves behind are ignored,
since an unselected runtime is checked only on the fields it changed. A runtime
selection equal to the root's is asserted once, at `ai.settings.inference`. A
runtime that selects the other form (`instance` under a root `url`, or `url`
under a root `instance`) inherits none of the root's fields of that form, so
switching forms clears nothing by hand; within one form the per-field override
still applies. An unset root field adds no definition, so a profile module's own
`mkDefault` runtime value meets no conflict. `copyDown` keeps the form test
inside each copy's `mkIf`, which reads the runtime's other selector only while
the root's is null, so no copy reads itself back. The scalar `resolveOverride`
helper cannot implement these semantics: it inherits on null and chooses a whole
value, losing field-wise defaults, opt-outs and form switching.

The resolved value is null or `{backend; url;}` plus the selected client's
attributes when the instance declares clients; an external selection resolves to
`{backend = "cliproxyapi"; key; url; credentials = [];}`. `url` is the origin
only: each runtime appends its own protocol path, so a path would be doubled.
Each runtime's inference library (`packages/<owner>/lib/inference.nix`) keeps
`lowerings.<backend>` and calls `forRuntime <runtime> lowerings` once for both
`lower` and `assertions`. Only the selected backend's lowering runs; an
unsupported backend lowers to nothing and fails an assertion naming it.

An external `key` or an instance client entry's `key` requires
`redact.types.redacted`: `redact.file`, `redact.command` or `redact.concat` with
a reference. It authenticates access to the proxy's upstream subscriptions, so
cleartext has no harmless use here. Root and per-runtime `key` options refuse
cleartext at entry with that type. `normalized.settings.inference` declares only
`backend` and `url` and passes the selected client's attributes through
unchecked.

References remain unresolved during evaluation. A consuming runtime must use
`redact.assign` when its launcher or credential helper starts and escape the
resolved value for its destination format. A key's contents cannot be
charset-checked at evaluation; never substitute the runtime value unescaped into
JSON, TOML or shell source. The `url` pattern validates only the proxy origin.

### Checks

`module-ai-inference-compaction` checks selection and window bounds on both
backends.

`ai-warnings-delivery` pins the consumers and covers populated unsupported
inference and empty defaults on both backends.
`factory-mkRuntime-settings-fields` checks unsupported root and runtime settings
warnings and verifies unconsumed normalized inference stays null.

`module-ai-inference-instance-clients` checks generated blocks, named routes,
exact OAuth account placeholders, rules and refusals on both backends. The
native allowlist check covers account matching and hot-added logins.
`module-ai-inference-zhipuai-credential` checks vendor defaults and overrides on
both backends, including client routing and the preserved model list.
`module-service-instances-runtime-providers` sends Anthropic and Responses
requests through the packaged CPA, including a Codex CLI client key routed to a
chat-only upstream credential and an unauthorized-model negative control. The
other proxy checks cover selection, key references and runtime delivery.
