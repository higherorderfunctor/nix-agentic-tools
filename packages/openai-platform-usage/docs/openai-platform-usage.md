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
      command = ''${lib.getExe reader} --admin-key-file /run/secrets/openai-admin --pool platform --limit 200 --reset-day 1'';
    };
    pools.platform.usage = {
      runtime = "codex";
      technique = "platform-spend";
    };
  };
}
```

Pass the **path** to a runtime file containing the admin key, not the key
itself. Set `--pool` to the pool name. The Reader always reports organization
spend in `accountedSpend`. Without `--limit`, it reports no allowance. Spend
starts on day 1 of each month unless you specify `--reset-day` (1–28, UTC).

An eligible Pro subscription does not automatically activate an API grant. Once
the grant is active, set `--limit` to the amount actually granted to the linked
organization: $100 or $200 for a full billing cycle. Set `--reset-day` to your
billing day. The example assumes a $200 grant that resets on day 1. No API key
can read the grant balance, so the window estimates what remains until the grant
expires at the end of the cycle. At or above the limit, it shows 0% remaining;
`accountedSpend` still reports the full cost.

The first month's grant is prorated, so using the full limit overstates what
remains. Organization spend that the grant does not cover has the opposite
effect: the estimate subtracts it and understates what remains.
