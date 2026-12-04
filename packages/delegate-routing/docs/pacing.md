# Saved Reader observations

`normalize(snapshot, now)` turns saved Reader output into allowance records for
ranking. It runs no Reader command and reads no clock, so the same snapshot and
Unix-second `now` always produce the same result. Collecting Reader output,
deciding what a vendor means by its status, and ranking candidates are separate
layers.

## Register a credential Reader

Set `ai.programs.delegate-routing.credentialUsage."<instance>/<credential>"` in
Home Manager or devenv. Pass the same `credentialUsage` to `mkSkill`. The
packaged manifest has one row per canonical model. Each row keeps the served
spellings and credentials offered by the selected client and API. Without a CPA
client it keeps concrete local pins instead, never family patterns.

```nix
credentialUsage."office/work" = {
  usage = { runtime = "claude"; technique = "usage"; };
  layers = ["subscription" "wallet"];
  readerPool = "claude";
  pin = "account-17";
  meters.week = { baseline = true; layer = "subscription"; window = "7d"; };
  transport = { retries = 1; timeout = 30; };
};
```

`layers` names the layers a launch can reach through this credential. A row
lists each reachable layer once even if two credentials share it. Unregistered
offers and direct pins add no credential layers. A missing or failed Reader
changes the evidence, not the reach. The collector runs each Reader once and
keeps its result with every matching offer.

`pin` is CPA's auth index. Omit it to let the Reader discover a single eligible
account. `readerPool` must match the envelope label. Each meter names its Reader
window and layer. Set `baseline = true` on a `subscription` or `main` meter to
set its normal period. Use `monthly` or a fixed period such as `7d` or `5h`. All
baseline meters that cover the same model must have the same period. Omit
`models` to cover all models this credential offers the client. HTTP requests
default to a 75-second timeout and zero retries.

## Input and output

A snapshot has three parts:

- `routes`: the model identities configured in CPA. Each route has a canonical
  `id`, a nullable `maker`, and the served `model` spelling.
- `pools`: a map of pool registrations. Each registration names the exact
  `readerPool` it accepts and a `limits` map. A limit names its positive
  `capacity`, a `models` list of canonical model ids, `gate` or `pace` role, and
  the exact Reader `window` key that supplies it. Two limits in one pool cannot
  claim the same window.
- `readers`: a map keyed by pool name. Each value is one saved command result:
  an integer `exit`, the Reader's JSON `stdout`, and an optional ISO 8601
  `finishedAt` with an offset. A successful Reader prints the shared
  [usage envelope](../../credential-usage/docs/credential-usage.md#the-envelope).
  The collector checks the pool label and rejects a reported account index that
  contradicts the pin before handing any evidence to a route.

Each window reports a measurement, an invalid reading with a reason, or a
missing meter. A measured window with no reset is usable only when idle (0 used
and 100 remaining) or when a gate has allowance above zero.

`normalize` returns a `Normalized` object:

- `asOf` is the supplied Unix time.
- `routes` is copied unchanged.
- Each pool contains every configured limit, sorted by its id, and a
  `scopeResolved` flag. The flag is true only when the pool's capture parsed,
  named the registered Reader pool, and contained no window outside its
  registrations.
- On success, `envelope` holds the account-checked Reader result, including
  readings outside the registered limits. Balances keep their scope, resets
  their IDs and terms, and spend its credential set and query interval. A cap
  does not require a spend measurement. Missing or rejected evidence has no
  envelope.
- Each limit keeps `capacity`, `models`, and `role`; adds its configured id; and
  supplies `remaining` in capacity units, `windowSeconds` as a duration,
  `enforced`, `status` and a nullable `reason`, with `naturalResetAt` as Unix
  seconds. A versioned success uses the envelope's `observedAt`; failed captures
  and shell captures use `finishedAt` when present and otherwise omit
  `observedAt`.

The Claude and Cloudflare shell projectors supply limit observations, not a
versioned `envelope`.

The status is `valid`, `stale`, `invalid`, or `missing`. A valid enforced limit
has no reason. Other results carry a local reason code so a maintainer can see
why ranking cannot use the allowance without seeing Reader errors or stack
traces.

## The three safety rules

1. Reject a malformed versioned envelope as a whole. A valid `invalid` or
   `missing` window is different: keep its reason and its sibling readings.
2. Keep a measured zero when only timing is invalid. Neither an unknown balance
   nor conflicting meter readings prove exhaustion.
3. Every configured limit always has a result. Missing captures, unreadable
   JSON, a nonzero exit, a pool mismatch, a missing window, and an invalid
   window become `missing` or `invalid` observations with reasons. Only a
   configuration error raises: unknown model ids in registrations and duplicate
   window registrations are rejected before captures are read.

## Vendor modules

Each vendor Reader translates its own status vocabulary into `enforced` and
reports any unavailable meters. Replay projects the same evidence onto the
registered limits without running a Reader or ranking routes.

## Check saved observations

The observation check covers capture attribution, meter bindings and saved gate
and pace observations.

To add a saved observation, create a named directory under
`packages/delegate-routing/checks/pacing/cases/` with an `input.json` and
exactly one expected file. Use `expected.json` for the full normalizer output.
Use `expected-error.json` for a refused configuration: record the `location` and
`validationError`, and include a `control` patch keyed by limit ID that makes
the input valid. Add the case name and the regression it catches to the
`regressions` table in `run_cases.py`.

Build the check with:

```bash
flock /tmp/nat-vm-spike.lock systemd-run --user --scope -q -p CPUQuota=200% -p MemoryMax=6G nix build --max-jobs 1 --cores 2 --no-link -L .#checks.x86_64-linux.delegate-routing-observation-normalize
```

This unversioned snapshot has one 40-unit pace limit with half its allowance
left:

```json
{
  "now": 1794447300,
  "snapshot": {
    "pools": {
      "budget": {
        "limits": {
          "allowance": {
            "capacity": 40.0,
            "models": ["canonical-a"],
            "role": "pace",
            "window": "7d"
          }
        },
        "readerPool": "reader"
      }
    },
    "readers": {
      "budget": {
        "exit": 0,
        "stdout": "{\"account\":{\"auth_index\":null,\"name\":\"fixture\",\"plan\":null},\"balances\":[],\"bonuses\":[],\"pool\":\"reader\",\"windows\":{\"7d\":{\"enforced\":true,\"status\":\"ok\",\"remainingPercent\":50,\"resetsAt\":\"2026-11-19T01:35:00Z\",\"usedPercent\":50,\"windowSeconds\":604800}}}"
      }
    },
    "routes": [{ "id": "canonical-a", "maker": null, "model": "served-fable" }]
  }
}
```

Its whole expected output is:

```json
{
  "asOf": 1794447300,
  "pools": {
    "budget": {
      "limits": [
        {
          "capacity": 40.0,
          "enforced": true,
          "id": "allowance",
          "models": ["canonical-a"],
          "naturalResetAt": 1795052100,
          "reason": null,
          "remaining": 20.0,
          "role": "pace",
          "status": "valid",
          "windowSeconds": 604800.0
        }
      ],
      "scopeResolved": true
    }
  },
  "routes": [{ "id": "canonical-a", "maker": null, "model": "served-fable" }]
}
```

## Allowance ranking

`rank(normalized, policy=None)` in `scripts/pacing.py` returns a `Ranking`: the
original typed `Normalized` snapshot and ordered `Entry` models. Call
`normalize(snapshot, now)` first. The owner tests are the library's callers
today, and there is no ranking command.

`RankingPolicy` has positive finite `idleBaseline`, default 1.0, and a `weights`
map of finite nonnegative numbers; omitted pools weigh 1:

```python
policy = RankingPolicy.model_validate(
    {"idleBaseline": 2.5, "weights": {"budget": 1.5}}
)
ranking = rank(normalize(snapshot, now), policy)
```

Unknown weight keys are refused before entries are produced. Ready scores are
pace times weight; weight zero changes preference without making a ready entry
unavailable. Overflow is refused by the result model.

A pool applies when one of its limits names the route's canonical `id`, while
the served `model` spelling stays separate. Every applicable credential remains
an alternative, and an unmatched route gets one null-pool entry. The lowest pace
across applicable paced limits is restrictive. Ranking sees no raw
`usedPercent`; normalized `remaining == capacity` identifies an idle pace.

For a valid enforced pace with a future reset, the rate is:

```text
remaining / capacity × windowSeconds / seconds until reset
```

The rate is not clipped: half a weekly allowance with half the week left is 1.0,
a full weekly allowance then is 2.0, half a weekly allowance with an hour left
is 84, and 10% of a monthly allowance with half the month left is 0.2.

An idle pace with an absent, equal, or past reset uses `idleBaseline`. There is
no positive remaining time to divide by, and ranking never invents a refill.
Unused valid evidence therefore ranks while stale or invalid positive evidence
stays unusable.

- A positive valid gate does not change pace, and a gate alone supplies no pace.
- Any proven zero blocks readiness; a proven paced zero stays pace zero when
  timing evidence is invalid.
- Missing, invalid, stale, unknown-enforcement, not-enforced, or
  unresolved-scope evidence cannot establish positive pace or readiness.
- Failed and exhausted alternatives remain, with their reasons on the retained
  snapshot's observations rather than global diagnostics.

Entries expose `pace` (restrictive rate or null), `pool` (applicable credential
or null), `score` (weighted pace when ready, otherwise zero), and `state`
(`ready` or `out`). They sort by descending score, ready before out, then pool,
served model, canonical id, and maker (null before strings). Ranking itself has
no session-reserve rule.

The `delegate-routing-allowance-ranking` check reads every case in
`checks/pacing/ranking-cases/`, parses each input and one expected file, and
compares the complete serialized ranking, including its retained snapshot.
Expected errors record the ranking boundary error. Its properties prove that
invalid timing cannot hide a proven paced zero, positive unknown evidence never
becomes ready, overlapping paced limits use the smaller rate, and pool and route
permutations cannot change weighted ordering.
