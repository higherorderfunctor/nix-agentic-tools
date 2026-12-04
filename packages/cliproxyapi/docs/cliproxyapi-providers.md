## ai.settings.inference providers: CLIProxyAPI upstream credentials

> **Last verified:** 2026-12-03 — `cliproxyapi-catalog` verifies OpenCode Go
> context limits in the standalone library, Home Manager and devenv.
> `module-ai-inference-instance-clients` covers OAuth picker rows, Responses
> overrides and `apiKey.cloakMode`.

How a harness selects an instance and its client key is in
`dev/fragments/ai-inference/ai-inference.md`; this covers the upstream
credentials an instance's client routes reach.

`ai.cliproxyapi.instances.<n>.credentials.<name>` declares exactly one of
`oauth` or `apiKey`. OAuth requires `vendor` (CPA's provider name, such as
`claude` or `codex`) and `account`, a redact reference holding the account
email:

```nix
credentials.personal.oauth = {
  account = secret "claude-personal-email";
  vendor = "claude";
};
```

Each route becomes `provider = vendor`, `kind = "oauth"`, and
`accounts = [<account reference>]`. The shared settings renderer lifts that
reference into a secret placeholder; the existing service file launcher fills it
at start. CPA compares the login's native `AccountInfo()` email and the rule's
account after trimming whitespace, case-sensitively. Empty emails never match.
Multiple logins with the same vendor and account are all eligible; a missing
account selects nothing. New logins become eligible when CPA registers them,
without restarting the service. Nix never names, renames or creates CPA login
files. Account references receive the same provider ordering and restart
triggers as other service secrets.

The `AccountInfo()` method in `sdk/cliproxy/auth/types.go` reads trimmed
`Metadata.email` for OAuth, falling back to
`Metadata.service_account.client_email`. API keys never match `accounts` rules.

An `apiKey` declares `key`, `models` and `apis.<api>.base-url` for the
`anthropic`, `chat` or `responses` API. The API table in
`packages/cliproxyapi/lib/providers.nix` lowers each into CPA's credential
family; the settings list joins these blocks with hand-written blocks. A route
can select `api`; omitting it selects a credential's sole API, and a multi-API
credential requires it. OAuth routes omit `api`. Unknown credentials and
unserved APIs fail evaluation. Generated API-key rules use the selected API's
provider, `kind = "apikey"`, and exact `base-urls`.

`apis.<api>.models` replaces `models` for that API's block, so one key can serve
a different catalog per API; every served API needs one of the two, or
evaluation fails.

### Model context capacity on API keys

OpenCode Go advertises the upstream total context limit on each model's native
CPA route. Z.ai uses the total from its documented model tables on both the
Anthropic-compatible and OpenAI chat-compatible routes. This is neither an
input-only limit nor a client compaction target. When no API-key route for a
model has a known total, its rows omit `max-context-length`.

Set `apiKey.apis.<api>.modelContextLengths` on `anthropic`, `chat` or
`responses` to override individual models without changing the other limits. Use
exact names from the API's effective `models` list, which may come from the
credential. Unlisted names fail evaluation. Maker exclusions remove the model
and its limit together.

API-key rows the module renders that share a model ID publish the lowest known
limit, including on rows with no limit of their own. CPA keeps the last
registered capacity for a model ID, so the rows must agree regardless of API
family or registration order. This rule applies after maker exclusions and
per-credential overrides. It does not change hand-written CPA blocks or OAuth
inventories.

The selected client carries limits only for models on its granted APIs, before
CPA shares the advertisements. Each route keeps its known total and, for a
measured Go offer served at its original API and URL, its known input limit.
Missing limits stay unknown even when CPA advertises a limit for that same ID.

For a Platform key backing Codex OAuth in Claude Code, verify both routes and
advertise the smaller supported capacity. Without `max-context-length` on the
Platform key, CPA can advertise its 200000-token default through the shared
registry row. The example uses the verified per-model capacities for a separate
Claude Code compaction policy; the two values do not have to match. Apply both
settings in the same activation:

```nix
let
  gptContextWindows = {
    "gpt-6.2-astra" = 272000;
    "gpt-6.2-sol" = 500000;
  };
in {
  ai.cliproxyapi.instances.main.credentials.personal-openai.apiKey = {
    apis.responses = {
      base-url = "https://api.openai.com/v1";
      modelContextLengths = gptContextWindows;
      models = builtins.attrNames gptContextWindows;
    };
    key = sopsFile "openai-api-key";
    priority = -1;
  };
  ai.claude.native.settings.modelSettings =
    lib.mapAttrs (_: window: {autoCompactWindow = window;}) gptContextWindows;
}
```

Here `sopsFile` is the consumer's helper for a sops-nix secret reference. Keep
`claude-sonnet-5` in the models on the granted Anthropic key for Claude Code's
billed auto-mode classifier, even when that model is absent from the main
picker.

### Claude Code identity on an Anthropic API key

Set `apiKey.cloakMode = "uncloak"` on one Anthropic API-key credential to stop
Anthropic billing its requests as Claude Code. CPA then removes the Claude Code
identity from requests sent with that key: the claude-cli User-Agent and caller
headers, the `claude-code-20250219` beta, and the identity and billing system
blocks. Anthropic bills the request as plain API use, so promotional or API
credit can pay for it. Without this, a request from a Claude Code client is
billed as Claude Code, which only purchased credit covers.

Use it for an API key with promotional or API credit that sits behind Claude
Code clients.

```nix
credentials.claude-api-personal.apiKey.cloakMode = "uncloak";
```

- It applies only to this credential's `api-keys.claude` key. A credential with
  no Anthropic API fails evaluation, naming the credential. Vendor defaults
  (z.ai, OpenCode Go) never set it.
- OAuth credentials are unaffected: CPA always sends OAuth logins with the
  Claude Code CLI profile.
- CPA removes a system block only when its trimmed text is exactly one of three
  identity sentences, such as "You are Claude Code, Anthropic's official CLI for
  Claude." A block that adds text to the sentence stays as sent.
- `never` behaves the same as `uncloak` on these keys. `auto` and `always` do
  the opposite: once any cloak mode is set, CPA dresses other clients as Claude
  Code on this key.

### Provider URLs and routing

CPA trims base URLs with Go's `strings.TrimSpace`, which Nix cannot reproduce
for every Unicode space. Provider URLs are printable ASCII, hand-written URLs in
their family must have printable edges, and blocks in that family cannot share
the provider's URL. These checks make CPA's exact match agree with Nix's.
API-key credential names use letters, digits, `.`, `_` and `-`, starting with a
letter or digit, so Go and Nix normalize their compatibility-provider identities
alike.

`normalized.settings.inference.credentials` lists each route's credential name
and resolved API models in client route order. An OAuth route that lists raw
picker ids also carries `pickerModels`. Claude uses both sources for its picker.
Codex discovers CPA's catalog without per-credential `-p` profiles
(`dev/fragments/ai-inference/ai-inference-runtimes.md`). Route list order is
preserved in generated rules and picker rows; it does not define CPA priority or
fallback. `apiKey.priority` is an optional integer, omitted from CPA config when
unset; CPA defaults it to 0. Higher values win among available credentials for
the requested model; credentials in cooldown are skipped. For an overlapping
subscription login and API key, allow both in the client's routes and set
`credentials.claude-api-personal.apiKey.priority = -1` to prefer the
default-priority OAuth login and use the API key when that login is unavailable.
For an OpenAI Platform key backing Codex OAuth in Claude Code, grant its
Responses route only to the Claude client key. Priority `-1` permits paid
spillover on any retryable failure, including quota exhaustion. Codex CLI
supports Platform keys through its own client-key grants. If both priorities are
0, CPA selects within that tier using `routing.strategy`. OAuth priority lives
in CPA's login file metadata, so `oauth.priority` is not a Nix option; this
declaration never edits login files. For Codex and xAI WebSocket requests, CPA
can prefer a WebSocket-capable credential even at a lower priority than an
HTTP-only credential. Existing session affinity can keep using a bound
credential after a higher-priority one recovers. Per-client routing
order/fallback and account prefixes are deferred.

Built-in vendor definitions live in `packages/cliproxyapi/lib/vendors/`, with
one file per vendor and an explicit `default.nix` index. Each vendor reads its
own CPA extracted facts. The public `lib/providers.nix` entry point keeps the
protocol types, credential lowering and route resolution; its callable
`opencodeGo` export also accepts synthetic catalogs for the existing checks.

The vendor files also contribute static identities and full offers to
`ai.catalog` through `modules/catalog.nix`. The catalog core does not import
CPA. Instance credential construction consumes the merged vendor model lists and
identities; URLs, native API metadata, headers and tool behavior remain local to
CPA. Standalone library callers use the same constructor with vendor-owned
catalog defaults. Built-in CPA vendors require finite catalog model lists for
their transport defaults. A maker-wide offer is refused at the credential's
`vendor` option: set the vendor's `maker = null` and declare `models`, or omit
`vendor` and configure `apiKey` explicitly. A normal
`ai.catalog.vendors.zhipuai.models = [...]` or
`ai.catalog.vendors.opencode-go.models = [...]` definition replaces the vendor's
offered list and changes rendered credential defaults.
`ai.cliproxyapi.servedModels.<vendor>.<canonical-id>` maps each identity to
exact served spellings, supplied by the vendor owner and extensible by
consumers. OpenCode Go matches the declared id or a served spelling to an
extracted model's id or canonical id, and refuses a declared model with no
extracted transport entry. Zhipuai serves the first spelling that appears in its
extracted catalog, or the declared id for a custom identity. The full extracted
Go catalog supplies credential defaults; explicit API and model overrides select
what a consumer serves.

Set `excludeMakers` on an individual API-key credential to keep it off models
served by other subscriptions, while retaining the vendor's evolving defaults:

```nix
ai.cliproxyapi.instances.main.credentials.go = {
  vendor = "opencode-go";
  apiKey.key = redact.file "/run/secrets/opencode-go";
  excludeMakers = ["anthropic" "openai" "zhipuai"];
};
```

Exclusions filter every API's effective models, including explicit model lists
and vendor-scoped CPA served spellings. An API with no remaining models is
removed; routes must select an API that remains. Models with null or absent
catalog makers remain available. Unknown maker names and nonempty exclusions on
OAuth credentials are refused with the credential name. The default `[]` leaves
the credential unchanged. Rendering, client model inventories and `exclusive`
comparisons all consume the filtered offers.

Built-in `vendor = "zhipuai"` defaults
`apiKey.toolAliases = {ToolSearch = "ToolSearch_";}` for Anthropic and
`apiKey.codexShellArgCleanup = true` for chat-to-Responses shell calls,
repairing measured tool-name and empty-justification failures. Explicit
`toolAliases = {};` and `codexShellArgCleanup = false;` disable those defaults;
other vendors omit both settings unless requested. `vendor = "opencode-go"`
places each extracted OpenCode Go chat model on its native API. Decision and
embedding entries remain in the extracted inventory. Its blocks send
`x-opencode-session = "$CPA-SESSION-ID"`, which Go requires and CPA expands to
its session identifier; the header type is secret, so the literal reaches the
config through a store command reference.

```nix
{inputs, ...}: let
  redact = inputs.nix-agentic-tools.lib.redact;
  secret = name: redact.file "/run/user/1000/secrets/${name}";
  route = credential: {inherit credential;};
  client = name: routes: {key = secret name; inherit routes;};
in {
  ai.cliproxyapi.instances.main = {
    credentials = {
      chatgpt-oauth-personal.oauth = {
        account = secret "chatgpt-personal-email";
        vendor = "codex";
      };
      chatgpt-oauth-work.oauth = {
        account = secret "chatgpt-work-email";
        vendor = "codex";
      };
      claude-api-personal.apiKey = {
        apis.anthropic.base-url = "https://api.anthropic.com";
        key = secret "claude-api-personal";
        models = ["claude-sonnet-4-6"];
      };
      claude-oauth-personal.oauth = {
        account = secret "claude-personal-email";
        vendor = "claude";
      };
      claude-oauth-work.oauth = {
        account = secret "claude-work-email";
        vendor = "claude";
      };
      zhipuai-api-personal.apiKey = {
        apis.anthropic.base-url = "https://api.z.ai/api/anthropic";
        key = secret "zhipuai-api-personal";
        models = ["glm-5.3"];
      };
    };
    clientKeys = {
      claude-personal = client "claude-personal" [
        (route "claude-oauth-personal")
        (route "claude-api-personal")
        (route "zhipuai-api-personal")
      ];
      claude-work = client "claude-work" [(route "claude-oauth-work")];
      codex-personal = client "codex-personal" [
        (route "chatgpt-oauth-personal")
        (route "zhipuai-api-personal")
      ];
      codex-work = client "codex-work" [(route "chatgpt-oauth-work")];
    };
  };
  ai.claude = {
    enable = true;
    settings.inference = {instance = "main"; clientKey = "claude-personal";};
  };
  ai.codex = {
    enable = true;
    settings.inference = {instance = "main"; clientKey = "codex-personal";};
  };
}
```

For devenv, `redact.file "/run/user/<uid>/secrets/<name>"` can read a secret
sops-nix already decrypted through Home Manager. Substitute your UID and secret
name. The service launcher resolves upstream keys at start; the shared
`lib/ai/inference/key-helper.nix` resolves the selected client key when a
harness asks. Values remain outside generated store files and evaluation output.

The additional `passthrough` API serves non-chat JSON upstreams through
`POST /v1/passthrough`. It requires per-API `models = [{ name; alias?; }]`;
credential-wide string models do not apply. Its `base-url` uses the existing
HTTP(S) URL type; required `path` accepts a nonempty string or redact reference.
Optional `unwrap` and `usage-path` are nonempty strings configuring response
envelopes. CPA validates resolved values and group-name uniqueness at load. The
same table lowers these fields and the credential's priority. Names always
receive the `passthrough-` prefix after lowercasing; shared URLs are allowed for
these groups. Passthrough routes are excluded from normalized harness
credentials while their client keys and CPA rules remain. The complete Nix
example is in `cliproxyapi-passthrough.md`.

Set `credentials.<name>.exclusive = true` to refuse overlapping conversational
models on a client key routing to that credential and another credential. It
defaults to `false`, preserving overlapping fallback credentials and priorities.
API-key offers use only the APIs selected by that client, resolving exact
catalog ids before owner-provided served spellings. Custom credentials without a
vendor may use an unambiguous alias; ambiguous aliases require a canonical id.
Unknown finite ids can compare exactly without a maker. Against OAuth, every
finite model needs a catalog maker: the diagnostic names the model requiring
that declaration.

OAuth offers are all catalog models whose maker matches
`ai.catalog.vendors.<oauth.vendor>.maker`, including later additions. The Claude
and Codex owners contribute `claude -> anthropic` and `codex -> openai`. A
missing OAuth provider or maker is an error when exclusivity participates.
Different OAuth provider names do not exempt overlapping maker membership.
