## Kiro feature availability and client settings

> **Last verified:** 2026-11-24 — Kiro CLI 3.6.0 embeds treatment-group rows
> alongside the rollout manifest. Since Kiro CLI 3.1.0, workflows use only the
> `chat.enableWorkflows` client setting. Rollout state retains every manifest
> field except description; coverage rejects unknown fields and requires both
> public and internal treatment to be 100% before preserving the stock package.

Workflows were generally available behind a 100% rollout from **Kiro CLI
2.26.0**. In **3.1.0** the rollout gate is gone: the TUI bundle reads the client
setting alone (`Bo(Ve.CHAT_ENABLE_WORKFLOWS,!1)`, default false) and sends
`workflows={enabled}` to the agent service, whose own default is `off`. The TUI
itself is on by default in 3.1.0 and is no longer a rollout either; only `lite`
remains rollout-gated. Enabling workflows therefore never touches the rollout
patch. The only gate is the global `chat.enableWorkflows` client setting; the
managed launcher always runs the v3 (`kas`) engine the feature lives in. These
facts were measured on 3.1.0 from the TUI bundle and the `kas` workflow
declaration, not inferred from the earlier releases.

```nix
ai.kiro = {
  cli = {
    enable = true;
    workflows.enable = true;
  };
};
```

Home Manager implies
`cli.native.settings.chat.enableWorkflows = lib.mkDefault true`; an explicit
false wins. Devenv cannot deliver this global-only setting: configure it in the
user's `~/.kiro/settings/cli.json` (or `$KIRO_HOME/settings/cli.json`). Shell
entry warns when the friendly switch requests workflows but the global setting
is absent or false. Start a fresh session after changing it; Kiro stores the
workflow choice per session.

### Friendly switches

The switches share declarations and package selection across Home Manager and
devenv; client settings are implied only where the pinned client honors them. A
friendly switch with a rollout feature implies it at default priority.
Explicitly disabling that raw feature while leaving the friendly switch enabled
fails an assertion on both backends.

| `ai.kiro.cli` switch         | Raw rollout feature    | Additional requirement                                                                 |
| ---------------------------- | ---------------------- | -------------------------------------------------------------------------------------- |
| `backgroundExecution.enable` | `background_execution` | Generally available in 3.9.0; no binary patch or client setting.                       |
| `codeToSpec.enable`          | `c2s`                  | Global `chat.enableC2s`; Home Manager implies it, while devenv warns if it is missing. |
| `kvim.enable`                | `kvim`                 | `nvim` on PATH; no editor package is installed automatically.                          |
| `workflows.enable`           | none (3.1.0)           | Global `chat.enableWorkflows`; the rollout entry no longer exists.                     |

The 3.9.0 payload's `background_execution` rollout has 100% treatment and no
segment or channel restriction. Keep or remove an existing
`backgroundExecution.enable = true` without changing package selection on this
pin. Leaving it off does not disable upstream availability.

Kiro 3.1.0 makes the local sandbox available without a rollout (per-run
`--sandbox` still applies), and this package does not deliver its `sandbox.json`
yet, so there is no `sandbox` switch. Kiro's local sandbox feature is separate
from this package's own Linux `buildFHSEnv`, controlled by `cli.useFhsSandbox`.

### Generated rollout options and key bindings

`cli.features.<name>.enable` is generated for every name in the aggregate
`rolloutFeatures` fact under `packages/kiro-cli/extracted/`. Raw switches enable
availability only; they do not imply client settings. For example,
`features.c2s.enable` applies the rollout patch but leaves `chat.enableC2s` to
the caller, while no `features.workflows` switch exists on 3.1.0 because the
rollout entry is gone; `chat.enableWorkflows` is the only workflows gate.

The aggregate `rolloutStates.<name>` facts retain every manifest field except
description, including internal treatment percentage. A rollout site starts with
`"<name>": {`. The matcher skips the treatment-group rows introduced in Kiro CLI
3.6.0 when the whole row contains just a `treatment` field with a list of
strings, which may be empty. `rolloutPatchability.<name>.patchable` records
whether every remaining site matches the shared entry matcher. Enabling a
feature that needs a patch but is measured unpatchable fails at evaluation,
naming that fact. The unmatched-site count remains per platform and is not read
by modules. The owner drift check compares fresh measurements with the committed
facts; there is no hand-copied state table because it adds no human judgment. A
single predicate in `extract/rollout-coverage.nix` derives whether a patch is
needed: 100% public and internal treatment for all users on the stable channel
preserves the stock derivation; omitted internal treatment follows public
treatment, and absent or null segment and channel fields mean all and stable.
Unknown state fields fail evaluation at this reader. Restricted features require
a package exposing `passthru.withRolloutFeatures`. The CI rollout canary patches
every measured patchable feature that still needs a patch to prove byte
feasibility, matching consumer package selection. The package constructor sorts
and deduplicates direct callers' feature lists.

`cli.native.settings.chat.keybindings` generates nullable string options from
every extracted `chat.keybindings.*` setting key. Known keys reject non-string
values; Home Manager also accepts unknown keys through the native JSON freeform
tail. Key bindings use Kiro's own syntax, such as `"ctrl+x"`. Null preserves the
vendor binding. The workspace allowlist decides which settings devenv can
deliver, including key bindings: every key outside it is refused at evaluation
instead of written into a file Kiro ignores. An unrecognized complete file key
produces a spelling warning on both backends and passes through on Home Manager,
preserving forward compatibility there. `cli.allowUnrecognizedSettings`
suppresses intentional spelling warnings without bypassing devenv's workspace
guard; entries that become known warn as stale. Path syntax and literal dotted
key examples are in [settings-shape.md](settings-shape.md). Inspection uses the
registry and workspace facts plus the known key `app.disableAutoupdates` and the
typed `telemetry.enabled` option; it does not infer a nested schema for
object-valued settings.

### The scope boundary comes from the pinned client

The TUI merges project-local `.kiro/settings/cli.json` over the global file
through an allowlist. `chat.enableC2s` and `chat.enableWorkflows` are absent
from the pinned allowlist. Home Manager writes the global file; devenv writes
the project file, so devenv cannot satisfy those gates itself.

The aggregate `workspaceOverridableSettings` fact under
`packages/kiro-cli/extracted/` is extracted by `kiroSettingsExtractScript` in
`packages/kiro-cli/lib/packaging.nix`. The extractor materializes the shipped
TUI in the Nix build sandbox and finds the registry, allowlist and merge by
their contents rather than minified names. Missing or ambiguous anchors fail
extraction. Module checks compare declarations, rollout state and key-binding
names with the aggregate and verify the scope difference on both backends.

`KIRO_ENABLED_FEATURES` remains an unreliable override: the Rust chat binary
recomputes it before spawning the TUI. Restricted features use the embedded
rollout manifest patch; workflows need no such override.

## Workflow prompt facts

`extract/prompts.mjs` finds the three workflow prompts in the KAS bundle:
`workflow.orchestration`, `agents.workflow.creator` and
`agents.workflow.planner`. It parses the bundle and never runs it. Each prompt
is found by what it is (a heading, an agent id in the registration table), not
by a minified name, and a prompt that is missing or not one plain string fails
the run naming its key.

The extractor refuses concatenation, a heading passed as a call argument, nested
assignment, later append and table reassignment. It also refuses direct and
parenthesized `eval` calls and `with`. A call to the identified parser must have
the recognized registration shape; an unsupported argument or unresolved row ID
fails extraction even if both workflow agents were found. These checks do not
prove whole-program data flow. Observing what reaches the model needs a later
offline recorder. The extractor does not use CodeQL because of the license.

`extracted/` commits three things per prompt: the literal's kind, its UTF-8 byte
start and end in `acp-server.js`, and the SHA-256 of the decoded text. It does
not commit the text. `@kiro/agent` is AWS-IPL, so the prompts stay out of the
repository and out of the cache; the spans and digests are enough to tell when
one changed and where to look.

`kiro-cli-extracted` fails when a new release moves or edits a prompt, because
the fresh digest and span no longer match the committed ones. The failure prints
the diff and the regenerate command. `kiro-prompt-extract` runs the extractor on
synthetic bundles and on the pinned bundle. Downstream, #3969 also refuses a
scoped replacement unless its match occurs exactly once.
