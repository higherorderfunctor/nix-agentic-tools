# OpenCode Go usage

Run `opencode-usage claude` or `opencode-usage codex` to print one JSON usage
envelope. The argument selects the runtime's credentials, not a different set of
allowance windows.

For CPA, set both `DELEGATE_USAGE_CPA_<RUNTIME>_URL` and
`DELEGATE_USAGE_CPA_<RUNTIME>_MANAGEMENT_KEY_FILE`, with `CLAUDE` or `CODEX` in
place of `<RUNTIME>`. The proxy must have one distinct Go key with an auth
index. A partial or unusable proxy configuration fails without trying a direct
key. With neither setting, point `OPENCODE_API_KEY_FILE` at a file containing a
single Go key.

CPA discovery now checks the scheme and port as well as the hostname and path.
The key's base URL must be `https://opencode.ai/inference/go` or a path below
it, on port 443 (the HTTPS default). A key configured only on port 8443 is not
selected.

The Reader reports rolling, weekly and monthly allowances by duration. Each
observed window carries its status, utilization and reset time when known. Go
does not report balances, grants, reset inventory or accounted spend.
