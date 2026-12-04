## Network Proxy

> **Last verified:** 2026-11-07 — carries the architecture decisions for the
> network proxy surface; `ai.proxy` is the shared HTTP/HTTPS network proxy
> surface with named instance selection; inference selection remains
> `ai.settings.inference`.

### Architecture decisions

Relocated from the repository architecture list, last verified 2026-11-07. The
shared network proxy surface was first vetted 2026-10-30.

- **Network proxy is a shared surface.** `ai.proxy.http` and `ai.proxy.https`
  select the network proxy for a process's HTTP and HTTPS traffic. One generic
  lowering names `HTTP_PROXY` and `HTTPS_PROXY`; runtimes choose delivery only.
  An undefined field takes the selected instance's origin for that protocol,
  else its defined sibling, using definition priority rather than value to avoid
  circular defaults. Root fields copy to `ai.<runtime>.proxy` at default
  priority; runtime overrides are field by field and explicit null blocks the
  corresponding variable. Prefer a runtime settings file that honors the value
  (a file read only for trusted projects does not count), then an environment
  wrapper default the user's environment can override, then a CLI flag. Project
  trust is never a delivery mechanism for proxy traffic, and never the only
  delivery mechanism for anything: when a project setting is the natural home,
  the launcher wrapper guarantees the same effect for an untrusted project.
  Claude's wrapper appends `--add-dir` from
  `ai.claude.untrustedProjectAdditionalDirectories` when its trust map does not
  trust the launch directory; the same wrapper check can serve other
  project-scope settings later. Trusting a project is opt-in in
  `devenv.local.nix`. Native user values win; unsupported runtimes warn through
  `surfaceSupport`. `proxy.instance` selects an `ai.internal.proxyInstances`
  entry, which airlock registers; registries are per evaluation, so Home Manager
  and devenv share none. Vetted 2026-11-07. See `lib/ai/proxy.nix`,
  `lib/ai/sharedOptions.nix`, `lib/ai/app/mkBackendTransform.nix` and
  `dev/fragments/ai-proxy/ai-proxy.md`.
- **PROPOSAL (not yet vetted): Network proxy instance selection.** Owners
  register named proxies in `ai.internal.proxyInstances` and claim names in
  `ai.claims.proxy-instance`. Root and runtime `proxy.instance` select them.
  Instance selection also supplies a loopback `NO_PROXY` default. See the
  Network Proxy section of this document for selection, protocol defaults and
  precedence.

```nix
ai.proxy.http = "http://127.0.0.1:8080";
# HTTPS uses the same proxy unless separately defined.
ai.claude.proxy.https = null;
```

The two nullable nonempty string fields are `http` and `https`, delivered as
`HTTP_PROXY` and `HTTPS_PROXY`. These select where a process's traffic leaves
the machine. Inference credentials and model routing belong to
`ai.settings.inference`. The nullable `instance` field selects a network proxy
from `ai.internal.proxyInstances`; each entry declares
`{enable; http; https; trust?;}` with both protocol origins required nonempty
strings. Owners claim names in `ai.claims.proxy-instance`, separately from
inference claims, so an Airlock `main` and a CPA `main` can coexist. Unknown or
disabled selections fail evaluation, naming the option and registered instances.

```nix
ai.airlock.instances.main = {};
ai.proxy.instance = "main";
ai.claude.proxy.instance = null; # opt this runtime out of the root instance
```

Airlock registers both protocols as `"http://127.0.0.1:8318"` at its default
port. HTTPS uses CONNECT and preserves credentials and TLS. Plain HTTP requests
are forwarded to their absolute-form destinations. A runtime may select its own
instance with `ai.<runtime>.proxy.instance`.

Explicit root or runtime protocol fields, including null, override only that
protocol's instance default. Each undefined field uses the selected instance's
value for that protocol first, then an explicitly defined sibling when no
instance is selected, otherwise null. Thus
`ai.proxy = {instance = "main"; http = "http://corp:3128";};` keeps HTTPS on
Airlock. Instance-derived values never fill a sibling. Definition priority,
rather than a null value, distinguishes undefined from explicitly configured
fields and prevents mutual default recursion. Explicit null blocks that
variable's generated value. The root copies its selector and explicitly defined
protocol fields at default priority. Its explicit sibling fallback also copies
when no instance is selected at runtime scope, preserving the inherited fallback
if the runtime overrides the peer. Instance-derived defaults resolve at runtime
scope, so a runtime selection or null replaces the inherited instance. Runtime
protocol values and nulls win field by field.

Selecting an instance also delivers `NO_PROXY=127.0.0.1,localhost,::1` when at
least one protocol proxy variable is emitted, at the same priority as those
variables, keeping loopback inference traffic direct. Setting both protocol
fields to null suppresses this generated `NO_PROXY` too. A consumer's own native
`NO_PROXY` wins.

One generic lowering maps the two fields to environment names without knowing a
runtime or inference backend. Delivery uses an honored runtime settings file
first, otherwise an environment wrapper default the user's environment can
override, otherwise a CLI flag. A user's native value wins over the generated
default. Null suppresses generated delivery; it does not unset a user's
independently configured native value or ambient environment.

The option schema and generic mapping live in `lib/ai/proxy.nix`;
`lib/ai/sharedOptions.nix` declares the root and
`lib/ai/app/mkBackendTransform.nix` declares runtime fields and performs
copy-down. Kiro uses `ai.kiro.proxy`, outside its launcher-specific `cli`
namespace.

Both Home Manager and devenv use the same declarations and lowering. Unsupported
runtimes omit consumption in `surfaceSupport` and receive the library's default
warning for a populated root request; they never accept a silent no-op.

### Intercepting instances

An intercepting instance registers a trust helper alongside its origins. Keep
trust while either effective protocol still uses its instance origin. Overriding
both, including with explicit null, removes trust. Claude checks its final
native proxy settings because they override the shared defaults. Other clients
warn when the selected instance needs trust they do not deliver.

The managed Claude launcher sets `NODE_EXTRA_CA_CERTS` before exec. It extends
native `settings.env.NODE_EXTRA_CA_CERTS` if supplied, otherwise the ambient
value. A managed native CA path is omitted from the generated settings so Claude
cannot overwrite the composed value. Existing built-in roots remain in effect.
The launcher receives only the published certificate. The Linux jail masks the
signer directory; without the jail, a client running as the service user can
read the signing key.

### Runtime delivery

| Runtime | Home Manager                                          | devenv                                  | Why this tier                                                                                                                                                                                 |
| ------- | ----------------------------------------------------- | --------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Claude  | Tier 1: `native.settings.env` in user `settings.json` | Tier 1: project `.claude/settings.json` | Claude applies settings `env` to its process, overriding ambient uppercase variables; each lowered variable is `mkDefault`, so the same native key wins.                                      |
| Codex   | Tier 2: launcher environment defaults                 | Tier 2: launcher environment defaults   | Its outbound HTTP client reads proxy environment variables. `shell_environment_policy` and sandbox `permissions.network.proxy_url` configure spawned commands, not the CLI's own HTTP client. |
| Copilot | Unsupported; warns                                    | Unsupported; warns                      | This runtime record is github.com Copilot and ships no launcher. Repository files do not configure its process environment.                                                                   |
| Kimchi  | Tier 2: launcher environment defaults                 | Tier 2: launcher environment defaults   | Environment delivery covers both backends without relying on the unverified ACP reader of native `httpProxy`. A user's native `httpProxy` suppresses wrapper defaults.                        |
| Kiro    | Tier 2: launcher environment defaults                 | Tier 2: launcher environment defaults   | KAS's model-request handler reads standard proxy variables, and the managed launcher runs only the v3 engine.                                                                                 |

Wrapper defaults fill a variable only when both its uppercase and lowercase
names are unset, preserving even an explicitly empty ambient value. They run
after explicit runtime `environmentVariables`, so either configured spelling
blocks the generated uppercase default. `lib/ai/environment-defaults.nix`
renders that one rule for every wrapper; it does not write Home Manager session
variables or devenv's shell environment. Codex and Kimchi warn on both backends
when effective proxy defaults remain with `package = null`, because their
generated environment requires the managed launcher. On Home Manager, Kimchi's
native `httpProxy` suppresses those defaults and the warning; devenv rejects
that user-scope setting. Kiro usage tracking owns its proxy variables and
rejects a configured network proxy at evaluation. To keep tracking while other
runtimes inherit the root proxy, set
`ai.kiro.proxy = {http = null; https = null;}`.

### Evidence for the delivery choice

- Claude's shared settings writer and environment precedence are in
  `packages/claude-code/lib/mkClaude.nix` (`shellSettings`); the extracted
  native `env` schema is in
  `packages/claude-code/extracted/extracted.json:659-660`. Claude 2.1.312's
  packaged x86_64-linux `bin/claude` at byte 243563379 defines
  `applyConfigEnvironmentVariables()`: it iterates settings sources from `To()`,
  reads `pe(g)?.env`, and merges the filtered values into `process.env`. Both
  branches merge: `Object.assign(process.env,S)` directly, or
  `assignFromAboveTheRepository` (243554587). Only after that loop does it call
  `ute(),fw()` (243564585). `fw()` (240867333) reads `o1()` / `Hp()` and
  installs `undici.setGlobalDispatcher(lo(r))`; `o1(e=process.env)` (240861702)
  reads `https_proxy`, `HTTPS_PROXY`, `http_proxy`, then `HTTP_PROXY`. The agent
  constructor at 240863757 uses the selected URL for both protocols. This proves
  settings environment application precedes dispatcher construction, subject to
  Claude's native settings filtering and protocol precedence.
- Codex's pinned source `360319d8dee62d87e2d59fc0c21805d79519cfed`,
  `codex-rs/http-client/src/outbound_proxy.rs:365-387`, reads the standard proxy
  variables. Its `codex-rs/core/tests/suite/responses_system_proxy.rs:82-87,121`
  exercises a model turn through `HTTP_PROXY`. The sandbox proxy option's
  narrower meaning is documented in `packages/chatgpt-codex/lib/mkCodex.nix`
  beside `permissions.network.proxy_url`.
- Copilot's module identity and absent launcher are explicit in
  `packages/copilot-cli/lib/mkCopilot.nix:1-15`.
- Kimchi 1.23.2's packaged `bin/kimchi` has `resolveProxyEnv` reads of
  `HTTP_PROXY` and `HTTPS_PROXY` at byte offsets 120814893 and 120814987.
  `applyHttpProxySettings` at offset 109177737 fills both variables with `??=`;
  reachable global-setting reads are at 120763941 and 120773662.
  `packages/kimchi/extracted/extracted.json:2848-2853` declares `httpProxy` with
  `project = false`, and the pinned `src/cli.ts:970-972` enters Pi's main
  function. Do not put this global-only setting in a project file and call it
  delivered. Native `httpProxy` consumption in Kimchi's ACP startup is
  unverified; the reachable reader above proves the normal CLI path. Trace ACP
  startup or probe it against a local proxy before claiming the native tier
  covers ACP. Until then, both backends use launcher environment defaults,
  including when the two URLs are equal.
- Kiro's packaged KAS 2.35.2
  `node_modules/@kiro/agent/dist/server/acp-server.js:2177` resolves a request
  protocol through `QSt` and `JCn`, reading lowercase then uppercase proxy
  environment variables. Its line 17354 constructs `KiroRuntimeClient` with
  `requestHandler: c_e(S, f)`, reaching that resolver through `SY`. This is the
  model request path, not an unrelated bundled SDK reader. The Kiro wrapper
  launches no other engine (`packages/kiro-cli/docs/launcher-argv.md`).

`module-ai-proxy` checks protocol resolution order and null opt-outs across
runtimes and both backends. `airlock-instances` checks registration, root and
runtime selection, corporate proxy overrides, selection refusals and independent
inference names on both backends.
