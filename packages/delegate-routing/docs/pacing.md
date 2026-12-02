# Replay saved allowance windows

Run `delegate-routing-plan --replay <captures.json>` with the installed helper.
Replay uses the helper's manifest, the saved capture set and its `asOf` time. It
does not read the current clock, run a Reader, invoke the picker, or need a
launch context. Live planning and `--check-plan` still use their own inputs;
replay does not validate a launch plan.

## Register a credential Reader

Set `ai.programs.delegate-routing.credentialUsage."<instance>/<credential>"` in
Home Manager or devenv. Pass the same `credentialUsage` to `mkSkill` for a
manual setup.

```nix
credentialUsage."office/work" = {
  layers = ["subscription"];
  meters.week = {
    baseline = true;
    layer = "subscription";
    window = "7d";
  };
  pin = "account-17";
  readerPool = "claude";
  transport = { retries = 1; timeout = 30; };
  usage = { runtime = "claude"; technique = "usage"; };
};
```

A meter binds one exact Reader window to a configured layer. Omit `models` to
cover every model this credential offers the client, or list canonical IDs to
scope a meter. Mark the subscription or main window that supplies the pool's
baseline period. Do not mark a nested window as the baseline. Omit `pin` to let
the Reader discover a single eligible account. `readerPool` is the expected
envelope label, not the pool name in the ranking. The latter comes from the
canonical model's maker.

The manifest keeps one row per canonical model, with its served offers and exact
layer-to-Reader/meter bindings. Unregistered offers and direct pins contribute
no credential layers. A registered layer can remain visible without any usable
evidence. Live credential collection shares one command result per Reader across
all its offers.

## Save a capture set

```json
{
  "asOf": "2026-12-08T10:00:00Z",
  "readers": {}
}
```

Use offset-bearing ISO timestamps. `readers` maps `instance/credential` keys
from the manifest to an integer `exit`, the JSON `stdout` string, and optional
`finishedAt`. A missing entry means nothing was captured. Replay checks the pool
label and refuses a reported account index that contradicts the pin. A
successful Reader emits the shared
[usage envelope](../../credential-usage/docs/credential-usage.md#the-envelope);
existing shell Readers use their unversioned window shape and use `finishedAt`
as their observation clock.

## Read the ranking

Replay prints `{ ranked, pools }`. Each pool card shows the shared `asOf`, the
baseline normal rate, the known subtotal, all configured layers and any omitted
layers. Meters show their observed share, period, reset, source, account and
reason when the evidence is unusable. The card for a pool includes layers that
only some of its models can reach.

Divide a usable remaining share by the hours to its next refill. Take the lowest
hourly rate for meters on the same work, sum each counted layer once, and divide
by the pool's normal rate (one baseline period divided by its hours). A missing,
invalid or elapsed timer supplies no rate, even for a full window. An unknown
meter makes its layer's minimum unknown unless a valid sibling proves zero. A
subtotal with no known contribution is null. Replay counts window layers over
their full period, never counts held resets, and applies no floors or cost
multipliers.

A row shows the canonical ID, a served spelling, reachable layer names, rate and
pace. A nested window clamps only the row's pace, not the rate of its reachable
parent layers. Score equals pace. Rows sort by descending unrounded score, then
by pool and canonical ID, with null scores last. Zero remains visible as `out`;
null stays distinct from exhaustion and is not a launch decision.

The `delegate-routing-allowance-ranking` check runs the packaged replay command
on saved December captures and verifies the result and the absence of Reader or
picker calls.
