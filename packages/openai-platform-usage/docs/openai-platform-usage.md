# OpenAI Platform organization spend

Use `openai-platform-usage` to read spend directly from OpenAI's organization
costs endpoint. Register the command on an enabled runtime and point the pool at
that technique. This example uses the `codex` runtime:

```nix
let
  reader = config.ai.internal.roots.delegate-routing-content.usageScripts.openai-platform-usage;
in {
  ai.programs.delegate-routing = {
    runtimes.codex.techniques.platform-spend = {
      kind = "usage";
      command = ''${lib.getExe reader} --admin-key-file /run/secrets/openai-admin --pool platform --organization org-example --limit 200 --reset-day 1'';
    };
    pools.platform.usage = {
      runtime = "codex";
      technique = "platform-spend";
    };
  };
}
```

Pass the **path** to a runtime file containing the admin key, not the key
itself. Set `--organization` to the organization ID associated with that key and
the declared grant; the Reader sends it on every cost request and publishes it
as the account name. The caller must ensure the key and grant belong to that
organization. The Reader cannot confirm the key belongs to that organization.

The Reader reports measured organization spend in `accountedSpend`. A declared
`--limit` is published as a USD cap in `spendLimit`. The API exposes no grant
balance, so the grant must be declared. The limit requires `--reset-day 1`, so
the cost query covers the current UTC calendar month. Supply the actual grant
amount for that month, including any partial-month adjustment. Without a limit,
the reset day defaults to 1 and can be set to 1–28. Organization spend can
include costs that a grant does not cover.
