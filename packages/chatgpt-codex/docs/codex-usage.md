# Codex usage

Run `codex-usage` to print the rate limits and credit balance for one login.
With no proxy configured, it asks the local `codex app-server` for the current
login's limits. It does not sign in.

For CPA, set both `DELEGATE_USAGE_CPA_CODEX_URL` and
`DELEGATE_USAGE_CPA_CODEX_MANAGEMENT_KEY_FILE`, or package the command with a
`cpa` binding. A binding can pin an `auth_index` when an instance has several
Codex OAuth logins. Without a pin the reader requires one enabled login. An
absent or ambiguous proxy login is an error, not a reason to use a local login.

The command prints one credential-usage envelope. Window names follow their
reported durations. A missing balance is unknown, not zero.

The CPA transport selects the login but does not expose its ChatGPT account ID.
Neither WHAM request sends `Chatgpt-Account-Id`. Logins that need that header
require a transport change before the command switches over.

A verified empty reset inventory is `observed`. Nonempty inventory and unknown
inventory both appear as `unsupported`, for different reasons: WHAM reports
counts and expiries without the handle each reset lot requires, and the envelope
has no reason for unknown applicability, unavailable details or unknown
eligibility.
