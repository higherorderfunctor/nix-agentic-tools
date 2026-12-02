# z.ai usage

Run `zhipuai-usage claude` or `zhipuai-usage codex` to print the plan and quota
windows for that runtime. The command prints one credential-usage envelope. An
unused window can have no reset time; an active window must have one.

The quota reply gives each window a unit count and a unit, and no role field, so
the Reader identifies a quota by that measured length: a five-hour quota is
`5h`, a weekly quota is `7d`, and a quota of 28 to 31 days is `monthly`,
whatever order the rows arrive in. Each keeps its own usage and reset. If two
quota rows resolve to the same window name, neither is the meter: the Reader
reports that window as `invalid` with reason `conflicting-meter` instead of
keeping one row. That covers two rows of the same length and two different
lengths inside the monthly range, such as 28 and 30 days. Other lengths are
labelled by their exact duration.

For CPA, set `DELEGATE_USAGE_CPA_<ROUTE>_URL` and
`DELEGATE_USAGE_CPA_<ROUTE>_MANAGEMENT_KEY_FILE`, where `<ROUTE>` is `CLAUDE` or
`CODEX`. Discovery must find one distinct key for `https://api.z.ai` across the
Claude, Codex and OpenAI-compatible collections. The bash reader matched the
hostname alone; the new reader also matches the scheme and port. A key
registered under a nondefault port no longer matches. Use a management key file
containing one key with at most one trailing newline.

If neither CPA setting is present for the requested route, the reader uses
`ZAI_API_KEY_FILE` directly. `ZAI_API_BASE` overrides the direct request base.
An incomplete CPA pair or failed discovery never falls back to the direct key.

Unlike the bash reader, the direct route ignores proxy environment variables
such as `HTTPS_PROXY` and `ALL_PROXY`. It connects to the endpoint itself. If
your network requires a proxy, configure CPA with access to z.ai instead.
