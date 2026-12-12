# Kiro Workflow Engine — Mechanics and Measured Behavior

> **Last verified:** 2026-12-12 — trimmed to the runs measured on Kiro CLI
> 2.16.0; none is re-measured on 3.9, and claims the 3.9 bundle contradicts are
> removed.

## 1. What this is, and what it is not (Measured)

This is the evidence behind the gotchas in
[`kiro-workflow-ref.md`](kiro-workflow-ref.md), which is the place to start when
you build a workflow. Every measurement here ran on `kiro-cli 2.16.0` on
2026-07-31 and 2026-08-01, through the agent-facing tools in an ACP session.
**None of it is re-measured on Kiro 3.9.** Read each result as "unverified on
3.9" until a 3.9 run says otherwise.

The instruments are in `dev/probes/kiro-workflows/` (§13). Section numbers are
kept stable because those probes cite them, so some numbers are skipped. A
**worker** is one `repeat` holding one `step`; a **task** is a queued file; a
**claim** is a worker taking a task by atomic `mv`.

## 3. Node types and validation

### 3.2 The node cap counts `step` nodes only (Measured)

On 2.16.0 the cap was 20 `step` nodes, and `repeat`, `parallel` and `sequence`
wrappers did not count. The 3.9 validator raises the cap to 50.

### 3.3 Template variables and artifacts (Measured)

#### The three output forms are aliases, and output arrives wrapped (Measured)

`{{previous.output}}`, `{{<id>.output}}` and `{{steps.<id>.output}}` naming the
same step resolve to **byte-identical** text. Measured by passing all three plus
`{{artifacts.rep}}` as separate arguments to a script that recorded each one's
length and value: the three output forms were 102 characters each and equal; the
artifact was a readable absolute path.

The surprise is what those 102 characters are. A step's captured output is
**not** interpolated raw — it is wrapped in a delimiter carrying a per-run
random nonce:

```
<prior_step_output_e94daa17f05467d6 id="producer">
TOKEN-PC-7731
</prior_step_output_e94daa17f05467d6>
```

The payload was 13 characters; the envelope accounts for the other 89. The nonce
differs per run (a second run produced `3ea54b996998d3c6`), which is the
signature of a prompt-injection guard — content cannot forge a closing tag it
cannot predict.

**So `{{<id>.output}}` is a channel for an agent to read, not a value to compute
on.** Anything parsing it must strip the envelope, and must not assume a stable
tag. `inspect_workflow` is the exception: its captured-output map shows the raw
payload with no envelope, which makes it the right place to read output
programmatically.

### 3.5 Step agent roster (Measured, this environment)

The `agent` field names a registered agent mode. On 2.16.0 `validate_workflow`
did not check names, but an unregistered name failed the whole run at launch,
before any step ran, so a typo was loud rather than subtle.

| agent                  | role                                                       |
| ---------------------- | ---------------------------------------------------------- |
| `wf-planner`           | investigation and planning; first step of non-trivial work |
| `wf-design`            | requirements and technical design documents                |
| `wf-design-reviewer`   | reviews a design for gaps; mechanical blocking verdict     |
| `wf-coder`             | implementation — edits, tests, commits                     |
| `semantic_reviewer`    | code review of a diff                                      |
| `wf-review-aggregator` | merges multiple reviews into one verdict                   |
| `wf-pr-submitter`      | opens a pull request from a branch                         |
| `wf-pr-responder`      | responds to PR review comments and CI feedback             |
| `wf-auto-researcher`   | autonomous experiment/benchmark loop                       |
| `wf-workflow-creator`  | builds and saves workflow definitions                      |

#### Custom `.kiro/agents/` agents work as step agents (Measured)

The roster above is the **bundled** set. A workspace agent profile is equally
usable as a step `agent`, and its declared tool groups are honored — which
matters because three of §3.6's conclusions are properties of the bundled ten,
not of the step surface.

Measured with throwaway profiles in this repo's (previously empty)
`.kiro/agents/`, each a one-step workflow on `claude-haiku-4.5` writing its own
inventory to an absolute path, so the evidence is a file rather than a captured
output (§7.3):

| profile declared               | ran as a step | tool count | web                                        | delegation     |
| ------------------------------ | ------------- | ---------- | ------------------------------------------ | -------------- |
| `read, write, shell, web`      | yes           | 17         | **yes** — `web_fetch`, `remote_web_search` | none           |
| `read, write, shell, subagent` | yes           | 30         | no                                         | **15 targets** |

### 3.6 What tools a step agent has (Measured, all ten agents)

On 2.16.0 each bundled agent listed its own tools from a step, and the sets
differed: `wf-review-aggregator` had no `execute_bash`, `wf-workflow-creator`
had no file tools and no shell, and none of the ten could delegate. The 3.9
profiles differ again; for example the 3.9 `wf-planner` holds `update_workflow`
and `web`. Pick a step agent from the 3.9 agent catalog in the `run_workflow`
tool description, not from a 2.16.0 inventory.

**A custom step agent declaring `subagent` does delegate, and the dispatch
genuinely works** (§3.5, §3.7). That is a property of the profile, not of the
step surface. A step still cannot start a workflow: the 3.9 steering says
`run_workflow` is not available inside workflow step sessions.

### 3.7 Delegation from a step is per-target, and the third tier is real (Measured)

Two findings about a custom step agent that declares `subagent`.

#### The dispatch actually happens

This was proved by construction rather than by asking. A parent profile was
given **`subagent` and nothing else** — no `write`, no `shell`, no way to create
a file by any means — and told to dispatch a leaf profile that writes a supplied
token to an absolute path:

```
parent profile:  tools: [subagent]          # cannot write, cannot shell
leaf profile:    tools: [write]
result:          leaf-proof2.txt == "TIER3-AIRTIGHT-4d7e02"
```

The file exists and holds the token, and the parent had no mechanism to write
it. Therefore the leaf ran. **A third tier is reachable from inside a workflow
step.**

#### The tool shape is one tool per target

On the step surface delegation is one tool per callable target, named
`subagent_<role>`, not one tool that takes the role as an argument:

```
subagent_probe-echo-leaf   subagent_wf-coder   subagent_semantic_reviewer   …
```

The target set is **every registered custom profile plus all ten bundled
agents**, and it is **self-inclusive** — a dispatcher can name itself.

## 4. Launching and monitoring

### 4.2 Keeping the orchestrator conversational (Measured)

`run_workflow` **returns immediately**. It does not block, so the orchestrator
stays responsive for free. The failure mode is self-inflicted: **do not `sleep`
in a shell call waiting for the run.** That is what blocks the session, not the
engine.

The correct pattern is **launch → end the turn → act on the completion
notification.** Completion notifications arrived unsolicited for every run in
this series, and they reach _subagent_ contexts as well as the orchestrator's,
so there is nothing to poll for. While waiting, do other useful work; never
idle.

**A completion notification means finished, not succeeded.** Verified the hard
way (§9.4): a run reported `completed` with every node green while most of its
work sat unprocessed. Always follow the notification with a result check —
`inspect_workflow` for engine state, plus a domain assertion for actual
outcomes.

### 4.3 Step lifecycle is controlled by `send_message` severity (Measured)

When a **workflow step** calls `send_message`, the severity drives the step's
lifecycle, as the table in the authoring guide says. Both consequential rows
were measured on 2.16.0. `error`: a branch instructed to signal it was marked
`[failed]` with the reason `Step signaled error via send_message.` (§7.7).
`warning`: a `bundled://investigate` run launched without its inputs paused on
it, with the reason `Step requested user input via send_message.`

`warning` is a load-bearing hazard: a step reaching for it to flag something
non-fatal halts the entire run pending an answer. On 2.16.0 the agent-facing
tools could not resume it. The 3.9 tools can (`update_workflow` and a reply by
`send_message`; see the authoring guide), which is unverified here.

**(Measured)** Steps routinely ignore an instruction not to call `send_message`
at all. Every probe here told its worker "Do not call send_message" and dozens
of `[notification/success]` messages arrived regardless. Treat step
notifications as something to tolerate, not something you can switch off by
asking.

#### The pause reasons (Measured)

A run can be `paused` for four distinct reasons, and the string is diagnostic:

| reason string                                                          | cause                                   | resumes itself                       |
| ---------------------------------------------------------------------- | --------------------------------------- | ------------------------------------ |
| `Step requested user input via send_message.`                          | a step used `warning` severity          | no                                   |
| `Step '<id>' is waiting for the next user message.`                    | an unmet step `completion` block (§7.5) | on its own once the condition is met |
| `Transient model service error (service 5xx/throttling); will resume.` | upstream model error                    | claims to; did not (see below)       |
| `Step interrupted (agent shutdown or connection reset); will resume.`  | a step agent's session died mid-step    | observed once of three (§7.4)        |

The third is the engine self-healing and needs no action — except that **"will
resume" is not a guarantee.** One probe (`claude-opus-5`, mid-`repeat`) sat in
that state indefinitely, stalled on iteration 5 of a 12-iteration loop with 4
clean iterations behind it, and never advanced. Relaunching the identical
workflow completed it. So treat a long-lived transient-error pause as a stall to
relaunch, not a wait to sit out. Frequency is unmeasured — n=1 of the runs in
this series.

The fourth makes the same promise and keeps it sometimes: three runs entered it,
two stayed, and the third resumed by re-running an earlier step of the loop
iteration it was in — which means that step ran twice (§7.4). What triggers the
resume, and how long the paused window lasts, are open (§12).

### 4.4 Reading engine state (Measured)

`inspect_workflow` returns a status, a captured-output map keyed by step id, and
a node tree. Two shape details matter:

- The engine wraps your definition in an **implicit top-level
  `sequence:wf_<id>`**, even when you declared exactly one node.
- Each `repeat` iteration that ran appears as a wrapper node
  `sequence:<repeatId>#<n>`, zero-indexed. Counting those gives the
  **engine-side iteration count**.

That second point is what makes the silent-skip defect (§7.2) detectable.
Compare the engine-side count against independent evidence the work happened:

```
engine iterations = number of `sequence:<repeatId>#<n>` nodes
real invocations  = number of side-effect records your step actually wrote
no-op iterations  = engine iterations − real invocations
```

A no-op step still reports `[completed]`, so the node tree alone will never
reveal it. **Have every step leave a durable trace if you need to audit this** —
a step that writes nothing cannot be audited this way at all.

## 5. Runtime DAG mutation (Measured)

On 2.16.0 the orchestrator called `update_workflow` with `replace_remaining` and
an inline list of steps, replacing **all steps after the currently-running
step**. On 3.9 the same action takes a `workflowPrompt` or a `generated://`
`workflowRef` instead of inline steps, and `extend_repeat` is a third action.
The granularity result below was measured on the old form and is unverified on
3.9.

### 5.1 The mutation granularity is the top-level `steps[]` array (Measured)

This is the finding that matters, and it is not what the contract's wording
suggests. `replace_remaining` operates **only on the top-level `steps[]` list**.
It cannot reach inside a `sequence` or a `parallel`.

Two runs differed only in nesting. With
`steps: [sequence[parallel, orig1, orig2]]`, a replacement made while the first
child ran changed nothing: `orig1` and `orig2` both ran, and the new step was
appended after the whole sequence, because "all steps after the current one" at
the top level was the empty set. With three top-level steps, the replacement
worked and the old steps never ran. Every step wrote a timestamped marker, so
"never ran" is evidence on disk.

**Consequence for the patterns in this document: §9's pool is a single top-level
`sequence`, so it is immune to `replace_remaining`.** Anything you intend to
rewrite at runtime has to be a top-level sibling. That is a design constraint,
not a footnote.

### 5.3 You cannot add a branch to an in-flight `parallel` (Measured)

No API addresses a running node. `replace_remaining` replaces a suffix of the
top-level list, and a running `parallel` is the current node, not part of that
suffix. Every concurrency primitive is a barrier; `joinPolicy: any` aborts the
losers rather than backfilling (§7.7).

The engine is a **static DAG with future-rewrite**, not a work-stealing
scheduler. §9 is the way to get scheduler-like behavior without fighting it.

## 6. Concurrency (Measured, finding 3's mechanism Inferred)

Each worker is one `repeat` loop containing one `step`. Multiple workflow runs
launched simultaneously share one filesystem queue.

| workers | runs | model              | tasks (each) | wall   | peak        | claim ramp                         |
| ------- | ---- | ------------------ | ------------ | ------ | ----------- | ---------------------------------- |
| 6       | 1    | `claude-opus-5`    | n/a (25 s)   | 49.7 s | **6 / 6**   | 26 ms                              |
| 9       | 1    | `claude-opus-5`    | 15 (3 s)     | 27.2 s | **9 / 9**   | 540 ms                             |
| 18      | 2    | `claude-opus-5`    | 23 (15 s)    | 54.5 s | **18 / 18** | 130 ms for 17, 4.84 s for the last |
| 19      | 1    | `claude-haiku-4.5` | 43 (2 s)     | 71.6 s | **19 / 19** | 340 ms for all 19                  |
| 27      | 3    | `claude-haiku-4.5` | 57 (15 s)    | 98.0 s | **27 / 27** | 310 ms for all 27                  |

Findings:

1. **Step sessions do not draw from Kiro's documented pool of 4 concurrent
   subagents.** That cap — asserted in Kiro's subagent documentation, which is
   separate from this undocumented workflow surface — does not apply here. 27
   concurrent was reached with no sign of an engine-imposed ceiling.
2. **Concurrency composes across runs.** Filesystem coordination means the
   engine never needs to know the pools cooperate. Under the 2.16.0 cap a single
   run could host up to 20 workers, so multi-run composition was only needed
   beyond that.
3. **Subagents spawned _by_ a step are a different population, and that
   population does have a ceiling: 5 at once, per delegating step.** A step on a
   profile holding only `subagent` dispatched N marker leaves that each wrote a
   start line, slept 15 s and wrote an end line. Peak overlap was **exactly 5 at
   both N=8 and N=12**, never 6, and every leaf eventually ran.

   **A third run establishes that the 5 is scoped to each delegating step rather
   than shared between them.** One `parallel` under `joinPolicy: allSettled`
   held **two** dispatchers on the same starved profile, each told to dispatch
   five leaves at once under its own prefix. **Peak was 10**, all ten leaves in
   flight simultaneously, each dispatcher independently reaching exactly 5. So
   total width multiplies by the number of delegating steps rather than sharing
   one pool of 5, and a single host-wide pool of 5 is ruled out. Which layer
   owns the per-step limiter is open (§12). Two things it does **not**
   establish: that the composition stays linear up to the 2.16.0 cap of 20 step
   nodes, which would be an extrapolation from n=2, and that the ceiling is
   invariant across profiles, since all three runs used the same parent profile
   and the same leaf type (§12).

### 6.1 Overhead grows with worker count (Measured)

Per-iteration session overhead, measured as the gap between a worker's `done`
event and its next `iter-start`:

| workers | model              | overhead per iteration        | implied per-worker |
| ------- | ------------------ | ----------------------------- | ------------------ |
| 9       | `claude-opus-5`    | 6.3 – 7.0 s                   | 0.74 s             |
| 18      | `claude-opus-5`    | 9.2 – 11.4 s                  | 0.57 s             |
| 19      | `claude-haiku-4.5` | 12.8 – 35.8 s (median 14.6 s) | 0.77 s             |
| 27      | `claude-haiku-4.5` | 16.3 – 24.5 s (median 18.2 s) | 0.68 s             |

Overhead clearly grows with worker count, at roughly **0.57–0.77 s per worker**,
but this is a four-point fit and the coefficient is noisy — no single value
reproduces every row. Note that 19 workers on the _faster_ model cost more per
iteration than 18 on the slower one, which says the dominant term is concurrency
rather than model latency. **Use the measured overhead for a given size, not the
coefficient.**

A wall-time estimate of `iterations × (task + overhead)` predicted low at every
size, because each worker spends an extra iteration finding the queue empty: at
19 workers, 26 of 69 iterations did no task work. Treat it as a lower bound.

Effective parallelism (work-seconds ÷ wall) was 6.3× at 18 workers and 8.7× at
27 — far below peak, because trailing rounds leave most workers idle. **Keep
tasks per worker at 5 or more** so drain and trailing-round costs amortize.

## 7. Gotchas — the engine

### 7.1 A `fileCheck` stop condition fails in two directions (Measured)

A `fileCheck` can be wrong in two ways, and they are mirror images of each
other. One never matches, so the loop burns every iteration it has. The other
matches before the loop has done anything, so the loop stops after one. Both are
silent, and the second is the quieter of the two.

#### Unsatisfiable: false forever, and the loop runs to its cap

A `repeat` `stopCondition` or step `completion` whose path lies outside the
workspace roots evaluates to `false` permanently — no error. The loop then runs
to `maxIterations` and does whatever `onMaxIterations` says: fails under
`abort`, halts under `pause`, and continues **silently** under `continue`.

Keep all stop-condition state inside the repository. Never `/tmp`. On 2.16.0 the
validator rejected a literal path outside the roots but could not check a path
whose root was a `{{template}}`, so a templated root could still reach this
silent failure. The 3.9 validator still rejects literal out-of-root paths.

#### Already satisfied: a `repeat` is a do-while, so the cap is one iteration

The `stopCondition` is evaluated only **after** an iteration has run, never
before the first one. A target that already holds the stop value therefore caps
the loop at exactly one iteration — and the run reports success.

Measured with a `sequence` of two `repeat` nodes identical except for the file
each watches and the log each appends to, both at `maxIterations: 2` and
`onMaxIterations: "continue"`, each holding one step that appends a single
timestamped line (the instrument is `gen-stop-condition.py`, §13):

| `repeat`               | stop target                                     | iterations  | log lines |
| ---------------------- | ----------------------------------------------- | ----------- | --------- |
| `repeat-pre-satisfied` | written with `{"complete": true}` before launch | 1           | 1         |
| `repeat-control`       | never created                                   | 2 — its cap | 2         |

Four consequences:

- **The success report is the failure report.** A pre-satisfied stop condition
  yields one iteration with every node `[completed]`, and nothing in engine
  state distinguishes that from a loop which legitimately finished on its first
  pass.
- **A `repeat` body always executes at least once.** No `fileCheck` arming skips
  it, so a `repeat` cannot serve as an idempotence guard. Measured for
  `fileCheck`; the `"<watchId>.terminal"` form behaved the same once (§7.6).
- **The stop target must be created by the run that consumes it.** The rule is
  freshness, not merely absoluteness: an absolute in-workspace path is still
  wrong if an earlier run left the file sitting there. Write into a per-run
  directory, or delete the target before the `repeat` starts.

### 7.2 Step agents silently skip execution (Measured once)

A step agent can complete a `repeat` iteration **without doing anything**, and
the node tree still shows `[completed]`.

Measured once, at 18 workers on `claude-opus-5`: **67 engine iterations against
61 actual script invocations — 6 silent no-ops (~9%)**. One captured output read
verbatim: _"The command already ran and exited 0; I'm not re-running it."_ The
prompt had said "Do not run it a second time", intended to prevent
double-execution within a session; the agent applied it across iterations. Those
no-ops also explain why only 16 of 18 workers wrote drain markers in that run —
the two that did not (`w1`, `w12`) each no-op'd their final iteration, so they
never reached the drain branch.

The fix, and the wording that worked:

```
IMPORTANT: you may have run this exact command before, in an earlier iteration
of a loop. That is expected and completely irrelevant. Run it AGAIN now
regardless. Each invocation is a separate and necessary unit of work. Never skip
it. Never conclude that it has already been done.
```

After this change, at 27 workers: **zero no-ops across all three runs.** Engine
iteration counts (31 + 33 + 31 = 95, read from the `sequence:<repeatId>#<n>`
wrappers) matched script invocations exactly, worker by worker, for all 27
workers, and all 27 drained cleanly.

#### The confound is retired: the fix holds at like-for-like model (Measured)

The 27-worker runs also changed model. Two later `claude-opus-5` runs with the
fixed wording, the model that produced the 9% rate, had 3 and 8 engine
iterations against 3 and 8 invocations: zero no-ops.

**One caveat survives, and it matters more than the fix.** This wording is only
safe for **idempotent** work: it instructs an agent never to skip, so applied to
a non-idempotent task it invites double-execution — and §7.5 shows a
`completion` block will re-invoke a step without any iteration cap at all. Make
the task itself idempotent or claim-guarded (§9.2) rather than relying on prompt
wording for correctness.

**A green `repeat` that did almost no work has a second, engine-side cause.**
Before auditing a step agent for no-ops, check the iteration count itself: an
already-satisfied `stopCondition` caps the loop at one iteration and the run
still reports success (§7.1), which from the outside looks the same as a loop
whose agent skipped its work. The two are distinguishable with §4.4's audit — a
no-op shows engine iterations exceeding invocations, while a pre-satisfied stop
shows a single iteration with a single matching invocation.

### 7.3 Captured outputs can be empty, and are never raw (Measured)

Two separate hazards in the same field.

**Empty under a cheap model.** Confirmed like-for-like: the same workflow was
run twice, identical structure and identical prompts, changing only the model.
Under `claude-opus-5` the producer's output was captured; under
`claude-haiku-4.5` with `effortLevel: low` both steps' captured outputs were
empty strings — even though the producer demonstrably did the work and even
emitted the token in a `send_message`. Do not build logic on a step's captured
text without checking for empty, and do not pin a cheap model to a step whose
output something downstream consumes.

**Never raw.** What a _prompt_ receives via `{{<id>.output}}` is the payload
wrapped in a per-run nonce envelope (§3.3) — and the same is true of a `watch`
node's output, verified by having a step write `{{wait.output}}` verbatim to
disk:

```
<prior_step_output_47478d893f70338d id="wait">
{ "url": "...", "state": "MERGED", ... }
</prior_step_output_47478d893f70338d>
```

Under the haiku run the envelope was still present with an **empty payload
inside it**, which is why "empty" is a thing you must test for rather than
something you will notice: the interpolated text is 89 characters of delimiter
either way. Read `inspect_workflow`'s captured-output map instead when you need
the value programmatically — that view is unwrapped.

### 7.4 Pausing on `maxIterations`, and interrupted steps

On 2.16.0 a plain resume of a `repeat` paused on `maxIterations` granted no more
iterations, and the agent-facing tools had no resume at all. The 3.9 contract
adds `update_workflow` action `extend_repeat`, which grants more iterations and
resumes; its steering still says a plain resume pauses again. The authoring
guide covers the 3.9 paths; none is measured here.

#### An interrupted step pauses the run, and the resume re-runs an earlier step (Measured, n=3)

`maxIterations` is not the only way into that stuck state. When a step agent's
session dies mid-step — an operator keypress, an agent shutdown, a connection
reset — the run transitions to `paused` and `inspect_workflow` reports the
fourth of §4.3's pause reasons:

```
Step interrupted (agent shutdown or connection reset); will resume.
```

**The resume re-entered the same loop iteration and re-ran an earlier step in
it.** In an implement-and-review loop the interrupt hit the reviewer; after the
resume the coder ran again inside the same `sequence:build-loop#0` wrapper
(§4.4), so the loop had not advanced.

**So an earlier step in the iteration executes twice.** That is the consequence
to design against, and it is sharper than the pause itself: anything
non-idempotent in that step happens a second time — creating a worktree,
appending to a queue, opening a pull request, sending a notification.

**A loop artifact's presence is not a first-pass test.** After the resume the
reviewer's verdict file was still absent, because the reviewer was the step that
died, so a coder branching on that file would redo committed work. Derive "first
pass" from the repository.

### 7.5 A step `completion` block is an unbounded retry loop (Measured)

`completion` looks like a gate. It is a **loop with no iteration cap**, and it
is the sharpest edge found in this series.

The 2.16.0 authoring spec said so in passing: "the step stays open (interactive)
until the condition is met; **each user message triggers another agent turn**."
Measured, with a `completion` whose file the step was forbidden to create:

- the step ran its command, finished its turn, and was **nudged again**;
- it re-ran the same command on every nudge — **at least 7 invocations**, at
  roughly 8 s intervals;
- between nudges the run reported `paused`,
  `Step '<id>' is waiting for the next user message.`;
- writing the expected `{"done": true}` ended it immediately: the step completed
  and the workflow advanced to the next step.

There is **no `maxIterations` equivalent for `completion`**. Unlike a `repeat`,
nothing bounds the retries and nothing escalates to a failure. A `completion`
whose condition can never be satisfied is an open-ended repetition of that step.

Two rules follow. **Only put a `completion` on idempotent work** — the same rule
§7.2's anti-skip wording needs, and for the same reason: this pattern will
re-execute the step body an unbounded number of times. And **make the step
itself write the completion file**, so the exit condition is under the control
of the thing being retried; a file written by any other step, or by a human,
turns the step into a spin.

Prefer a `repeat` with an explicit `maxIterations` when you want bounded
retries. Reach for `completion` only when the step genuinely must stay open.

### 7.6 `stopWhen` sugar: both forms work (Measured)

Both documented forms were exercised end to end.

`"{{<id>.output}} contains <text>"` — a `repeat` whose step printed
`INVOCATION n of 3 — TARGET REACHED` on its third call, with
`stopWhen: "{{work.output}} contains TARGET REACHED"` and `maxIterations: 8`,
stopped after exactly three iterations. Note the matched substrate is the step's
**captured output**, so this form inherits §7.3 wholesale: under a model that
captures nothing the condition can never match, and the loop silently runs to
`maxIterations`. Do not use it with a cheap model.

Validation resolves watch references, so a typo is caught for free:
`references unknown watch id '<id>'`.

### 7.7 `joinPolicy` differs in cancellation, not only in waiting (Measured)

All three policies were run against an **identical** branch set — one branch
that marked itself and then signaled `error`, plus two that slept 40 s —
changing only `joinPolicy`. Every branch wrote a start marker and an end marker,
so a killed branch is visible as a start with no end.

| policy       | run status  | losing branches                                   | step after the join |
| ------------ | ----------- | ------------------------------------------------- | ------------------- |
| `all`        | `failed`    | `[aborted]`, **killed** mid-sleep (start, no end) | never ran           |
| `allSettled` | `failed`    | ran to completion (both end markers)              | never ran           |
| `any`        | `completed` | see below                                         | ran                 |

Three things here are not in the contract:

- **`allSettled` still fails the run.** It changes _cancellation_, not the
  verdict: every branch was allowed to finish, all markers present — and the run
  still ended `failed` and the following step never ran. If you reached for
  `allSettled` expecting the workflow to carry on past a failed branch, it does
  not. Use it to avoid killing siblings, not to tolerate failure.
- **A failed branch does not satisfy `any`.** The `error` branch settled within
  half a second; the `parallel` stayed `running` and both slow branches carried
  on. `any` waits for a _success_, not for the first branch to settle.
- **`any` really does kill the losers.** A second run with staggered durations —
  one 3 s branch, one 90 s branch — completed 14 s in: the quick branch won, and
  the 90 s branch has a start marker and no end marker, with the following step
  running immediately. So `joinPolicy: any` abandons in-flight work rather than
  letting it finish, which is what §5.3 means by "aborts the losers rather than
  backfilling".

Under `all` the failing step is reported as
`Step signaled error via send_message.`, and the enclosing nodes carry the
reason `branch 'fail' status=failed`.

#### The `watch` node and the `github-pr` handler (Measured)

A `watch` polls a non-LLM source and reports one of three outcomes — `idle`,
`new-activity`, `terminal-state`. **`stopWhen: "<id>.terminal"` fires on
`terminal-state` only**, and for `github-pr` that means the PR is **merged or
closed** — not "CI finished" and not "review received". A loop waiting on review
activity is waiting on `new-activity`, which is what feeds the next step.

Verified end to end by pointing a watch at an already-merged PR: the first poll
returned `state: "MERGED"`, `stopWhen: "wait.terminal"` fired, and the `repeat`
stopped after a single iteration against a `maxIterations` of 3.

The `github-pr` config on 2.16.0, read from the bundle:

| field                | meaning                                                        |
| -------------------- | -------------------------------------------------------------- |
| `prRef`              | path to a JSON file whose `url` field is the PR                |
| `url`                | the PR url directly                                            |
| `pollIntervalSec`    | override; the 2.16.0 registry enforced a 30 s minimum          |
| `commandTimeoutSec`  | per-`gh` timeout; unset waits indefinitely                     |
| `includeOwnActivity` | default `false` — your own `gh` identity never wakes the watch |
| `ignoreAuthors`      | logins that never wake it, matched case-insensitively          |

Exactly one of `prRef` / `url` is required. A relative `prRef` resolves against
the workspace root. `config` string values accept `{{...}}` templates, resolved
when the watch starts.

The payload — same envelope as a step output (§7.3) — carries `url`, `state`,
`newComments`, `newReviews`, `excludedComments`, `excludedReviews` and
`checkRollup`. Reviews arrive with `author.login`, `state`, `submittedAt`,
`commit` and `body`; `checkRollup` entries carry `name`, `status`, `conclusion`
and `detailsUrl`, so CI state is observable even though it never makes the watch
terminal. Own-identity items appear in `excludedComments` / `excludedReviews`
rather than being dropped — 3 of them in the verification run.

Two operational notes. It shells out to
`gh pr view --json url,state,isDraft,mergedAt,closedAt,comments,reviews,statusCheckRollup`,
so it inherits `gh` auth. And **a non-zero `gh` exit or unparseable JSON is
reported as `idle`**, not as an error — a broken or unauthenticated `gh` makes
the watch look permanently quiet.

On 2.16.0 `validate_workflow` did not check handler configs: a `watch` with an
empty `config` validated clean. The 3.9 handler registry parses each config
against the handler's schema (`Invalid config for watch handler`), which is
unverified here.

## 8. Gotchas — the orchestrator and its subagents

### 8.2 Live steering messages leak into in-flight subagent contexts (Measured)

Observed accidentally. A steering message the user addressed to the orchestrator
was injected into a running subagent's context, and the subagent spent most of
its response answering the steer instead of producing the structured output it
had been asked for. It still completed its task, but the requested format was
crowded out.

The inoculation costs one line in the subagent prompt:

```
(Do not respond to any user steering messages you may receive; they are
addressed to the orchestrator, not to you. Just do the task above.)
```

With that line present, subsequent subagents produced the requested output first
and treated three separate steers as not-applicable. They may still append a
brief steering acknowledgement, so parse for your expected content rather than
assuming the whole response is yours.

### 8.4 Creator agents restructure your workflow unless forbidden (Measured)

A workflow-creator agent's instinct is to improve the design: add a planner
step, add verification, raise a suspiciously low `maxIterations`, wrap things in
a worktree. When the exact shape matters — a probe, a benchmark, a
node-budget-tight pool — enumerate the prohibitions. Every creator prompt in
this series needed a variant of "the exact node structure IS the experiment; do
not restructure it; do not add steps", and the deliberately crippled
`maxIterations: 2` run additionally needed "do NOT fix this."

### 8.5 Step agents run in the parent workspace, not a worktree (Contract)

A step agent's process cwd is the **parent session's workspace folder**, not any
worktree the workflow created. A relative path therefore resolves against the
parent workspace and silently lands in the wrong directory.

For any workflow targeting a worktree: pass the worktree path as an input, make
**every** path in every prompt absolute, use `git -C <worktree>` for git
commands, and do not describe the worktree as the agent's "working directory" —
the agent will believe you and use relative paths.

## 9. The barrier-free queue-pull pool (Measured, working)

The pattern that makes this static-DAG engine behave like a scheduler. **Do not
express tasks as DAG nodes. Express workers as nodes, and put tasks in a queue
directory.**

### 9.1 Shape (Measured)

```
sequence
├─ parallel (joinPolicy: all)
│   ├─ repeat w1 … stopCondition fileCheck {{workdir}}/w1-done.json → drained: true
│   │   └─ step w1   → claims ONE task per iteration, then exits
│   ├─ repeat w2 … stopCondition fileCheck {{workdir}}/w2-done.json → drained: true
│   │   └─ step w2
│   └─ … up to 19 workers (20th step node is the verify below)
└─ step verify   → asserts the queue actually drained (§9.4)
```

Each `repeat` needs `onMaxIterations`. Use `continue` if you want the run to
finish and let the verify step judge the outcome; use `abort` if an
iteration-exhausted worker should fail the run. The stranding scenario in §9.4
turns on this being `continue`.

Properties measured across all runs:

- **Task count is unbounded** and decoupled from the node cap.
- **Runtime-discovered work needs zero DAG mutation.** Children injected at t≈8
  s by `w1`/`w5`/`w7` were claimed at t≈15 s by _different_ workers.
- **Self-healing.** A no-op or dead worker simply fails to claim; the others
  absorb the queue. Attrition costs throughput, not correctness.

### 9.2 The worker (Measured)

One invocation equals one loop iteration: claim at most one task, do it, exit.
State lives in four sibling directories plus one drain marker per worker.

```bash
#!/usr/bin/env bash
set -euETo pipefail
shopt -s inherit_errexit 2>/dev/null || :

n="${1:?worker number required}"          # worker id, used for its drain marker
root="${2:?queue root directory}"         # must be INSIDE the workspace (§7.1)
queue="$root/queue"                       # *.task files awaiting a claim
claimed="$root/claimed"                   # *.task files currently in flight
finished="$root/done"                     # *.task files completed
events="$root/events"                     # per-worker append-only audit log
mkdir -p "$queue" "$claimed" "$finished" "$events"

# Portable epoch timestamp. `date +%N` is GNU-only — BSD/macOS date emits a
# literal "N", which would silently break the `sort -n` analysis in §13.
now() {
  local t
  if [ -n "${EPOCHREALTIME:-}" ]; then    # bash >= 5; locale may use a comma
    printf '%s\n' "${EPOCHREALTIME/,/.}"
    return 0
  fi
  t="$(date +%s.%N)"
  case "$t" in
    *.N) t="${t%.N}" ;; # no sub-second resolution available
    *) ;;               # already carries fractional seconds
  esac
  printf '%s\n' "$t"
}

ev() { printf '%s w%s %s\n' "$(now)" "$n" "$*" >>"$events/w$n.log"; }

ev iter-start   # durable trace: without this, no-ops are undetectable (§4.4)

# --- claim exactly one task; losing the mv race just means someone else won ---
mine=""
for t in "$queue"/*.task; do
  [ -e "$t" ] || break                    # empty dir: glob stayed literal
  base="$(basename "$t")"
  if mv "$t" "$claimed/$base" 2>/dev/null; then
    mine="$base"
    break
  fi
done

if [ -z "$mine" ]; then
  # Nothing claimable. Only drain if nothing is in flight, otherwise a running
  # task could still inject new work after we quit. See §9.3.
  inflight="$(find "$claimed" -name '*.task' -type f | wc -l | tr -d ' ')"
  if [ "$inflight" -eq 0 ]; then
    ev drain
    printf '{"drained": true}\n' >"$root/w$n-done.json"   # the stop condition
  else
    ev "wait-inflight=$inflight"
    sleep 2
  fi
  exit 0
fi

ev "claim $mine"

# ------------------------------------------------------------------
# REAL WORK GOES HERE. The task file's name and contents identify the
# unit of work. To inject runtime-discovered work, write a new
# "$queue/<name>.task" — any worker will pick it up, no DAG edit.
# ------------------------------------------------------------------

mv "$claimed/$mine" "$finished/$mine"
ev "done $mine"
```

The drain marker `{"drained": true}` is the contract with the engine: each
worker's `repeat` stops on
`{"fileCheck": {"path": "<root>/w<N>-done.json", "jsonPath": "drained", "value": true}}`.

Note the work is done by the **agent**, not necessarily by this script: for
agent-native work (reviewing a file, say), have the step prompt run a claim
script, do the work in the agent's own context, then run a completion script.
One agent session per task is desirable — it gives each task a fresh,
uncontaminated context, which is why the per-iteration session overhead in §6.1
is a price worth paying rather than pure waste.

### 9.3 Atomic claim, and the premature-drain guard (Measured)

`mv queue/<task> claimed/<task>` — `rename(2)` is atomic within one filesystem,
so a losing worker's `mv` simply fails and it tries the next file. **Zero
duplicate claims** were observed at 9, 18 and 27 workers, including across three
independent workflow runs, because the kernel arbitrates rather than the engine.
No lock needed.

**The premature-drain guard is mandatory.** A worker finding an empty queue must
not drain while any task is still in flight, because an in-flight task may still
inject work. Observed live at 18 workers: `w5` and `w2` hit `wait-inflight=6` at
t≈16 s and correctly drained later at t≈24–27 s. Without the guard the pool
would have silently dropped 2 of 18 workers just before three children landed.

### 9.4 A drain assertion is mandatory (Measured)

With `onMaxIterations: continue`, a run can **complete with work stranded and no
error raised.** Verified deliberately: a pool capped at `maxIterations: 2` was
pointed at 40 seeded tasks, giving 9 workers × 2 iterations = 18 processable.

Reconciling that run: 40 seeded, 3 children injected at runtime, 18 processed,
leaving **25 stranded** (40 + 3 − 18). `inspect_workflow` reported
`Status: completed` with every node `[completed]` and all 9 `repeat` loops
green, zero drain markers written, and 58% of the work never done. Nothing in
engine state hints at it.

So always assert the queue and in-flight directories are empty after the join.
The assertion can be an in-workflow step (§3.2) or an orchestrator subagent.

```bash
#!/usr/bin/env bash
set -euETo pipefail
shopt -s inherit_errexit 2>/dev/null || :

root="${1:?queue root directory}"

count() { # tolerate a missing dir so this can run before the pool ever started
  [ -d "$1" ] || { printf '0\n'; return 0; }
  find "$1" -name '*.task' -type f | wc -l | tr -d ' '
}

nq="$(count "$root/queue")"
nc="$(count "$root/claimed")"
nd="$(count "$root/done")"
stranded=$((nq + nc))

printf '{"queue":%s,"claimed":%s,"done":%s,"stranded":%s,"drained":%s}\n' \
  "$nq" "$nc" "$nd" "$stranded" \
  "$([ "$stranded" -eq 0 ] && printf true || printf false)" \
  >"$root/drain-report.json"

if [ "$stranded" -eq 0 ]; then
  printf 'PASS — queue empty, nothing in flight, %s task(s) done.\n' "$nd"
  exit 0
fi
printf 'FAIL — %s stranded (%s queued, %s in flight); only %s done.\n' \
  "$stranded" "$nq" "$nc" "$nd" >&2
exit 1
```

Count with `find -name '*.task' -type f`, not a glob: a glob over an empty
directory misbehaves under `set -u` and across shells.

## 12. Known-unknowns and untested claims

Probe one of these only when the answer would change a concrete design.

- **Everything above, on 3.9.** The cheapest re-check is §7.1's do-while pair
  and §7.7's `joinPolicy` trio, since the generators already exist (§13).
- **Where step-session concurrency stops paying.** 27 ran with no engine
  complaint; the overhead law (§6.1) suggests the cost fails first. The run that
  separates model from concurrency is 19 workers on `claude-opus-5`, against the
  existing 19-worker `claude-haiku-4.5` row.
- **What owns the per-step fan-out limit of 5** (§6, finding 3), whether it
  holds for other profiles and leaf types, and whether it stays linear past two
  delegating steps.
- **Why no-op iterations happen** (§7.2): context leakage or the agent noticing
  its own side effects. Settling it needs a step that leaves no filesystem
  trace.
- **What resumes a run paused by an interrupted step, and after how long**
  (§7.4). Interrupt a step deliberately, then wait with nothing else touching
  the run.
- **How often a transient-error pause fails to resume** (§4.3). Seen once.

## 13. Reproducing the measurements

The instruments are committed at **`dev/probes/kiro-workflows/`** — three shell
scripts (`mark.sh`, `record.sh`, `counter.sh`) and five workflow generators,
with a README mapping each to the section it produced. Most take the probe root
as an argument, so copy the shell scripts into a root inside the workspace and
run the generators against it; the README names the one that does not and says
why. Everything below describes how they work and why.

Sub-second resolution needs either bash 5 (`EPOCHREALTIME`) or GNU `date`. On a
system with neither, §9.2's `now()` degrades to whole seconds. The guard works —
verified by forcing the fallback branch and shimming a BSD-style `date` whose
`%N` yields a bare `N`: timestamps came out as clean integers with no stray
letter, and `assert-drained.sh` was unaffected. Whole-second stamps make the
peak sweep below wrong in both directions, so assert sub-second stamps first:

```bash
grep -qE '^[0-9]+\.[0-9]+ ' events/w1.log \
  || { echo 'whole-second timestamps: peak/overhead analysis invalid' >&2; exit 1; }
```

**Peak concurrency**, by sweep over claim/done intervals — the source of every
"peak" figure in §6:

```bash
cat events/*.log \
  | awk '$3=="claim"{print $1,1} $3=="done"{print $1,-1}' \
  | sort -n \
  | awk '{s+=$2; if(s>m){m=s;mt=$1}} END{printf "PEAK=%d at t=%.2f\n", m, mt}'
```

The same sweep over `mark.sh` logs, whose lines are
`<timestamp> <name> start|end`:

```bash
awk '$3=="start"{print $1,1} $3=="end"{print $1,-1}' log \
  | sort -n \
  | awk '{s+=$2; if(s>m){m=s;mt=$1}} END{printf "PEAK=%d at t=%.2f\n", m, mt}'
```

**Per-iteration overhead**, as the gap between a worker's `done` and its next
`iter-start`. Use only the _first_ such gap per worker: a later gap may span a
silent no-op iteration (§7.2) and read as inflated overhead.

```bash
awk '$3=="done"{d=$1; next}
     $3=="iter-start" && d!=""{printf "%.2f\n", $1-d; exit}' events/w1.log
```

**No-op audit** (§7.2): count `sequence:<repeatId>#<n>` wrapper nodes per worker
in each run's `inspect_workflow` tree, and compare against
`grep -c iter-start events/w<N>.log`. Do this per worker, not in aggregate — two
workers with offsetting errors would cancel out in a total.

Two methodology cautions. **Validate the measurement before trusting the
measurement**: the first overhead figures were contaminated by no-op iterations
spanning two engine iterations, which inflated the apparent gap until the
first-gap-only rule above was adopted. And **do not change two variables at
once** — the model changed between the 18- and 27-worker runs, which is why
§6.1's overhead comparison still carries a confound caveat (§7.2's no-op fix no
longer does).

For anything involving a `parallel`, **make cancellation observable.** Every
branch in the `joinPolicy` probes wrote a start marker and an end marker, which
is the only reason "aborted" could be distinguished from "finished but its
result was discarded" (§7.7). A branch that writes once, at the end, cannot tell
you which happened.
