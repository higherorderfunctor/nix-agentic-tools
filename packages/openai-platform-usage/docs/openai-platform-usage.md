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
      command = ''${lib.getExe reader} --admin-key-file /run/secrets/openai-admin --pool platform --reset-day 15'';
    };
    pools.platform.usage = {
      runtime = "codex";
      technique = "platform-spend";
    };
  };
}
```

Pass the **path** to a runtime file containing the admin key, not the key
itself. Set `--pool` to the pool name. Choose a monthly reset day from 1 to 28;
the window starts at midnight UTC on the most recent reset.

Read `accountedSpend` from the command's output envelope. The routing helper
leaves this pool unmeasured: spend alone does not tell it how much is left.
