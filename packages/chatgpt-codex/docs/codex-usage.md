# GPT usage

Run `codex-usage` to read the weekly GPT allowance and native credit balance for
one login. With no proxy configured, it reads the local Codex app-server. It
does not sign in. Register the built-in reader with `readerPool = "gpt"`.

For CPA, set both `DELEGATE_USAGE_CPA_CODEX_URL` and
`DELEGATE_USAGE_CPA_CODEX_MANAGEMENT_KEY_FILE`, or package the command with a
`cpa` binding. Pin an `auth_index` if more than one login is enabled. A missing
or ambiguous proxy login is an error, not a reason to use a local login.

The `7d` window is missing if the source reports only a shorter window. Credit
amounts are not dollars. Neither source reports monthly refill or scope in the
balance. To declare terms for a known account, set `GPT_USAGE_ACCOUNT_TERMS` to
JSON, for example:

```json
{
  "accountId": "example",
  "monthlyCredits": {
    "scope": "account",
    "resetsAt": "2026-02-03T00:00:00Z",
    "usable": true
  },
  "weeklyResetPercent": 100
}
```

Only a matching ChatGPT account ID from CPA enables these terms. Without a
match, the balance is still visible. CPA reports the earliest eligible resets up
to the applicable count. Resets that expire at the same moment appear as one
entry with a quantity. Expiry does not establish what a reset restores; a direct
count alone does not establish lots.
