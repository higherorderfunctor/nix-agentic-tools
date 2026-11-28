# Cloudflare daily neurons

`cloudflare-usage claude` (or `codex`) reads today's Workers AI neurons through
that runtime's CPA management endpoint. Install the public `cloudflare-usage`
package. This is a standalone debugging tool: it adds no delegate-routing pool,
reader registration, model list, or inference route.

Set these deployment inputs:

| Variable                                        | Meaning                                               |
| ----------------------------------------------- | ----------------------------------------------------- |
| `CLOUDFLARE_ACCOUNT_ID_FILE`                    | File containing the 32-digit hexadecimal account ID   |
| `CLOUDFLARE_AUTH_INDEX`                         | Optional CPA auth index; skips discovery              |
| `CLOUDFLARE_DAILY_NEURONS_LIMIT`                | Required positive finite daily entitlement in neurons |
| `DELEGATE_USAGE_CPA_CLAUDE_MANAGEMENT_KEY_FILE` | File containing the Claude instance management key    |
| `DELEGATE_USAGE_CPA_CLAUDE_URL`                 | Claude instance CPA base URL                          |
| `DELEGATE_USAGE_CPA_CODEX_MANAGEMENT_KEY_FILE`  | File containing the Codex instance management key     |
| `DELEGATE_USAGE_CPA_CODEX_URL`                  | Codex instance CPA base URL                           |

Only the selected runtime's URL/key-file pair is used. The account and
management key files contain one nonempty line. Treat the management URL as
trusted configuration and use HTTPS for remote instances. Management redirects
are refused and ambient HTTP proxy settings are ignored. Credentials and account
IDs are never printed, persisted, or passed in argv.

The Python reader uses the shared CPA transport. Unless you set
`CLOUDFLARE_AUTH_INDEX`, it searches the v8 management `config/api-keys/claude`,
`codex`, `openai-compatibility`, and `passthrough` collections. A missing
collection (404) is empty. Discovery now requires the HTTPS origin
`https://api.cloudflare.com` and path `/client/v4` or a descendant on a segment
boundary. The former shell reader also matched HTTP and nondefault ports. An
unrelated Jev/OpenCode base does not match. Duplicate keys count once; exactly
one distinct key with an auth index must remain.

CPA sends `Bearer $TOKEN$` through management `api-call` to
`https://api.cloudflare.com/client/v4/graphql`. The Cloudflare key stays at CPA;
the GraphQL payload contains the account ID and current UTC date. No inference
request is made. The token must be authorized to read Workers AI analytics; the
reader cannot infer its permissions or the daily entitlement. Live Cloudflare
query/response compatibility has not been measured here.

The command prints one version-1 credential-usage envelope. It names pool
`cloudflare`, the selected auth index (as both account name and index), the CPA
binding, and the invocation start time. Plan is null. Balances and bonuses are
empty; credits, grants, accounted spend and reset inventory are unsupported.

The `daily` window lasts 86400 seconds. The query date and next midnight UTC
both come from the invocation start, even if discovery crosses midnight. Used
percentage is neurons divided by the configured limit times 100; remaining
percentage is 100 minus used percentage. An empty group list means zero usage.
Usage above the entitlement now yields an `invalid-utilization` window instead
of negative remaining capacity. GraphQL errors, an account mismatch, invalid
neurons and errors at either HTTP layer fail without printing server payloads.

The owner check runs the checkout CLI against a local CPA endpoint and compares
the complete request sequence and output with separate expected files. CI also
type-checks the reader and invokes the public executable. The structure check
verifies Cloudflare stays out of routing pools and usage techniques. None of
these checks contacts Cloudflare.
