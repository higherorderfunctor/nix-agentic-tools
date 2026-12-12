# Delegate lifecycle control

How a running delegate is steered, cancelled, updated, observed, resumed, timed
out, permission-gated and read back, per harness.

Pins and evidence marks: [evidence.md](evidence.md). Open questions and settling
steps: [evidence.md](evidence.md#open-unknowns).

How to read the tables:

- Each harness's main table uses one representative column set: its main
  delegate primitives plus its richest host session API. Its other surfaces
  follow that table.
- Every harness table has the same rows in the same order: compare harnesses row
  by row.
- A column header carries the kind's mark; a header with none leaves it to each
  cell. A mark inside a cell overrides the header; a footnote has its own mark.
- In the main tables, `Reach:` in a `Cancel` cell says whether the cancel
  reaches descendants.
- Replay `side:case` is case `case` in
  `packages/delegate-routing/probes/delegates/<harness>/`; `side` is the probe
  run that produced it (`claude`, `codex`, `judge`).

No harness shows a path to change a **running child's** model. Only Claude
changes a running child's effort: SDK `apply_flag_settings`, at the child's next
request (V).

## Claude

|         | Agent fg (V)                                                                            | Agent bg (V)                                                                                                                                             | Workflow node (V)                                                                                                                | `-p` / SDK (V)                                                                                                                   |
| ------- | --------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------- |
| Steer   | none from model (parent blocked)¹ · claude:ctl                                          | `SendMessage`, queued, lands at next tool round · claude:steer_bg                                                                                        | **no**² · judge:judge_wf_msg                                                                                                     | stream-json user frames; `interrupt {cancel_queued}` · claude:ctl                                                                |
| Cancel  | host `stop_task` / `interrupt`. Reach: aborts the child request · claude:ctl            | `TaskStop` → `killed`. Reach: **yes**, fg grandchild aborted too · claude:stop_bg, claude:stop_bg_propagate                                              | `TaskStop`. Reach: aborts in-flight node · claude:wf_stop                                                                        | `interrupt`; `send_task_message` unsupported. Reach: aborts turn + running fg child · claude:ctl                                 |
| Update  | no · claude:ctl                                                                         | text only (`SendMessage`) · claude:steer_bg                                                                                                              | no; stop, edit script, `resumeFromRunId` · claude:wf_resume                                                                      | `set_model`, `apply_flag_settings {effortLevel}`, `set_permission_mode`; later children inherit³ · claude:ctl, claude:ctl_effort |
| Status  | SubagentStart/Stop hooks; `task_started` + `spawn_depth` · claude:ctl, claude:hooks_obs | `task_progress`, `task_updated`, `<task-notification>` · claude:bg                                                                                       | `workflow_progress`; per-node SubagentStart/Stop; `/workflows`; not in `ListAgents` · claude:hooks_wf, judge:judge_wf_msg        | `task_*` events, `result.subagents` · claude:ctl                                                                                 |
| Resume  | `SendMessage` after completion resumes · claude:live_resume                             | `SendMessage` after completion → full history; fork copies parent system + history · claude:live_resume, codex:C                                         | `resumeFromRunId`, same session; cached nodes, 0 new requests · claude:wf_resume                                                 | `--resume`, `--continue`, `--fork-session`, `--session-id`⁴ · claude:resume_fork                                                 |
| Timeout | frontmatter `maxTurns`; no per-call wall clock · claude:fm_turns                        | `CLAUDE_ASYNC_AGENT_STALL_TIMEOUT_MS` → `failed`; in `-p`, `CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS`⁵ → `killed` · claude:bg_stall, claude:bg_print_ceiling | `agent()` `stallMs`: 6 attempts, then the run fails; no run or node deadline⁶ · claude:dmu_wf_stall, claude:dmu_wf_deadline      | `--max-budget-usd` (spend); no wall-clock flag · codex:H                                                                         |
| Prompts | inherits parent mode⁷ · claude:perm_default, claude:perm_none                           | as fg                                                                                                                                                    | `-p` default mode denies the `Workflow` call; nodes inherit; PreToolUse not fired for nodes · claude:wf_default, claude:hooks_wf | `--permission-prompts host\|none`, `--permission-prompt-tool`⁸ · claude:perm_none, claude:perm_default                           |
| Output  | tool_result; `subagents/agent-<id>.jsonl` · claude:ctl                                  | notification `<result>`; `output_file` · claude:bg                                                                                                       | notification `<result>`, `journal.jsonl`, node transcripts · claude:wf_resume                                                    | stdout⁹ · codex:H                                                                                                                |

- ¹ host `background_tasks` (G)
- ² `SendMessage` to the node agentId starts a separate copy; node runs on (V)
- ³ an already-running child takes the new effort at its next request, not the
  model (V; claude:dmu_running_switch_fg, claude:dmu_running_switch_bg)
- ⁴ resume re-sends the **first** session's system prompt unless
  `--system-prompt-snapshot off` (V)
- ⁵ ceiling 600 s (G)
- ⁶ a script can race nodes against the VM's `setTimeout`; the run's end aborts
  the slow node (V). `budget.total` has no setter at any entrypoint: null,
  `remaining()` Infinity (V; claude:dmu_wf_budget_sdk, claude:wf_budget)
- ⁷ `-p` without host → is_error "needs approval"; `--permission-prompts none` →
  auto-denied; nothing hangs (V)
- ⁸ `can_use_tool` (G)
- ⁹ `--forward-subagent-text` (G)

Other surfaces:

|         | `claude mcp serve` (V)                                                                                  | `--bg` daemon (V)                                        |
| ------- | ------------------------------------------------------------------------------------------------------- | -------------------------------------------------------- |
| Steer   | none: `SendMessage` to an MCP agent finds no transcript                                                 | interactive session; `claude attach` shows it            |
| Cancel  | `notifications/cancelled` aborts an Agent call, no reply; Workflow: no path (`TaskStop`: no task found) | `claude stop`; the transient daemon outlives `stop`/`rm` |
| Update  | —                                                                                                       | —                                                        |
| Status  | `ListAgents`: no reachable agents                                                                       | `claude agents --json` (`kind: background`), `logs`      |
| Resume  | no                                                                                                      | `claude respawn`: new process, idle, no new request      |
| Timeout | —                                                                                                       | —                                                        |
| Prompts | —                                                                                                       | interactive session (`cc_entrypoint=cli`)                |
| Output  | synchronous Agent result; Workflow `async_launched`                                                     | `logs`                                                   |
| Replay  | claude:dmu_mcp_lifecycle, claude:dmu_mcp_wf_alone                                                       | claude:dmu_bg_daemon, claude:dmu_bg_limits               |

## Codex

|         | V2 child (V)                                                                                                                                                                                                           | V1 child (A)                                                                                   | app-server root (V)                                                | `codex exec` (V)                                                                                                                                                |
| ------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------- | ------------------------------------------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Steer   | model `followup_task` / `send_message`; host steer **rejected** · claude:R4, claude:R7                                                                                                                                 | `send_input` (`interrupt:true`) · claude:R8                                                    | `turn/steer` + `expectedTurnId` · claude:R6                        | none after launch · claude:R0                                                                                                                                   |
| Cancel  | `interrupt_agent`, host `turn/interrupt`. Reach: **no** · claude:R4, claude:R7, codex:R1.v2-interrupt-tree                                                                                                             | `close_agent`. Reach: yes, cascades (V) · claude:R8, codex:R1.v1-close-tree, codex:L4.v1-close | `turn/interrupt`. Reach: **no**, children keep running · claude:R5 | root end exits 0; signal: INT 1, TERM 143, KILL 137. Reach: child streams dropped; child-spawned shells survive · codex:L1.exec-root-ends, codex:L1.exec-signal |
| Update  | no; host settings rejected · claude:R7                                                                                                                                                                                 | no; resume resets effort to parent · claude:R8                                                 | `turn/settings/update`: next step¹ · claude:R6, codex:R2           | no · claude:R0                                                                                                                                                  |
| Status  | `list_agents` (evicted omitted), thread notifications, `subAgentActivity` · claude:R2, codex:R1.v2-resident-eviction                                                                                                   | `wait_agent` map, `<subagent_notification>` · claude:R8                                        | notifications, `thread/read`, loaded/list · codex:R2               | `--json` stream; no item for a V2 spawn · codex:L1.exec-root-ends                                                                                               |
| Resume  | `followup_task` reloads; fork only at spawn (`fork_turns`); after a restart children reload on `followup_task`, a mid-turn child with `<turn_aborted>` · claude:R4, codex:L5.v2-restart                                | `resume_agent` after close · claude:R8                                                         | `thread/resume`, `thread/fork`² · codex:R2                         | `exec resume`, `exec fork` · codex:R1.exec-resume-fork                                                                                                          |
| Timeout | `wait_agent` `timeout_ms` only³ · codex:R1.v2-invalid, judge:J2                                                                                                                                                        | wait only · claude:R8                                                                          | none · codex:R2                                                    | none · claude:R0                                                                                                                                                |
| Prompts | inherits parent policy; approval sent to host with child threadId, no deadline⁴; `auto_review` goes to the reviewer model, 90 s → denied · claude:R9, codex:R9.unanswered, codex:R9.auto-review, codex:R9.auto-timeout | inherits parent policy · claude:R8                                                             | server requests to host · codex:R2                                 | approval forced never; requests rejected · claude:R0                                                                                                            |
| Output  | mailbox FINAL_ANSWER, rollout; `wait_agent` returns no content · claude:R2, codex:R1.v2-lifecycle                                                                                                                      | `wait_agent` result, rollout · claude:R8                                                       | `thread/read`, turn/item reads · codex:R2                          | `-o`, `--json`, rollout · codex:R1.exec-resume-fork                                                                                                             |

- ¹ needs `step_model_switching`; some model pairs rejected (V)
- ² resuming a loaded thread ignores new overrides (V)
- ³ 10 s–1 h, default 30 s (V); `agents.job_max_runtime_seconds` no-op (G)
- ⁴ the child waits in `waitingOnApproval` (170 s seen); the parent's
  `wait_agent` times out and the root completes; host `turn/interrupt` on the
  child ends it (V)

Other surfaces:

|         | SDK session (A)                  | TUI / daemon / `--remote` (V)                                                                                         | Cloud task (A client; U server)         |
| ------- | -------------------------------- | --------------------------------------------------------------------------------------------------------------------- | --------------------------------------- |
| Steer   | Python RPC; TS none              | interactive; `codex queue` = a new turn after the active one                                                          | none                                    |
| Cancel  | Python interrupt; TS AbortSignal | interactive. Reach: daemon / `--remote` client exit leaves root + children running; `--no-daemon` TUI kill drops them | no CLI cancel, no backend cancel method |
| Update  | as underlying                    | via app-server                                                                                                        | none; client sends no model/effort      |
| Status  | events                           | agent browser; `thread/read`, loaded list                                                                             | `status`, `list`                        |
| Resume  | Python resume/fork; TS resume    | interactive; an idle thread with no client unloads after `thread_unload_delay_secs` (60 A)                            | none                                    |
| Timeout | host                             | no turn deadline                                                                                                      | U                                       |
| Prompts | as underlying                    | an approval stays pending with no client; a client resuming the child thread gets it, one resuming the root does not  | U                                       |
| Output  | structured                       | UI                                                                                                                    | `diff`, `apply`                         |
| Replay  | codex:R0                         | codex:L2.daemon-detach, codex:L2.daemon-approval, codex:L2.daemon-tui, codex:L2.tui-embedded, codex:L2.tui-remote     | codex:R0, claude:R0                     |

The Nix wrapper runs the TUI with `--no-daemon`.

## Kiro

|         | v3 invoke                                                                                                                                     | v3 workflow                                                                                                                                       | v2 crew (not used by this config)                                                                                       | ACP v3 session                                                                                                |
| ------- | --------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------- |
| Steer   | Parent steer reaches an in-flight child (V; `judge:k-steer`); separate child addressing U                                                     | `send_message` and `update_workflow` (V; `judge:k-wfctl`, `pr-hl-wf`). A step must address `parent` or another session explicitly (V; `pr-hl-wf`) | Steer by child id reaches only that child (V; `claude:a2-steerchild`)                                                   | Parent `_kiro/session/steer` (V; `judge:k-steer`); clearing the queue U                                       |
| Cancel  | Parent turn cancel stops the child; next turn reports cancellation (V; `claude:k-cancel`). Selective v3 cancel U                              | Parent cancel leaves runs going; `_kiro/workflow/cancel` aborts the addressed run (V; `judge:k-wfctl`)                                            | Child-id cancel stops the addressed child; parent cancel does not (V; `claude:a2-cancelchild`, `judge:j-a2-cancel-cfg`) | Parent `session/cancel` releases an unanswered permission request (V; `mx-perm-ignore`); close/delete reach U |
| Update  | Whether a running child can be updated is U                                                                                                   | Update the plan while the run is active (V; `judge:k-wfctl`); exact node-boundary rules U                                                         | `set_config_option` returned `−32601` (V; `judge:j-a2-cancel-cfg`)                                                      | `set_config_option` accepted by v3 (V; `codex:R3`); running child reach U                                     |
| Status  | Child events under parent session (V; `codex:R3`)                                                                                             | `list` / `inspect`, step sessions and node events (V; `codex:R4`)                                                                                 | `_kiro.dev/subagent/list_update` (V; `judge:j-a2-cancel-cfg`)                                                           | `session/update` (V; `codex:R3`)                                                                              |
| Resume  | New children after resume see current steering (V; `mx-resume`); resuming an old child independently is U                                     | Paused step reuses its session and prompt; next step renders fresh; retry opens a new step (V; `codex:R4`, `mx-wf-snap`)                          | U                                                                                                                       | Load replays persisted `history[0]` (V; `mx-resume`); fork semantics U                                        |
| Timeout | `KIRO_SUBAGENT_DEADLINE_MS` stopped a stalled child (V; `claude:k-stall`); exact defaults and turn limits U                                   | Watch-node `idleTimeoutSec` (G); default and total timeout U                                                                                      | `api.subagentTimeout` (G)                                                                                               | Unanswered permission request held beyond child deadline (V; `mx-perm-ignore`); general host deadline U       |
| Prompts | Permissions and `user_input` under parent session (V; `claude:k-perm`, `mx-child-uinput`). Headless `-a` proceeds without selecting an option | Headless denies an untrusted step shell; `-a` runs it. ACP asks on the step's own session (V; `mx-wf-perm`)                                       | Headless rejects unless trusted (V; `claude:h2-trustdel`)                                                               | `request_permission` callback (V; `mx-perm-ignore`)                                                           |
| Output  | Child finishes with text (V; `codex:R3`); no `subagent_response` tool in measured child (V; `mx-child-hist`)                                  | Outputs, artifacts and step sessions (V; `codex:R4`)                                                                                              | Consolidated text (V; `claude:h2-all`)                                                                                  | Export includes `sub-executions/<agentSubtaskId>.jsonl`; history RPC returned empty (V; `mx-child-hist`)      |

Headless chat exposes status events as JSON Lines
(`--output-format stream-json`) and accepts `--resume` and `--resume-id`
(`codex:R1`, V help). Terminating the process is the host's cancellation path
(I); child cleanup is unverified. Untrusted tool calls are refused rather than
prompting (`claude:h2-trustdel`, `mx-wf-perm`, V). Headless `--resume` and ACP
load both keep the main prompt snapshot (`mx-resume`, V).

The TUI ran, but this map does not extend headless or ACP lifecycle marks to its
controls. Headless chat requested with Classic (v1) falls back to v2
(`claude:g-v1-deleg`, V). `kiro-cli serve --help` says `serve` was removed and
points hosts to stdio ACP (G). Cloud and the separate Crew CLI stay out of
scope.

To settle the U rows, capture the addressed child, running step or affected turn
before and after the requested action at this pin. The old bundle replay and AST
selectors (`codex:R5`, `codex:R6`) do not settle current defaults or limits.

## Kimchi

|         | `Agent` fg (V)                                                                             | `Agent` bg (V)                                                                                                                                                                            | Workflow bg step (V)                                                                                                                                       | RPC session (V)                                                     |
| ------- | ------------------------------------------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------- |
| Steer   | none to child; host steer lands on parent after return · claude:s6-rpc-steer-parent        | `steer_subagent` · claude:s2-rpc-bg                                                                                                                                                       | none · codex:W                                                                                                                                             | `steer`, `follow_up` · codex:R                                      |
| Cancel  | RPC `abort`, ACP cancel, Esc. Reach: yes · claude:s4-rpc-abort-fg, claude:a1-acp-cancel-fg | Ctrl+X (newest); shutdown; no model-callable cancel. Reach: **no** for RPC/ACP cancel; `-p` shutdown loses output · claude:s5-rpc-abort-bg, claude:s3c-print-bg                           | `/workflow cancel`: SIGTERM→SIGKILL 5 s; RPC `abort`: no. Reach: direct child process only · claude:w3b-workflow-cancel-late, claude:w4-workflow-rpc-abort | `abort`. Reach: parent + fg children only · codex:R                 |
| Update  | none; fixed at spawn · codex:R                                                             | none · codex:R                                                                                                                                                                            | none · codex:W                                                                                                                                             | `set_model`, `set_thinking_level`: next turn, parent only · codex:R |
| Status  | streamed tool updates · codex:C                                                            | `get_subagent_result` (`wait` ≤60 s); completion starts a parent turn, which an ACP client never sees streamed · claude:s8-resume-ctx, claude:s2-rpc-bg, claude:a3-acp-bg-completion-turn | `/workflow status`, run list · codex:W                                                                                                                     | `get_state`, stats, events · codex:R                                |
| Resume  | `resume_subagent`; `inherit_context` at spawn · codex:B                                    | `resume_subagent` · claude:s8b-resume-yolo                                                                                                                                                | `/workflow resume`, `resumable`; no fork · codex:W                                                                                                         | `fork`, `clone`, switch/new session · codex:R                       |
| Timeout | 900 s wall default (G), 120 s idle, 30+5 turns, output-token budget · codex:Q, judge:J4    | as fg · judge:J4                                                                                                                                                                          | `maxDurationMs` · codex:W                                                                                                                                  | none · codex:R                                                      |
| Prompts | none: child tools ungated · claude:s9-perm-default, claude:a2-acp-default-perm             | as fg                                                                                                                                                                                     | none: forced `KIMCHI_PERMISSIONS=yolo` · codex:W                                                                                                           | `extension_ui_request` to client (parent only) · codex:R            |
| Output  | tool result, `.output`, session file · codex:C                                             | verbose `get_subagent_result`, `.output` · claude:s8-resume-ctx                                                                                                                           | final turn / `workflow_submit_result`; step session · codex:W                                                                                              | messages, last text, `export_html` · codex:R                        |

<a id="resume-and-fork"></a>Other surfaces:

|         | Ferment-linked `Agent` (A)    | Workflow in-session step (V)     | `-p` / json (V)                                                    | Pi SDK (A)               |
| ------- | ----------------------------- | -------------------------------- | ------------------------------------------------------------------ | ------------------------ |
| Steer   | `steer_subagent`              | parent-turn                      | none                                                               | steer / follow-up        |
| Cancel  | as `Agent`                    | `/workflow cancel`, Esc          | signal; daemons survive                                            | abort                    |
| Update  | —                             | step model leaks to main session | none                                                               | model/thinking           |
| Status  | outcome + report              | `/workflow status`               | JSONL                                                              | subscriptions            |
| Resume  | 2 continuations, 1 finalizer¹ | `/workflow resume`               | `--continue`, `--resume`                                           | session managers         |
| Timeout | tier budgets                  | `maxDurationMs`, `maxTokens`     | none; a stdio MCP server blocks exit²                              | host                     |
| Prompts | as `Agent`                    | parent posture                   | classifier fails closed; `--yolo` runs                             | no gate unless installed |
| Output  | `submit_agent_report`         | run store                        | stdout                                                             | export                   |
| Replay  | codex:N                       | claude:w2-workflow-model-leak    | claude:s9-perm-default, codex:B, claude:x1-print-exit-after-settle | codex:P                  |

- ¹ continuation guard only for `ferment_step` (A) · judge:J3
- ² a stdio MCP server Kimchi starts (user `mcp.json`, or project `.mcp.json`
  trusted by `--approve`) is never closed, so the process idles after
  `agent_settled` until killed; without one it exits in under 1 s (V)

|         | Cloud dispatch (A)                                                         | External launchers (A) | `bash` (A)                     | `daemon` (A)                          |
| ------- | -------------------------------------------------------------------------- | ---------------------- | ------------------------------ | ------------------------------------- |
| Steer   | `steer_subagent` via ACP                                                   | target                 | none                           | none                                  |
| Cancel  | explicit abort (`session/cancel`); shutdown spares remote                  | signals forwarded      | stop/abort/deadline kills tree | explicit stop; parent abort leaves it |
| Update  | none                                                                       | target                 | deadline, checkin              | none                                  |
| Status  | notification, polling                                                      | stdio                  | `/processes`                   | list/status                           |
| Resume  | reattach on resume                                                         | target                 | not across resume              | ID kept                               |
| Timeout | creation 10 min                                                            | none                   | 120 s                          | none                                  |
| Prompts | worker forced `yolo`; its permission requests answered `cancelled` locally | target                 | parent gate only               | parent gate                           |
| Output  | local mirror                                                               | target                 | tail + spill                   | log file                              |
| Replay  | codex:P                                                                    | codex:P                | codex:P                        | codex:P                               |
