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

CPA selects only `https://opencode.ai/inference/go` or its subpaths on port 443.

The Reader requires `rolling` and `monthly` and reports them as `5h` and
`monthly`. It ignores `weekly`, which does not limit Go usage. Each window keeps
its own usage, status, reset and duration. If the duration is missing, the
Reader uses five hours for rolling or one UTC calendar month back from the
monthly reset. Go does not report balances, grants, reset inventory or accounted
spend.
