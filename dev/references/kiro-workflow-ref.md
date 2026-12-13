# Building Kiro Workflows

> **Last verified:** 2026-12-13 — reran the claims marked “Measured on 3.10.2”
> on Kiro CLI 3.10.2. Bundle claims still come from the 3.9.0 (`@kiro/agent`
> 0.66.153) workflow schema and vendor steering. Older runtime observations cite
> the 2.16.0 measurements in `kiro-workflows.md`.

This is how to write a Kiro workflow that does what you meant: the definition
format, steps that run a program instead of a model, watchers, output gates,
`send_message`, resume, and a worked drain example. It is for a person or an
agent writing a `.workflow.json` by hand or briefing the workflow creator.

Each claim says where it comes from:

- **3.9 bundle** — read from the 3.9.0 package's runtime schema
  (`acp-server.js`) or its vendor steering under `share/kiro/vendorSteering/`.
  Read, not run.
- **Measured on 3.9** — an offline run recorded in
  `packages/delegate-routing/docs/delegates/` (`tools.md`,
  `control-surfaces.md`, `lifecycle.md`).
- **Measured on 3.10.2** — an offline replay of the cited case in the
  [Kiro probe index](../../packages/delegate-routing/probes/delegates/kiro/README.md).
- **2.16.0** — a live run recorded in [`kiro-workflows.md`](kiro-workflows.md).
  Unverified on 3.9.

## 1. Enabling workflows

Workflows need the v3 (`kas`) engine, which the managed launcher always runs,
and the global `chat.enableWorkflows` client setting:

```nix
ai.kiro.cli.workflows.enable = true;
```

Home Manager implies the setting at default priority; devenv cannot write this
global-only key and warns when it is missing. Set it in
`~/.kiro/settings/cli.json` (or `$KIRO_HOME/settings/cli.json`) and start a
fresh session, because the engine stores its workflow choice per session. The
setting alone is enough headless (`pr-hl-wf`, measured on 3.10.2). Other feature
switches are in
[`workflow-gating.md`](../../packages/kiro-cli/docs/workflow-gating.md).

With workflows on, the root session gets `run_workflow` instead of
`invoke_sub_agent` (`pr-hl-wf` and `pr-acp-wf`, measured on 3.10.2). Step
sessions never get `run_workflow`, so a step cannot start a workflow (3.9
bundle).

Kiro does not create a `.kiro/workflows/` directory. It reads recipes from
`<workspace>/.kiro/workflows/`, `~/.kiro/workflows/` and a cloud replica once
you put them there.

## 2. The definition

A workflow is one JSON (or YAML) object (3.9 bundle):

```
{ name, description?, inputs?, modelId?, effortLevel?, steps[] }
```

| node       | required                                                                                  | optional                                                                                                            |
| ---------- | ----------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------- |
| `step`     | `id`, `agent`, `prompt`                                                                   | `artifacts`, `captureOutput` (default true), `completion`, `modelId`, `effortLevel`, `onModelNotOffered: "inherit"` |
| `sequence` | `id`, `steps`                                                                             |                                                                                                                     |
| `parallel` | `id`, `branches`, `joinPolicy` (`all`, `allSettled`, `any`)                               |                                                                                                                     |
| `repeat`   | `id`, `steps`, `maxIterations` (1–1000), `onMaxIterations` (`abort`, `continue`, `pause`) | one of `stopCondition`, `stopWhen`                                                                                  |
| `watch`    | `id`, `handler`                                                                           | `config`, `idleTimeoutSec`                                                                                          |
| `include`  | `id`, `path`                                                                              | `inputs`; expands to a `sequence` with ids prefixed `<include id>/`                                                 |

An `include` expands when the definition loads, before schema validation, both
on the creator's save and when you launch a hand-written recipe file
(`loadRecipeFileWorkflow` calls `expandWorkflowIncludes`, then `Wf.safeParse`).
A bad include fails the launch with "has invalid include nodes" (3.9 bundle,
read statically, not run).

Limits the validator enforces (3.9 bundle): 50 `step` nodes (wrappers are free,
included steps count), nesting depth 8, unique ids, and at most one of
`stopCondition` and `stopWhen`. A `repeat` with neither runs to `maxIterations`.

Changes from the 2.16-era notes that break old definitions:

- The step-level `input` field is gone. Validation says: "embed the data in
  `prompt` via {{...}} template references".
- `prompt` is required on every step.
- `run_workflow` no longer takes an inline workflow object. It takes
  `workflowPath` or a `workflowPrompt` brief for the creator.
- `update_workflow` `replace_remaining` no longer takes inline steps.

### Launch forms

`workflowPath` takes `bundled://<name>`, `agent://<name>` (one agent as a
one-step workflow, with a required `prompt` input), or an absolute path to a
`.workflow.json`, `.workflow.yaml` or `.workflow.yml` in a workspace, user or
cloud recipe root. `inputs` are strings for template variables.
`generated://<id>` refs belong to the creator step; do not launch them yourself
(3.9 bundle). The `run_workflow` tool description lists the bundled recipes and
the agent catalog.

### Templates

| reference              | resolves to                                                                   |
| ---------------------- | ----------------------------------------------------------------------------- |
| `{{name}}`             | a workflow input                                                              |
| `{{<id>.output}}`      | an earlier step's or watch's captured output (`steps.<id>.output` also works) |
| `{{previous.output}}`  | the preceding sibling's output                                                |
| `{{artifacts.<name>}}` | a path an earlier step declared in `artifacts`                                |

A reference must name a producer that runs strictly earlier; a later sibling or
a concurrent `parallel` branch fails validation with "does not run before it".
Captured output reaches a prompt wrapped in a random-nonce envelope and can be
empty under a cheap model, so treat it as text for an agent to read, not a value
to compute on (2.16.0, `kiro-workflows.md` §3.3, §7.3).

## 3. Steps that run a program

A `watch` node runs without a model. Three handlers are registered in 3.9 (3.9
bundle). Two of them make a node out of a command:

| handler              | runs                                        | finishes when                               | output (`{{<id>.output}}`)                                                      |
| -------------------- | ------------------------------------------- | ------------------------------------------- | ------------------------------------------------------------------------------- |
| `background-process` | `config.command` once, as a managed process | the process exits                           | JSON with `status`, `exitCode`, `signal`, `outputTail` (last `outputTailLines`) |
| `command`            | `config.command` once per poll              | the program prints a non-`idle` outcome     | the `payload` string the program printed                                        |
| `github-pr`          | `gh pr view` per poll                       | new activity, or the PR is merged or closed | PR state, new comments and reviews, check rollup                                |

The vendor creator steering documents only `command` and `github-pr`, so the
creator will not choose `background-process` unless your brief names it.

Both command handlers spawn through the permission policy of the session that
launched the run. A headless run therefore needs that command trusted, or the
watch fails with the refusal reason.

### `background-process`: run once, report the exit

Use it for a build, a test suite, or any check whose exit code is the answer. A
non-zero exit does not fail the node; the step after it reads the exit code:

```json
{
  "type": "sequence",
  "id": "test-and-fix",
  "steps": [
    {
      "type": "watch",
      "id": "tests",
      "handler": "background-process",
      "config": {
        "command": "make check",
        "cwd": "/repo",
        "outputTailLines": 60
      }
    },
    {
      "type": "step",
      "id": "fix",
      "agent": "wf-coder",
      "prompt": "This is the JSON result of `make check` in /repo:\n{{tests.output}}\nIf exitCode is 0, reply DONE and change nothing. Otherwise fix the failures it shows, using git -C /repo for every git command."
    }
  ]
}
```

A standalone watch like `tests` above is not the shape the vendor steering
shows, which always puts a watch inside a `repeat` with `stopWhen`. The engine
completes a watch node on its first non-`idle` poll either way, but the
standalone shape is unmeasured.

### `command`: a polling program with a JSON contract

The engine runs `config.command` through the session's default shell with the
workspace as its directory, and writes one JSON object to its stdin:

```json
{
  "cursor": null,
  "config": { "report": "/repo/.agents/tasks/x/review.json" },
  "workspacePath": "/repo",
  "additionalDirectories": []
}
```

`config` here is every config key except `command`, with `{{templates}}`
resolved. `command` itself must be one static line: a `{{` in it, or an `args`
key, fails validation. The program prints one JSON object to stdout:

```json
{ "outcome": "terminal-state", "cursor": null, "payload": "any string" }
```

`outcome` is `idle`, `new-activity` or `terminal-state`, and `cursor` is
required (return `null` when you keep no position). The exit code decides the
rest:

| result                         | effect                                                  |
| ------------------------------ | ------------------------------------------------------- |
| exit 0, valid JSON, `idle`     | poll again after `pollIntervalSec` (min 10, default 60) |
| exit 0, non-`idle`             | the node completes with `payload` as its output         |
| exit 0, stdout not valid JSON  | the node fails                                          |
| exit 2                         | the node fails ("invalid input"), with the stderr tail  |
| exit 126 or 127                | the node fails (not executable, or not found)           |
| any other non-zero, or timeout | treated as `idle`; the next poll retries                |

`commandTimeoutSec` bounds one poll. `idleTimeoutSec` on the node ends the watch
as terminal after that long without activity.

## 4. Watchers

A watcher is a `watch` inside a `repeat` whose `stopWhen` is
`"<watch id>.terminal"` (3.9 bundle):

```json
{
  "type": "repeat",
  "id": "pr-loop",
  "maxIterations": 200,
  "onMaxIterations": "pause",
  "stopWhen": "wait.terminal",
  "steps": [
    {
      "type": "watch",
      "id": "wait",
      "handler": "github-pr",
      "config": { "url": "https://github.com/<owner>/<repo>/pull/<number>" }
    },
    {
      "type": "step",
      "id": "respond",
      "agent": "wf-pr-responder",
      "prompt": "Respond to this PR activity:\n{{wait.output}}"
    }
  ]
}
```

`github-pr` needs `url` or `prRef` in `config`. `url` is the PR's URL or its
bare number. For a PR the run itself opens, use `prRef`: a path, absolute or
workspace-relative, to a JSON file whose top-level `url` is the PR's URL,
written by an earlier step, for example "after `gh pr create`, write
`{"url": "<PR url>"}` to /repo/.agents/tasks/run/pr.json". A missing file, an
empty `url`, or a path outside the workspace roots fails the poll before `gh`
runs, so none of them reads as `idle` (3.9 bundle, read statically, not run).

Each iteration blocks in the watch until it reports activity, runs the step with
that payload, then loops. `terminal-state` ends the loop after that iteration.
For `github-pr`, terminal means merged or closed, not "CI finished". Activity by
the `gh` identity does not wake it; `ignoreAuthors` silences other logins. A
failing or unauthenticated `gh` reads as `idle`, so a broken watch looks quiet
rather than failing (2.16.0, `kiro-workflows.md` §7.7).

## 5. Gating what a node produces

3.9 has no per-node output schema; `outputSchema` in the bundle belongs to MCP
tools. A step's prose output is not checked. To enforce a shape, have the step
write a file and gate on that file:

- **`stopCondition.fileCheck`** `{ path, jsonPath, value }` stops a `repeat`
  when the JSON at `path` has `value` at `jsonPath`. `jsonPath` is a dotted key
  path (`verdict`, or `$.verdict`); bracket syntax is rejected. `value` is
  required, and an array `value` means "any of these" (3.9 bundle).
- **`stopCondition.completionSignal`** (`success`, `need_input`, `error`) stops
  on the last step's `send_message` signal. `containsText` and the
  `"{{<id>.output}} contains <text>"` form of `stopWhen` match captured output,
  which can be empty (§2).
- **A `command` watch that validates the file** turns a schema into a hard gate,
  because exit 2 fails the node.

`fileCheck.path` must resolve inside the run's workspace roots. A literal path
outside them fails validation; the error names `additionalDirectories` as the
only other allowed root, and only an ACP client can set that field. This is a
different check from the FHS bubblewrap sandbox, which knows nothing about
workspace roots. A `{{template}}` path the validator could not resolve skipped
the check on 2.16.0 and then never matched, so the loop ran to its cap
(`kiro-workflows.md` §7.1).

The gate below is a review loop whose reviewer must write `review.json`, plus a
validator that fails the run if the file has the wrong shape. Its reviewer's
`send_message` call follows the 3.9 source and is unverified: no replay has
observed `parent` receive it or the step advance (§6).

```bash
#!/usr/bin/env bash
# check-review.sh — a `command` watch: fail the node unless review.json matches.
set -euETo pipefail
shopt -s inherit_errexit 2>/dev/null || :

report="$(jq -r '.config.report')"   # the engine's JSON arrives on stdin
# One parse: the value that passes the shape check is the value emitted.
# -s reads the whole file as one array, so empty input or two objects fail too.
jq -cs '
  def text: type == "string" and length > 0;
  if length == 1 then .[0] else error("expected exactly one JSON object") end
  | if type == "object"
     and (.verdict == "APPROVED" or .verdict == "CHANGES_REQUESTED")
     and (.reviewDoc | text and startswith("/"))
     and (.findings | type == "array"
          and all(.[]; type == "object" and (.file | text) and (.issue | text)))
     and (.verdict == "APPROVED" or (.findings | length > 0))
  then {outcome: "terminal-state", cursor: null, payload: .verdict}
  else error("does not match the review gate shape") end' "$report" || exit 2
```

```json
{
  "type": "repeat",
  "id": "build-loop",
  "maxIterations": 2,
  "onMaxIterations": "pause",
  "stopCondition": {
    "fileCheck": {
      "path": "/repo/.agents/tasks/x/review.json",
      "jsonPath": "verdict",
      "value": "APPROVED"
    }
  },
  "steps": [
    {
      "type": "step",
      "id": "code",
      "agent": "wf-coder",
      "prompt": "<task>. If /repo/.agents/tasks/x/review.json exists, fix every finding in it."
    },
    {
      "type": "step",
      "id": "review",
      "agent": "semantic_reviewer",
      "prompt": "Review the diff. Write your full review to an absolute path, then write /repo/.agents/tasks/x/review.json as {\"verdict\": \"APPROVED\" | \"CHANGES_REQUESTED\", \"findings\": [{\"file\": \"<path>\", \"issue\": \"<what to change>\"}], \"reviewDoc\": \"<that absolute path>\"}, with at least one finding when you request changes. Convey your verdict only by writing that file. When you finish, always call send_message with sessionId \"parent\" and severity success."
    },
    {
      "type": "watch",
      "id": "gate",
      "handler": "command",
      "config": {
        "command": "bash /repo/scripts/check-review.sh",
        "report": "/repo/.agents/tasks/x/review.json"
      }
    }
  ]
}
```

Two loop hazards measured on 2.16.0. A `repeat` is a do-while: a gate file left
by an earlier run stops the loop after one iteration and the run reports
success, so give each run a fresh directory or delete the file first. And after
an interrupted step is resumed, an earlier step of the same iteration runs
again, so the coder must decide "first pass or fix pass" from the repository,
not from whether `review.json` exists (`kiro-workflows.md` §7.1, §7.4).

## 6. `send_message`

Steps report through `send_message`, and the severity drives the step (3.9
steering; `error` and `warning` measured on 2.16.0, `kiro-workflows.md` §4.3):

| severity  | effect                                        |
| --------- | --------------------------------------------- |
| `success` | the step completes and the run advances       |
| `warning` | the run pauses until someone answers the step |
| `error`   | the step fails                                |
| `info`    | a progress note; no lifecycle effect          |

- A step addresses the orchestrator with `sessionId: "parent"` (3.9 source). A
  call that names no destination fails with "give sessionId, or sessionIds with
  at least one session" (`pr-hl-wf`); delivery to `parent` was not replayed. The
  orchestrator answers a waiting step by calling `send_message` with that step's
  session id, which the notification and `inspect_workflow` both carry.
- A step inside a review loop must signal `success` whatever its verdict and
  carry the verdict in the gate file. `error` fails the loop and `warning`
  pauses it.
- A step that ends its turn without signalling is prompted to continue. After 3
  such attempts the run pauses: "Step could not be continued after 3 consecutive
  attempts; the run is paused and can be resumed." (3.9 bundle).
- Steps sent `success` notifications even when told not to call `send_message`
  (2.16.0). Tolerate them.

## 7. Pause, resume and changing a running run

`run_workflow` returns at once. End the turn and act on the notification; do not
`sleep` or poll `inspect_workflow`. A completion notification means the run
finished, not that the work succeeded, so check the outcome yourself (§8).

`update_workflow` has three actions (3.9 bundle):

| action              | effect                                                                                                                                                           |
| ------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `update_status`     | from the parent with no `nodeId`: `paused`, `running` (resume) or `aborted`; from a step: its own `completed` or `failed`; with a `nodeId`: end that paused node |
| `extend_repeat`     | grant `additionalIterations` to a `repeat` paused on `maxIterations`, and resume                                                                                 |
| `replace_remaining` | intended to replace every step after the current one, from a `workflowPrompt` or a `generated://` `workflowRef`                                                  |

To continue a `repeat` paused on `maxIterations`, use `extend_repeat`. A plain
resume paused it again on 2.16.0; that is unverified on 3.9. ACP hosts have the
same verbs under `_kiro/workflow/*`, and `_kiro/workflow/resume` accepts
`extendRepeat: {nodeId, additionalIterations}` (3.9 bundle). ACP pause and
resume (`codex:R4`) and `_kiro/workflow/cancel` (`judge:k-wfctl`) were measured
on 3.10.2. Cancelling the parent turn leaves runs going.

`replace_remaining` reached only the top-level `steps[]` on 2.16.0: when the
whole workflow was one `sequence`, the "replacement" was appended instead
(`kiro-workflows.md` §5.1). The 3.9 effect and nested-node boundary are unknown.

## 8. Worked example: drain a goal across parallel shards

A `plan` step splits the goal into tasks and assigns each task to exactly one
shard before the fan-out. Each branch is then a `repeat` that does one of its
tasks per iteration and stops when its own state file says `drained`. The prompt
carries the whole read-modify-write protocol and the state file holds progress,
so no iteration depends on an earlier conversation. A `verify` step after the
join checks the combined result. The example derives from the 3.9 source and is
unverified: its steps advance only through `send_message` calls to `parent`, and
no replay has observed that delivery or the step transition (§6):

```json
{
  "name": "drain",
  "inputs": { "goal": "prompt" },
  "steps": [
    {
      "type": "step",
      "id": "plan",
      "agent": "wf-coder",
      "prompt": "Goal: {{goal}}\n\nSplit the goal into tasks. Write /repo/.agents/drain/tasks.json as {\"tasks\": [{\"id\": \"t01\", \"shard\": 1, \"files\": [\"/repo/...\"]}]}: every task names the files it edits, shards 1 to 5 take tasks round-robin, and no file belongs to two shards. Change nothing else.\n\nWhen you finish, call send_message with sessionId \"parent\" and severity success."
    },
    {
      "type": "parallel",
      "id": "drain",
      "joinPolicy": "allSettled",
      "branches": [
        {
          "type": "repeat",
          "id": "shard-01",
          "maxIterations": 50,
          "onMaxIterations": "abort",
          "stopCondition": {
            "fileCheck": {
              "path": "/repo/.agents/drain/shard-01.json",
              "jsonPath": "drained",
              "value": true
            }
          },
          "steps": [
            {
              "type": "step",
              "id": "shard-01-item",
              "agent": "wf-coder",
              "effortLevel": "low",
              "prompt": "Goal: {{goal}}\n\nYou are shard 1 of 5. Your tasks are the entries of /repo/.agents/drain/tasks.json with \"shard\": 1. Your state file is /repo/.agents/drain/shard-01.json, a JSON object {\"items\": [{\"id\": \"t01\", \"done\": false}], \"drained\": false}.\n\nIf the state file does not exist, start from one item per task of yours, each \"done\": false; you may have none. Then, if any item has \"done\": false, take the FIRST one, do that task by editing only the files it lists, and mark it \"done\": true. Finally set \"drained\" to true exactly when no item with \"done\": false remains, and write the state file.\n\nWrite only your tasks' files and your own state file. Never edit tasks.json; four other shards work at the same time.\n\nWhen you finish, call send_message with sessionId \"parent\" and severity success."
            }
          ]
        }
      ]
    },
    {
      "type": "step",
      "id": "verify",
      "agent": "wf-coder",
      "prompt": "Goal: {{goal}}\n\nRead /repo/.agents/drain/tasks.json and every /repo/.agents/drain/shard-*.json. Every task id must appear in exactly one shard file, in its assigned shard, marked done. Then check that the goal is met in /repo. Change nothing.\n\nIf both hold, call send_message with sessionId \"parent\" and severity success. Otherwise call it with sessionId \"parent\" and severity error, naming each missing or unfinished task id and each unmet part of the goal."
    }
  ]
}
```

The other four branches differ only in the shard number. Generate them with a
script rather than by hand, because the definition has no way to repeat a branch
over a list.

Why each setting is what it is:

- **`plan` before the fan-out** gives the shards one task list and disjoint
  files. Without it five agents each guess their "share" of the goal, and the
  shards overlap or leave gaps while each reports `drained`.
- **`verify` after the join** is the only check of the combined result; a
  shard's `drained` says only that its own list is done. Delete
  `/repo/.agents/drain/` before each run, or old state files stop the shards at
  once (§5).
- **`allSettled`** keeps one failing shard from killing the others. The run
  still ends `failed`, and a step after the join does not run under `all` or
  `allSettled` (2.16.0, `kiro-workflows.md` §7.7). `any` aborts the losers
  mid-flight.
- **`onMaxIterations: "abort"`** fails a shard that cannot finish. `continue`
  marks an exhausted repeat completed, which looks the same as a drained one;
  use it only when a later step checks the result.
- **`effortLevel: "low"`** is cheap per item, but do not pin a cheap model on a
  step whose captured output a later step reads (2.16.0, `kiro-workflows.md`
  §7.3).
- **The file is the channel.** This example keeps durable progress in files,
  templates and artifacts. The 3.9 source also lets a step `send_message` its
  parent or another session in the same run (`authorizeSendMessageTarget`, §6);
  step-to-step delivery was not replayed.

To take tasks off a shared queue instead of fixed shards, use the queue-pull
pool in `kiro-workflows.md` §9: workers as nodes, tasks as files claimed by an
atomic `mv`, a premature-drain guard, and a verify step that asserts the queue
is empty. On 2.16.0 a pool with `continue` completed green with 25 of 43 tasks
undone, which only that verify step caught.

Three prompt lines changed outcomes on 2.16.0, and `kiro-workflows.md` quotes
them: an anti-skip line for looping steps that are idempotent (§7.2), a line
telling a step to ignore steering meant for the orchestrator (§8.2), and
absolute paths with `git -C` because step agents run in the parent workspace
(§8.5).

## 9. Checking the vendor steering against the engine

The orchestrator and the creator follow the vendor steering, so a wrong claim
there becomes a wrong workflow. Read the steering and the schema from the same
package:

```bash
# acp: the acp-server.js that KIRO_KAS_SERVER_PATH names in the package's
# bin/kiro-cli wrapper (a kiro-cli-kas store path on Nix).
kas=${acp%/node_modules/*}
ls "$kas"/share/kiro/vendorSteering/  # workflow.orchestration.txt, agents.workflow.*.txt
python3 -I - "$acp" <<'PY'
import sys
src = open(sys.argv[1], encoding="utf-8", errors="replace").read()
i = src.find("maxStepNodes:")
print(src[i - 120:i + 80])  # the validator limits and the constants they name
PY
```

Then compare each concrete claim with the schema and with a run:

| steering says                                               | engine (3.9 bundle)                                          | status             |
| ----------------------------------------------------------- | ------------------------------------------------------------ | ------------------ |
| 50 step nodes, depth 8                                      | same constants                                               | agrees             |
| watch handlers are `github-pr` and `command`                | `background-process` is also registered                      | steering omits one |
| every path absolute, `fileCheck.path` included              | a relative path resolves against the workspace root (2.16.0) | see below          |
| an unknown `modelId` passes validation, fails at first call | consistent with 2.16.0                                       | unverified on 3.9  |
| a plain resume of an exhausted repeat pauses again          | consistent with 2.16.0                                       | unverified on 3.9  |

The absolute-path rule fails for a sibling worktree outside the workspace. Ask
for workspace-relative gate paths in the `workflowPrompt` brief, or set
`ai.kiro.cli.tweaks.relativeFileCheckPaths = true` (Home Manager or devenv;
default false). In the pinned bundle the conflicting text is the creator's rule
5, "Every path is absolute, in prompts and in `fileCheck.path`"; rule 2 also
names the gate file's absolute path in every loop step, and the worked example
writes, declares and checks its gate file at
`/repo/.agents/tasks/fix-throttle/review.json`. The tweak rewrites all three so
the gate file is workspace-relative everywhere, and keeps absolute paths for
every other file a step names. It changes the prompt, not the engine's path
validation. Creator behavior with it enabled is unmeasured.

Delegate routing lets the orchestrator create the worktree by removing only the
sentence forbidding it. The default is the named
`ai.kiro.cli.prompts.allowWorktreeCreation` edit on a reached managed workflow
CLI. Routing also enables the session-specific base and location unless you set
`ai.worktrees.enable = false` or opt out for Kiro with
`ai.kiro.worktrees.enable = false`. Edits apply when KAS is built. Missing or
duplicated selected source text fails the build. With nothing selected, Kiro
uses the stock bundle.
