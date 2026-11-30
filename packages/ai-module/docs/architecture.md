# ai-module architecture decisions

> **Last verified:** 2026-11-29 — the vetted layer, secret, service, instance
> and claim decisions live here; Home Manager on Darwin runs `ai.services` as
> launchd agents.

## Files and activation

- **Files use layer 2.** `ai.files` owns normalization, delivery and retirement;
  backend file sinks have one writer. See `packages/ai-module/docs/DESIGN.md`,
  layer 2.
- **Finite activation uses layer 3.** `ai.activation` orders commands through
  abstract points and adds strict shell execution. See
  `packages/ai-module/docs/DESIGN.md`, layer 3.
- **Owner declarations use layer 1.** Write `ai.<owner>.files` and
  `ai.<owner>.activation`; one owner helper preserves module priorities and
  gates delivery. See `packages/ai-module/docs/DESIGN.md`, layer 1.

## Services and instances

- **Long-running services use `ai.services`.** Declare a daemon under
  `ai.<owner>.services`; `packages/ai-module/lib/services.nix` lowers it to
  systemd user units, launchd user agents or devenv processes. It reads store
  paths and secrets at start, never engine-written files. One-shot jobs and
  file-watch units are outside this surface; glab keyring keeps its native
  mechanism.
- **Home Manager on Darwin runs services as launchd agents.** Each enabled
  service becomes `launchd.agents.<name>` running the same launcher devenv
  execs, so environment, rendered files and secret handling stay one definition.
  What launchd cannot do (a start limit, starting after the secret provider,
  restarting when a trigger file changes) produces one warning per gap naming
  its services, rather than differing silently. See `hmAgents` and `launchdGaps`
  in `packages/ai-module/lib/services.nix` and
  `packages/ai-module/docs/DESIGN.md`, Services.
- **Rendered service files use `serviceEntry.files`.** A daemon that reads
  secrets from a config file declares `files.<key>` on its `ai.services` entry:
  JSON content with `{$NAME}` placeholders, the redact references that fill
  them, and the variable that carries the path. The generic launcher renders the
  file at each start, so secrets stay out of the store and no tool needs a
  secret-file patch or its own start script. A file may set `schema` to a JSON
  Schema path. Both backends build the template with `check-jsonschema` before
  the service can start. The check covers placeholders, not runtime secrets. See
  `packages/ai-module/lib/services.nix` and `packages/ai-module/docs/DESIGN.md`,
  Services.
- **Secret files are delivered by `ai.services`.** A setting that wants the path
  of a file holding a secret is typed `redact.types.secretFile`; the consumer
  still writes a redact reference. The service launcher writes the value to a
  0600 file in the service's runtime directory and delivers that path, and
  restart triggers and provider ordering come from the reference as before. An
  owner never copies a key to disk, probes a key file or wires its trigger by
  hand, and a secret-file value reaching any other launcher fails evaluation.
  See `lib/redact/default.nix`, `packages/ai-module/lib/services.nix` and
  `dev/fragments/redact/redact.md`.
- **Secret readiness is one provider registry.** Declare a secret provider once
  in `ai.activationOrder.secretProviders` with its activation nodes and its user
  unit; activation's `secrets` point and `ai.services` units both read it. A
  unit that reads a reference or a restart-trigger file wants and orders after
  the provider units and starts with the target the provider's own unit uses,
  read from the evaluated unit; Home Manager adds sops-nix by default. Home
  Manager's post-reload service check reads the same units' last results. A
  hardcoded provider name or a second ordering mechanism would drift. See
  `packages/ai-module/lib/secrets.nix` and
  `packages/ai-module/lib/services.nix`.
- **Tool instances use the instances helper.** A tool with typed settings that
  runs as a daemon declares `ai.<owner>.instances.<name>` through
  `packages/ai-module/lib/instances.nix`: one service and port claim per
  instance, its settings rendered through `serviceEntry.files`, the same owner
  module on Home Manager and devenv. Selecting an owner's instance by name goes
  through its `select`; an inference selection names an instance across owners,
  so it looks the name up in the inference registry instead. This keeps every
  instance-shaped tool on one option shape and one lowering. See
  `packages/ai-module/docs/DESIGN.md`, Services.

## Claims

- **Exclusive resources use claims.** Owners register `ai.claims.<group>.<key>`
  for paths, ports and services; one registry validates all groups. Owners never
  assert uniqueness, and adding a group needs no validation code. See
  `packages/ai-module/modules/common.nix`.

## Static catalog

- **Owners contribute identities and offers.** `ai.catalog.models` holds maker
  and evidence lists; `ai.catalog.vendors` declares either a finite list or a
  maker-wide offer. Core imports only its types and generic libraries. Each
  owner loads its own facts and defaults individual fields, so evidence merges
  and contradictory makers fail. Adding an owner or vendor never requires a core
  import. See `packages/ai-module/docs/catalog.md`.
- **CPA reads the merged catalog for credential defaults.** Vendor facts flow
  through static contributions into the merged catalog, then into CPA's existing
  provider constructor. Served spellings and transport metadata stay with CPA
  through `ai.cliproxyapi.servedModels`; standalone callers use the same
  constructor with vendor-owned defaults. Static contributions read neither
  merged catalog configuration nor credentials. Credentials, pools, routing and
  overlap policy are outside the catalog.
