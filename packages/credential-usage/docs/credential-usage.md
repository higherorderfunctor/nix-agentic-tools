# Credential usage

> **Last verified:** 2026-11-26 — the usage envelope is a typed pydantic model;
> consumers install it with the runner and transport through
> `lib.ai.credential-usage.pythonModule`.

This package owns the shared parts of reading a credential's usage. A vendor
owns what to ask its API and what the answer means. The credential owner
supplies the transport. The consumer turns Reader output into decisions.

## What lives here

- `python/credential_usage/runner.py` runs registered Reader commands and
  returns one raw capture or safe failure per registration. Registrations that
  share a command share its final outcome and completion time.
- `python/credential_usage/transport.py` defines the request a Reader sends, the
  `Transport` it sends through, and `DirectHttp`, which keeps one bearer token
  on one origin.
- `python/credential_usage/envelope.py` is the contract a Reader prints: one
  `Envelope` per account and capture. See "The envelope" below.
- `checks/runner` checks envelope validation and process outcomes.
- `lib/default.nix` exposes the Python module builder as
  `lib.ai.credential-usage.pythonModule`.

Keep vendor requests and decoders, Nix options and ranking out of this package.

## The envelope

A Reader prints one JSON `Envelope` on stdout for one account. Its fields:

- `schemaVersion` (1), `pool`, `account` (`auth_index`, `name`, `plan`),
  `binding` (`transport` is `direct` or `cpa`, and the endpoint's origin only,
  so no path or query reaches output) and `observedAt`, the capture's completion
  time in UTC.
- `windows`: required, keyed by the vendor's window id. Report the windows the
  vendor returns; never assume a fixed set. Each is `observed` (used and
  remaining percent, reset, duration, `enforced`), `invalid` (a reason, and a
  measured `remainingPercent: 0` when only the timing is bad) or `missing`.
- Optional inventory: `balances` (credit lots), `bonuses` (reset grants and
  reset lots) and `accountedSpend`. Each has a state in `slotStates`:
  `observed`, `unknown` with a reason, or `unsupported`. Only an observed slot
  can carry entries or claim empty, so a failed read never looks like zero.

An `invalid-utilization` window may retain the vendor's `reportedUsage`: a
`percent` with its out-of-range `used` value, or a `quantity` with `used`,
`limit` and `unit`. Neither is a pacing share. Reset lots keep `quantity`,
`usable`, every `expiresAt` digit and any `target` or `restoredPercent` with its
`basis`, never inferred. A reset `expiresAt` is `YYYY-MM-DDTHH:MM:SS`, any
fraction of a second, then `Z` or `±HH:MM`; Python Readers may pass a UTC
`(datetime, digits)` pair instead. Lots without a `handle` are
`anonymous-reset`, with an `id` hashed from their facts; list identical lots
once. Unknown reset inventory distinguishes applicability, eligibility and
unavailable details.

The spend slot is observed exactly when measured cost is present, including
zero. A cap or switch does not change its state. `accountedSpend` is null
without measured cost. Its optional `interval` gives the actual `startsAt` and
`endsAt` (equal for an empty range). When spend covers a known set of
credentials, `authIndices` lists every queried index once, never the keys.
Report `spendLimit` independently, even at zero: `amount`, `currency` and any
known `resetsAt`. The currency must match any measured spend.

Credit lots keep native amount, unit, scope and expiry. Their `resetsAt` refill
is optional and omitted when unknown. Claude extra usage (#3991) can report
`creditsUsable: false` even when the prepaid read fails. Omit the switch if
unknown.

Strict Pyright checks Reader code. The models reject unknown fields, non-finite
numbers and timestamps without an offset at construction. Consumers decide
whether to spend or hold credits and resets.

## Deadline

The runner kills a Reader at its per-attempt timeout (10 s by default) and
exports that timeout to the Reader as `CREDENTIAL_USAGE_READER_TIMEOUT`.
`DirectHttp` gives each request the smaller of its own timeout and the time
left, less half a second to print. A request with no time left fails at once. So
an optional read that stalls reports its slot `unknown`, and the windows already
read still print. Per-request timeouts default to 10 s, no longer than the
runner's deadline. Standalone callers can set `bound_standalone_calls=True` to
give each request its own wall-clock timeout, even for a trickling response.

## Consumers

Call `lib.ai.credential-usage.pythonModule` with `{ pkgs, python-stack }` and
include its result in that interpreter's `withPackages`. The delegate-routing
helper and CLIProxyAPI transport checks import `credential_usage` this way. This
package owns the Reader output contract; delegate-routing documents how it
replays and paces those captures in
[pacing.md](../../delegate-routing/docs/pacing.md).

CPA supplies the credential transport today, in
`packages/cliproxyapi/usage/transport.py`, and tests it with
`cliproxyapi-usage-transport`. Airlock will supply one, and its UI will read the
same Reader output.

## Checks

`credential-usage-runner` and `credential-usage-types` (strict Pyright, which
also covers `envelope.py`) are the flake checks. The Nix checks import the
installed module. Local runs need `pydantic` and read the checkout:

```bash
python3 checks/runner/test_runner.py
```
