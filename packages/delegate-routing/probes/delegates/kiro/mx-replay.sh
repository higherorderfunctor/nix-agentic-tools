#!/usr/bin/env bash
set -euETo pipefail
shopt -s inherit_errexit 2>/dev/null || :
# Prompt-surface and delegate-control replays (mx-* cases) for the v3 engine: file-match / manual / auto
# steering, host prompt fields, output style, agent resources, userPromptSubmit exit codes, mode and wf-*
# prompts, permissions, child transcripts, resume snapshots, ACP effort options and model-facing tool catalogs.
# usage: KIRO_PKG=<store path> [PROBE_OUT=<dir>] mx-replay.sh [id ...]   (no id = all)
# Each id runs wire2.sh into <out>/<id>/kiro/<case>/run, writes summary.txt there (reach.py and wiresum.py
# lines, unique tool results, ACP call/prompt/sh/wait results, permission and userInput frames) and checks it:
# "ok"/"FAIL" per expectation, exit 1 on any FAIL.
S="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
out="${PROBE_OUT:-$(mktemp -d -t delegate-probe-kiro-mx.XXXXXX)}"
ACP3=(acp --agent-engine v3 --auth-method cli)
HL=(chat --v3 --no-interactive)
WF=(SETTINGS='{"chat.enableWorkflows":true}')
fails=0
sum=""
run_dir=""

# summarize <run> <markers…>: rewrite <run>/summary.txt from the run's captures
summarize() {
	local r=$1
	shift
	{
		if [[ -s $r/wire.jsonl ]]; then
			python3 "$S/reach.py" "$r/wire.jsonl" "$@"
			python3 "$S/wiresum.py" "$r/wire.jsonl" "$@" | grep 'rule=' || :
			python3 "$S/toolres.py" "$r/wire.jsonl" | grep TOOL_RESULT | sort -u || :
		else
			printf 'no wire capture\n'
		fi
		grep -E -A3 '^ *[0-9.]+ (new|call|prompt|wait|sh|notify) |^Error: A UserPromptSubmit hook blocked this prompt\.' "$r/out.txt" || :
		if [[ -f $r/acp.log ]]; then grep -E 'request_permission|"_kiro/userInput"|## ' "$r/acp.log" || :; fi
	} >"$r/summary.txt"
	sum="$r/summary.txt"
}

# run <id> <case> <comma-separated markers> [EXIT=<status>] [VAR=value ...] -- <kiro-cli args...>
# EXIT is the wire2.sh status the case expects (default 0); the other VAR=value pairs go to wire2.sh's environment.
run() {
	local id=$1 case=$2 marks=$3 envs=() want=0 rc=0
	shift 3
	while [[ $1 != -- ]]; do
		if [[ $1 == EXIT=* ]]; then want=${1#EXIT=}; else envs+=("$1"); fi
		shift
	done
	shift
	env "${envs[@]}" PROBE_OUT="$out/$id" "$S/wire2.sh" "$case" -- "$@" >/dev/null || rc=$?
	run_dir="$out/$id/kiro/$case/run"
	IFS=, read -r -a MK <<<"$marks"
	summarize "$run_dir" "${MK[@]}"
	printf '== %s  %s\n' "$id" "$sum"
	expect_exit "$want" "$rc"
	if [[ $marks != no-model-requests ]]; then
		expect '^requests=[1-9][0-9]*$'
	else
		refute '^requests=[1-9][0-9]*$'
	fi
}

# expect_exit <want> <got>: wire2.sh's status, kiro-cli's own or 124 when its timeout expired
expect_exit() {
	if [[ $2 == "$1" ]]; then printf '   ok    exit=%s\n' "$2"; else
		printf '   FAIL  exit=%s, expected %s\n' "$2" "$1"
		fails=$((fails + 1))
	fi
}

expect() {
	if grep -Eq -- "$1" "$sum"; then printf '   ok    %s\n' "$1"; else
		printf '   FAIL  %s\n' "$1"
		fails=$((fails + 1))
	fi
}

refute() {
	if grep -Eq -- "$1" "$sum"; then
		printf '   FAIL  absent: %s\n' "$1"
		fails=$((fails + 1))
	else printf '   ok    absent: %s\n' "$1"; fi
}

STEER=WS_FM_SENTINEL,WS_AUTO_SENTINEL,WS_STEERING_MANUAL_SENTINEL,NESTED_AGENTS_MD_SENTINEL,README_SENTINEL,CLAUDE_MD_SENTINEL,ACP_MANUAL_SENTINEL,ACP_FM_SENTINEL,USER_SENTINEL_1,USER_SENTINEL_2,USER_SENTINEL_3

# fileMatch steering joins the message that carries the matching read; nested AGENTS.md is fileMatch for its
# directory; auto steering only through load_resource; manual, README.md and CLAUDE.md never by default.
case_mx-hl-steer() {
	run mx-hl-steer mx-steer "$STEER" T=90 -- "${HL[@]}" -a "MAIN_KICKOFF USER_SENTINEL_1"
	expect '^#1 .*hits: USER_SENTINEL_1:cur$'
	expect '^#2 .*hits: WS_FM_SENTINEL:cur USER_SENTINEL_1:h2$'
	expect '^#3 .*WS_FM_SENTINEL:h4 NESTED_AGENTS_MD_SENTINEL:cur '
	expect '^#4 .*WS_AUTO_SENTINEL:cur '
	expect 'TOOL_RESULT lr_a status=success .*WS_AUTO_SENTINEL'
	refute 'WS_STEERING_MANUAL_SENTINEL|README_SENTINEL|CLAUDE_MD_SENTINEL'
}

# manual steering is injected into the current message when the prompt starts with /<name>
case_mx-hl-manual() {
	run mx-hl-manual mx-steer "$STEER" T=90 -- "${HL[@]}" -a "/ws-manual hello USER_SENTINEL_1"
	expect '^#1 .*hits: WS_STEERING_MANUAL_SENTINEL:cur USER_SENTINEL_1:cur$'
}

# ACP: file manual steering via /<name> is one-shot; inline ACP manual/fileMatch entries are listed but never injected
case_mx-acp-steer() {
	run mx-acp-steer mx-acp-steer "$STEER" T=150 -- "${ACP3[@]}"
	expect '^#2 .*hits: WS_FM_SENTINEL:cur USER_SENTINEL_1:h2$'
	expect '^#5 .*WS_STEERING_MANUAL_SENTINEL:cur .*USER_SENTINEL_2:cur$'
	expect '^#6 .*WS_STEERING_MANUAL_SENTINEL:h10 .*USER_SENTINEL_3:cur$'
	refute '^#.*(ACP_MANUAL_SENTINEL|ACP_FM_SENTINEL)'
}

CONCISE="Lead with the result in the first sentence"
HOST="HOST_,$CONCISE,CHILD_TASK,USER_SENTINEL_1,USER_SENTINEL_2,USER_SENTINEL_3"

# systemPrompt/appendSystemPrompt on initialize, session/new and session/prompt reach no request; outputStyle is a
# per-prompt _meta id (default|concise) that appends a fixed instruction to that main turn only
case_mx-host() {
	run mx-host mx-host "$HOST" T=150 -- "${ACP3[@]}"
	refute '^#.*HOST_'
	expect "^#1 .*$CONCISE:cur USER_SENTINEL_1:cur$"
	expect '^#2 .*hits: CHILD_TASK:cur$'
	expect "^#4 .*$CONCISE:h2 .*USER_SENTINEL_2:cur$"
	expect "^#5 .*$CONCISE:h2 .*USER_SENTINEL_3:cur$"
}

# headless: cli.json chat.outputStyle sets the same per-turn instruction; an unknown id is silently default
case_mx-hl-style() {
	run mx-hl-style mx-host "$HOST,OUTSTYLE_CUSTOM_SENTINEL" SETTINGS='{"chat.outputStyle":"concise"}' SCRIPT=none T=90 -- "${HL[@]}" -a "MAIN_KICKOFF USER_SENTINEL_1"
	expect "^#1 .*$CONCISE:cur USER_SENTINEL_1:cur$"
	expect '^#2 .*hits: CHILD_TASK:cur$'
	run mx-hl-style-custom mx-host "$HOST,OUTSTYLE_CUSTOM_SENTINEL" SETTINGS='{"chat.outputStyle":"OUTSTYLE_CUSTOM_SENTINEL"}' SCRIPT=none T=90 -- "${HL[@]}" -a "MAIN_KICKOFF USER_SENTINEL_1"
	expect '^#1 .*USER_SENTINEL_1:cur$'
	refute "^#.*(OUTSTYLE_CUSTOM_SENTINEL|$CONCISE)"
}

RES=RESAG_PROMPT_SENTINEL,CUSTOM_PROMPT_SENTINEL,RES_FILE_SENTINEL,RES_GLOB_SENTINEL,CHILD_TASK

# agent resources: loaded for the session's main agent (after its body, <steering-files>) and inherited by every
# invoke child; a child also loads its own resources when the main agent has none
case_mx-res() {
	run mx-res-named mx-res "$RES" T=120 -- "${HL[@]}" -a --agent resag "MAIN_KICKOFF USER_SENTINEL_1"
	expect '^#1 .*RESAG_PROMPT_SENTINEL:h0@671 RES_FILE_SENTINEL:h0@711 RES_GLOB_SENTINEL:h0@731$'
	expect '^#2 .*RESAG_PROMPT_SENTINEL:h0@671 RES_FILE_SENTINEL:h0@[0-9]+ RES_GLOB_SENTINEL:h0@[0-9]+ CHILD_TASK:cur$'
	run mx-res-default mx-res "$RES" T=120 -- "${HL[@]}" -a "MAIN_KICKOFF USER_SENTINEL_1"
	expect '^#1 .*hits: -$'
	expect '^#2 .*hits: RESAG_PROMPT_SENTINEL:h0@671 RES_FILE_SENTINEL:h0@[0-9]+ RES_GLOB_SENTINEL:h0@[0-9]+ CHILD_TASK:cur$'
	run mx-res-custom mx-res-custom "$RES" T=120 -- "${HL[@]}" -a --agent resag "MAIN_KICKOFF USER_SENTINEL_1"
	expect '^#2 .*CUSTOM_PROMPT_SENTINEL:h0@671 RES_FILE_SENTINEL:h0@[0-9]+ RES_GLOB_SENTINEL:h0@[0-9]+ CHILD_TASK:cur$'
}

# Check the model wire for non-blocking hooks and the launcher error for exit 2,
# which stops the prompt before there is a model request.
case_mx-ups() {
	local n
	for n in 0 1; do
		run "mx-ups-hl$n" mx-ups "UPS${n}_STDOUT_SENTINEL,UPS${n}_STDERR_SENTINEL,<HOOK_INSTRUCTION>,Exit Code: $n,USER_SENTINEL_1,USER_SENTINEL_2" SCRIPT=none T=60 -- "${HL[@]}" -a --agent "ups$n" "hello USER_SENTINEL_1"
		if ((n == 0)); then
			expect '^#1 .*hits: UPS0_STDOUT_SENTINEL:cur <HOOK_INSTRUCTION>:cur USER_SENTINEL_1:cur$'
		else expect "^#1 .*hits: UPS${n}_STDOUT_SENTINEL:cur Exit Code: $n:cur USER_SENTINEL_1:cur$"; fi
		refute "UPS${n}_STDERR_SENTINEL"
		run "mx-ups-acp$n" mx-ups "UPS${n}_STDOUT_SENTINEL,UPS${n}_STDERR_SENTINEL,Exit Code: $n,USER_SENTINEL_1,USER_SENTINEL_2" SCRIPT="$S/cases/mx-ups/script-ups$n.json" T=90 -- "${ACP3[@]}"
		expect "^#2 .*UPS${n}_STDOUT_SENTINEL:h2,cur .*USER_SENTINEL_2:cur$"
		expect 'prompt .*"id": 4, "result": \{"stopReason": "end_turn"\}'
		refute "UPS${n}_STDERR_SENTINEL"
	done
	local blocked='A UserPromptSubmit hook blocked this prompt[.].*UserPromptBlockedError'
	run mx-ups-hl2 mx-ups no-model-requests EXIT=1 SCRIPT=none T=60 -- "${HL[@]}" -a --agent ups2 "hello USER_SENTINEL_1"
	expect "^Error: $blocked"
	run mx-ups-acp2 mx-ups no-model-requests SCRIPT="$S/cases/mx-ups/script-ups2.json" T=90 -- "${ACP3[@]}"
	for n in 3 4; do expect "prompt .*\"id\": $n, \"error\": \{\"code\": -32000,.*$blocked"; done
}

MODES="MODE_VIBE_SENTINEL,MODE_SPEC_SENTINEL,MODE_QUICK_SPEC_SENTINEL,MODE_BUG_FIX_SENTINEL,MODE_PLAN_SENTINEL,MODE_AUTONOMOUS_SENTINEL,GLOBAL_STEERING_SENTINEL,either respond directly or delegate"

# ACP modeIds: spec / quick-spec / bug-fix run a sub-intent classifier turn, then steering + KAS base + mode text;
# plan replaces the base and moves steering into the current message; autonomous has its own base
case_mx-modes() {
	run mx-modes mx-modes "$MODES" T=500 -- "${ACP3[@]}"
	local m mode
	for m in SPEC QUICK_SPEC BUG_FIX; do
		mode=${m,,}
		mode=${mode//_/-}
		expect " mode=intent-classification .*first='You are a sub-intent classifier for a specification agent.' hits: MODE_${m}_SENTINEL:cur$"
		expect " mode=$mode .*base@698 .*MODE_${m}_SENTINEL:cur GLOBAL_STEERING_SENTINEL:h0@324$"
	done
	expect "base@-1 .*first='You are a specialized planning agent .*MODE_PLAN_SENTINEL:cur GLOBAL_STEERING_SENTINEL:cur$"
	expect 'base@671 .*MODE_AUTONOMOUS_SENTINEL:cur GLOBAL_STEERING_SENTINEL:h0@324 either respond directly or delegate:h0@[0-9]+$'
}

WFA=(wf-coder "You are a coding subagent invoked from a workflow"
	wf-planner "You are a planning agent in a multi-step workflow"
	wf-review-aggregator "You are a review aggregation subagent"
	wf-pr-submitter "You are a PR submission subagent"
	wf-pr-responder "You are a PR response subagent"
	wf-workflow-creator "You are a workflow architect"
	wf-auto-researcher "You are an autonomous research subagent"
	wf-design "You are a requirements-and-design authoring subagent"
	wf-design-reviewer "You are a design review subagent")

# built-in wf-* step agents: each replaces the KAS base with its own body after file steering
case_mx-wfagents() {
	local i marks="ROOT_AGENTS_MD_SENTINEL"
	for ((i = 0; i < ${#WFA[@]}; i += 2)); do marks+=",${WFA[i + 1]}"; done
	run mx-wfagents mx-wfagents "$marks,WFA_" "${WF[@]}" T=120 -- "${ACP3[@]}"
	for ((i = 0; i < ${#WFA[@]}; i += 2)); do
		expect "base@-1 .*ROOT_AGENTS_MD_SENTINEL:h0@628 ${WFA[i + 1]}:h0@[0-9]+ WFA_:cur$"
	done
	expect '"status": "completed"'
}

# an unanswered session/request_permission holds the turn with no timeout, even past KIRO_SUBAGENT_DEADLINE_MS;
# session/cancel releases it
case_mx-perm-ignore() {
	run mx-perm-ignore mx-perm-ignore CHILD_PERM,AFTER_CANCEL T=150 -- "${ACP3[@]}"
	expect '## permission policy -> ignore'
	expect '^ *4[6-9]\.[0-9]+ wait p .*"stopReason": "cancelled"'
	expect 'TOOL_RESULT tu_p status=error .*Sub-agent execution was cancelled'
	refute 'TOOL_RESULT cb1 status=success'
	run mx-perm-ignore-deadline mx-perm-ignore CHILD_PERM,AFTER_CANCEL CASE_ENV="KIRO_SUBAGENT_DEADLINE_MS=5000" T=150 -- "${ACP3[@]}"
	expect '^ *4[6-9]\.[0-9]+ wait p .*"stopReason": "cancelled"'
	refute 'timed out after 5000ms'
	run mx-perm-ignore-main mx-perm-ignore CHILD_PERM,AFTER_CANCEL SCRIPT="$S/cases/mx-perm-ignore/script-main.json" T=150 -- "${ACP3[@]}"
	expect '^ *4[6-9]\.[0-9]+ wait p .*"stopReason": "cancelled"'
	expect 'TOOL_RESULT tu_p status=error .*The tool call was cancelled before it was approved\.'
}

# workflow step shell: headless without -a rejects it silently, with -a runs it; over ACP the permission request
# arrives on the step's own session id, not the parent's
case_mx-wf-perm() {
	run mx-wf-perm-hl mx-wf-perm WFP_STEP,STEP_BASH_RAN "${WF[@]}" SCRIPT=none T=120 -- "${HL[@]}" "MAIN_KICKOFF USER_SENTINEL_1"
	expect 'TOOL_RESULT sb1 status=error .*The user rejected this tool call: this non-interactive run does not allow this call\.'
	run mx-wf-perm-hl-a mx-wf-perm WFP_STEP,STEP_BASH_RAN "${WF[@]}" SCRIPT=none T=120 -- "${HL[@]}" -a "MAIN_KICKOFF USER_SENTINEL_1"
	expect 'TOOL_RESULT sb1 status=success .*STEP_BASH_RAN'
	run mx-wf-perm-acp mx-wf-perm WFP_STEP,STEP_BASH_RAN "${WF[@]}" T=120 -- "${ACP3[@]}"
	expect 'TOOL_RESULT sb1 status=error .*The user rejected this tool call\.'
	local parent step
	parent=$(grep -o -m1 '"id": "sess_[^"]*"' "$run_dir/out.txt" | grep -o 'sess_[^"]*' || :)
	step=$(grep 'request_permission' "$run_dir/acp.log" | grep 'run_command_sb1' | grep -o -m1 '"params":{"sessionId":"sess_[^"]*"' | grep -o 'sess_[^"]*' || :)
	if [[ -n $parent && -n $step && $step != "$parent" ]]; then printf '   ok    step permission on its own session (%s != parent %s)\n' "$step" "$parent"; else
		printf '   FAIL  step permission session %s vs parent %s\n' "$step" "$parent"
		fails=$((fails + 1))
	fi
}

# after the turn, _kiro/session/export carries sub-executions/<agentSubtaskId>.jsonl with the child transcript;
# _kiro/session/history returns no updates
case_mx-child-hist() {
	run mx-child-hist mx-child-hist CHILD_TASK T=120 -- "${ACP3[@]}"
	expect 'call _kiro/session/history .*"updates": \[\], "hasMore": false'
	expect 'sh 0 sub-executions/[0-9a-f-]+\.jsonl'
	expect '^ +1 CHILD_DONE_SENTINEL$'
	expect 'sessions/[0-9a-f]+/sess_[0-9a-f-]+/sub-executions/[0-9a-f-]+\.jsonl'
}

# child user_input: options + no capability -> session/request_permission (allow = first option); userInput
# capability -> _kiro/userInput; no options or headless -a -> "ready to move on" without asking
case_mx-child-uinput() {
	run mx-child-uinput mx-child-uinput CHILD_UINPUT T=90 -- "${ACP3[@]}"
	expect 'session/request_permission.*UINPUT_Q_SENTINEL'
	expect 'TOOL_RESULT ui_1 status=success .*Response: UOPT_A'
	run mx-child-uinput-cap mx-child-uinput CHILD_UINPUT SCRIPT="$S/cases/mx-child-uinput/script-cap.json" T=90 -- "${ACP3[@]}"
	expect '"method":"_kiro/userInput".*UINPUT_Q_SENTINEL'
	expect 'TOOL_RESULT ui_1 status=success .*Response: UINPUT_ANSWER_SENTINEL'
	run mx-child-uinput-noopts mx-child-uinput-noopts CHILD_UINPUT T=90 -- "${ACP3[@]}"
	expect 'TOOL_RESULT ui_1 status=success .*User is ready to move on to the next phase'
	refute 'UINPUT_Q_SENTINEL.*(request_permission|_kiro/userInput)|(request_permission|_kiro/userInput).*UINPUT_Q_SENTINEL'
	run mx-child-uinput-hl mx-child-uinput CHILD_UINPUT SCRIPT=none T=60 -- "${HL[@]}" -a "MAIN_KICKOFF USER_SENTINEL_1"
	expect 'TOOL_RESULT ui_1 status=success .*Response: User is ready to move on to the next phase'
	refute 'TOOL_RESULT ui_1 .*Response: UOPT_A'
}

SNAP=SNAP_STEER_V1_SENTINEL,SNAP_STEER_V2_SENTINEL,SNAP_INLINE_V1_SENTINEL,SNAP_INLINE_V2_SENTINEL,SNAP_AGENT_V1_SENTINEL,SNAP_AGENT_V2_SENTINEL,CHILD_TASK,USER_SENTINEL_1,USER_SENTINEL_2

# bump the snapshot fixtures V1 -> V2 inside a finished run
snap_bump() { sed -i 's/_V1_/_V2_/' "$1/ws/.kiro/steering/snap.md" "$1/home/.kiro/agents/snapag.json"; }

# resume replays the persisted history[0]: steering, agent prompt and inline steering edited between processes
# do not change the resumed main prompt, but do reach newly invoked children
case_mx-resume() {
	run mx-resume-acp mx-resume "$SNAP" T=90 -- "${ACP3[@]}"
	local r=$run_dir old rc=0
	old=$(grep -o -m1 '"id": "sess_[^"]*"' "$r/out.txt" | grep -o 'sess_[^"]*' || :)
	snap_bump "$r"
	sed "s/@OLD@/$old/g" "$S/cases/mx-resume/script-load.json" >"$r/script-load.json"
	KEEP=1 SCRIPT="$r/script-load.json" PROBE_OUT="$out/mx-resume-acp" T=120 "$S/wire2.sh" mx-resume -- "${ACP3[@]}" >/dev/null || rc=$?
	expect_exit 0 "$rc"
	IFS=, read -r -a MK <<<"$SNAP"
	summarize "$r" "${MK[@]}"
	expect '^#4 .*hist=6 .*SNAP_STEER_V1_SENTINEL:h0@618 SNAP_INLINE_V1_SENTINEL:h0@819 SNAP_AGENT_V1_SENTINEL:h0@861 .*USER_SENTINEL_2:cur$'
	expect '^#5 .*hits: SNAP_STEER_V2_SENTINEL:h0@618 SNAP_INLINE_V2_SENTINEL:h0@819 CHILD_TASK:cur$'
	refute '^#.*_V2_SENTINEL.*USER_SENTINEL_2:(cur|h[0-9]+)$'
	run mx-resume-hl mx-resume "$SNAP" SCRIPT=none T=90 -- "${HL[@]}" -a --agent snapag "MAIN_KICKOFF USER_SENTINEL_1"
	r=$run_dir rc=0
	snap_bump "$r"
	KEEP=1 SCRIPT=none PROBE_OUT="$out/mx-resume-hl" T=90 "$S/wire2.sh" mx-resume -- "${HL[@]}" -a --resume "RESUMED USER_SENTINEL_2" >/dev/null || rc=$?
	expect_exit 0 "$rc"
	summarize "$r" "${MK[@]}"
	expect '^#4 .*hist=6 .*SNAP_STEER_V1_SENTINEL:h0@618 SNAP_AGENT_V1_SENTINEL:h0@759 .*USER_SENTINEL_2:cur$'
	expect '^#5 .*hits: SNAP_STEER_V2_SENTINEL:h0@618 CHILD_TASK:cur$'
	refute '^#.*_V2_SENTINEL.*USER_SENTINEL_2:(cur|h[0-9]+)$'
}

# workflow pause -> resume keeps the step session's snapshot; the next step renders steering fresh
case_mx-wf-snap() {
	run mx-wf-snap mx-wf-snap "SNAP_STEER_V1_SENTINEL,SNAP_STEER_V2_SENTINEL,WFS_STEP1,WFS_STEP2" "${WF[@]}" T=90 -- "${ACP3[@]}"
	expect 'sh 0 SNAP_STEER_V2_SENTINEL'
	expect '^#2 .*hits: SNAP_STEER_V1_SENTINEL:h0@618 WFS_STEP1:cur$'
	expect '^#3 .*hits: SNAP_STEER_V2_SENTINEL:h0@618 WFS_STEP2:cur$'
	local c1 c2
	c1=$(grep -E '^#1 ' "$sum" | grep -o 'conv=[^ ]*' || :)
	c2=$(grep -E '^#2 ' "$sum" | grep -o 'conv=[^ ]*' || :)
	if [[ -n $c1 && $c1 == "$c2" ]]; then printf '   ok    resumed step reuses its session (%s)\n' "$c1"; else
		printf '   FAIL  resumed step session %s vs %s\n' "$c1" "$c2"
		fails=$((fails + 1))
	fi
}

# client half of the account flag system_field_injection (simulated via CAP_FEATURES): main requests move steering
# and base into a top-level systemPrompt; invoke children also move steering there
case_mx-sysfield() {
	run mx-sysfield mx-host "GLOBAL_STEERING_SENTINEL,CHILD_TASK,USER_SENTINEL_1,You are Kiro" CAP_FEATURES='{"system_field_injection":true}' SCRIPT=none T=90 -- "${HL[@]}" -a "MAIN_KICKOFF USER_SENTINEL_1"
	expect "^#1 .*h0len=5 .*first='Hello' hits: GLOBAL_STEERING_SENTINEL:top USER_SENTINEL_1:cur You are Kiro:top$"
	expect "^#2 .*h0len=5 .*first='Hello' hits: GLOBAL_STEERING_SENTINEL:top CHILD_TASK:cur$"
	run mx-sysfield-off mx-host "GLOBAL_STEERING_SENTINEL,CHILD_TASK,USER_SENTINEL_1,You are Kiro" SCRIPT=none T=90 -- "${HL[@]}" -a "MAIN_KICKOFF USER_SENTINEL_1"
	expect '^#1 .*hits: GLOBAL_STEERING_SENTINEL:h0@324 USER_SENTINEL_1:cur You are Kiro:h0@671$'
	expect '^#2 .*hits: GLOBAL_STEERING_SENTINEL:h0@324 CHILD_TASK:cur$'
}

# The default ACP trust choice does not add an untrusted-execution permission rule.
case_mx-trust() {
	run mx-trust mx-trust no-model-requests T=60 -- "${ACP3[@]}"
	expect 'call _kiro/permissions/list .*"rules"'
	if grep -q 'untrusted-execution' "$run_dir/acp.log"; then
		printf '   FAIL  untrusted-execution rule present\n'
		fails=$((fails + 1))
	else printf '   ok    absent: untrusted-execution rule in _kiro/permissions/list\n'; fi
}

# capacity summary: peak in-flight model requests for <marker> and their distinct conversations, run statuses
# from every _kiro/workflow/list result in acp.log, and the number of prompts that ended their turn
capacity() {
	local r=$1 marker=$2
	[[ -s $r/wire.jsonl ]] || return 0
	{
		python3 "$S/inflight.py" "$r/wire.jsonl" "$marker"
		python3 - "$r/acp.log" <<'PY_STATUS'
import collections, json, sys
for line in open(sys.argv[1], encoding="utf-8"):
    if " << " not in line:
        continue
    try:
        runs = json.loads(line.split(" << ", 1)[1])["result"]["runs"]
    except (ValueError, KeyError, TypeError):
        continue
    counts = collections.Counter(run["status"] for run in runs)
    print(f"workflow/list runs={len(runs)} " + " ".join(f"{k}={v}" for k, v in sorted(counts.items())))
PY_STATUS
		printf 'end_turn=%s\n' "$(grep -c 'wait p[0-9]* .*"stopReason": "end_turn"' "$r/out.txt" || :)"
	} >>"$sum"
}

# host _kiro/workflow/new + invoke x20 in one session, each one step held 20 s by the server: all 20 runs are
# running at once and all 20 step requests are in flight together (no run cap at 20); all complete
case_mx-wfcap() {
	run mx-wfcap mx-wfcap WFCAP_STEP "${WF[@]}" T=150 -- "${ACP3[@]}"
	capacity "$run_dir" WFCAP_STEP
	expect '^marker=WFCAP_STEP requests=20 peak_inflight=20 '
	expect '^workflow/list runs=20 running=20$'
	expect '^workflow/list runs=20 completed=20$'
}

# one `acp` process: 20 more session/new calls succeed, and 20 prompts (one per session) held 15 s by the server
# are all in flight together across 20 conversations (no session or prompt cap at 20); all end their turn
case_mx-sesscap() {
	run mx-sesscap mx-sesscap SESSCAP_PROMPT T=120 -- "${ACP3[@]}"
	capacity "$run_dir" SESSCAP_PROMPT
	expect '^marker=SESSCAP_PROMPT requests=20 peak_inflight=20 '
	expect '^conversations=20$'
	expect '^end_turn=20$'
	refute 'new S[0-9]+ .*"error"'
}

# Capture one workflows-off root turn for the catalog cases.
capture_catalog() {
	local case_id=$1 mode=$2 kmux=$3 features='[]'
	local args=("${HL[@]}" "Catalog probe") driver=none
	if [[ $kmux == on ]]; then features='["kmux"]'; fi
	if [[ $mode == acp ]]; then
		args=("${ACP3[@]}")
		driver=
	fi
	run "$case_id-$mode-$kmux" mx-catalog '' 'SETTINGS={"chat.enableWorkflows":false}' \
		"CASE_ENV=KIRO_ENABLED_FEATURES=$features KIRO_FEATURE_VIBE_TO_DEFAULT_V2_ROUTING_ENABLED=true" "SCRIPT=$driver" -- "${args[@]}"
}

# Write the normalized catalog; count a rejected capture without skipping later runs.
write_catalog() {
	local label=$1
	shift
	if python3 "$S/catalog.py" "$run_dir/wire.jsonl" "$@" >"$run_dir/tools.json"; then
		return 0
	fi
	printf '   FAIL  %s: catalog rejected\n' "$label"
	fails=$((fails + 1))
	return 1
}

# Compare names, descriptions and schemas with and without the kmux opt-in variable. This pins only that the
# variable leaves both catalogs unchanged, not whether either launcher activates kmux.
case_mx-kmux() {
	local mode without
	for mode in headless acp; do
		capture_catalog "$id" "$mode" off
		without=
		if write_catalog "$mode kmux off"; then without="$run_dir/tools.json"; fi
		capture_catalog "$id" "$mode" on
		if ! write_catalog "$mode kmux opt-in" || [[ -z $without ]]; then continue; fi
		if cmp -s "$without" "$run_dir/tools.json"; then
			printf '   ok    %s: identical nonempty tool specs\n' "$mode"
		else
			printf '   FAIL  %s: tool specs differ with the kmux opt-in\n' "$mode"
			fails=$((fails + 1))
		fi
	done
}

# Negative controls: the same capture with a padded bulleted or numbered deferred list_models entry must fail
# the inventory.
reject_added_lister() {
	local mode=$1
	if python3 -I - "$S" "$run_dir/wire.jsonl" "$mode" <<'PY_LISTER'
import sys
from pathlib import Path

sys.path.insert(0, sys.argv[1])
from catalog import check_inventory, read_catalog

catalog = read_catalog(Path(sys.argv[2]))
spec = catalog["load_resource"]["toolSpecification"]
heading = "## Resource Type: Tools\n"
original = spec["description"]
for marker in ("-", "1."):
    spec["description"] = original.replace(heading, f'{heading}{marker}  id: "tool::list_models" # control\n', 1)
    try:
        check_inventory(catalog, sys.argv[3])
    except ValueError as error:
        if "unexpected=['list_models']" not in str(error):
            sys.exit(f"wrong rejection for {marker!r}: {error}")
    else:
        sys.exit(f"an added {marker!r} deferred lister passed")
PY_LISTER
	then
		printf '   ok    %s: added deferred lister rejected\n' "$mode"
	else
		printf '   FAIL  %s: added deferred lister not rejected\n' "$mode"
		fails=$((fails + 1))
	fi
}

# Exact inventories reject even deferred list-model, list-agent or list-effort tools.
case_mx-introspect() {
	local mode
	for mode in headless acp; do
		capture_catalog "$id" "$mode" off
		if write_catalog "$mode" "$mode"; then
			printf '   ok    %s: direct and deferred inventories match\n' "$mode"
			reject_added_lister "$mode"
		fi
	done
}

# Check complete ACP option responses; acpctl.py truncates its human-readable stdout. The checker prints one
# ok/FAIL line per expected reply instead of raising, so each failed row is named and counted in fails.
case_mx-effort() {
	local fixture auto report failed
	for fixture in mx-effort mx-effort-auto; do
		auto=0
		if [[ $fixture == mx-effort-auto ]]; then auto=1; fi
		run "$fixture" "$fixture" no-model-requests "CAP_AUTO_MODEL=$auto" -- "${ACP3[@]}"
		report=$(
			python3 -I - "$run_dir/acp.log" "$auto" <<'PY_EFFORT'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as capture:
    frames = (json.loads(line.split(" << ", 1)[1]) for line in capture if " << " in line)
    replies = {frame["id"]: frame["result"] for frame in frames if "id" in frame and "result" in frame}
choices = ["low", "medium", "high", "xhigh", "max"]
session_model = "claude-haiku-4.5"
catalog_default_model = "claude-sonnet-4"
rows = (
    [("auto session/new", "auto", None), ("auto template", "auto", None)]
    if sys.argv[2] == "1" else
    [("concrete session/new", session_model, "high"),
     ("catalog default template", catalog_default_model, "high"),
     ("setter", session_model, "low"), ("readback after unknown key", session_model, "low")]
)


def row_error(request_id, model, current):
    """Return why reply <request_id> breaks the expected model and effort, or None when it matches."""
    reply = replies.get(request_id)
    if reply is None or "configOptions" not in reply:
        return f"no configOptions reply to request {request_id}"
    ids = [option["id"] for option in reply["configOptions"]]
    duplicates = sorted({option_id for option_id in ids if ids.count(option_id) > 1})
    if duplicates:
        return f"duplicate config option ids {duplicates}"
    options = {option["id"]: option for option in reply["configOptions"]}
    actual_model = options.get("model", {}).get("currentValue")
    if actual_model != model:
        return f"expected model={model}, got {actual_model}"
    effort = options.get("effortLevel")
    if current is None:
        return "unexpected effortLevel option" if effort else None
    if not effort or effort.get("type") != "select":
        return "missing effortLevel select"
    advertised = [option["value"] for option in effort["options"]]
    if advertised != choices:
        return f"unexpected effort choices {advertised}"
    if effort["currentValue"] != current:
        return f"expected effortLevel={current}, got {effort['currentValue']}"
    return None


if not replies.get(2, {}).get("sessionId"):
    print("   FAIL  session/new did not return a session")
for request_id, (label, model, current) in enumerate(rows, 2):
    error = row_error(request_id, model, current)
    if error:
        print(f"   FAIL  {label}: {error}")
    elif current is None:
        print(f"   ok    {label}: model={model} effortLevel=absent")
    else:
        print(f"   ok    {label}: model={model} effortLevel={current} choices={','.join(choices)}")

# Negative control: a conflicting model entry ahead of the real one would vanish in the id-keyed dictionary.
first_reply = replies.get(2, {})
replies["duplicate control"] = {**first_reply, "configOptions": [
    {"id": "model", "currentValue": "wrong-model"}, *first_reply.get("configOptions", [])]}
error = row_error("duplicate control", *rows[0][1:])
if error == "duplicate config option ids ['model']":
    print("   ok    duplicate model option rejected")
else:
    print(f"   FAIL  duplicate model option: {error}")
PY_EFFORT
		)
		printf '%s\n' "$report"
		failed=$(grep -c '^   FAIL' <<<"$report" || :)
		fails=$((fails + failed))
	done
}

all=(mx-hl-steer mx-hl-manual mx-acp-steer mx-host mx-hl-style mx-res mx-ups mx-modes mx-wfagents
	mx-perm-ignore mx-wf-perm mx-child-hist mx-child-uinput mx-resume mx-wf-snap mx-sysfield mx-trust mx-wfcap
	mx-sesscap mx-effort mx-introspect mx-kmux)
ids=("$@")
if ((${#ids[@]} == 0)); then ids=("${all[@]}"); fi
for id in "${ids[@]}"; do "case_$id"; done
printf 'out=%s fails=%s\n' "$out" "$fails"
((fails == 0))
