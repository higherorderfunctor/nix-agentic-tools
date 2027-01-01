#!/usr/bin/env bash
# Proves that upstream's unmodified 2.x launcher serves an External-only stack
# as an unprivileged Linux user. Called by cpa-manager-plus-user-mode.nix with
# the tool PATH and the three candidate binaries. It writes a private instance
# home, runs `cpamp initialize`, runs upstream's refusal table through
# `user-config-check`, then starts, probes and stops the stack twice on that
# home. A failed assertion prints its row name and the stack's output.
# cspell:ignore ppid
set -euETo pipefail
shopt -s inherit_errexit 2>/dev/null || :

export PATH=$1
launcher=$2 manager=$3 ingress=$4

work=$(realpath .)
home=$work/home run=$home/run
body=$work/response.body headers=$work/response.headers log=$work/launcher.log
valid_instance=$work/valid-instance.json instance_file=$home/.cpamp-user-mode.json
probe=CPAMP_PROOF_CALLER_PROBE
# Clear of 18317-18320 and 8317, which the operator's live services may hold
# where no network namespace isolates the build.
public_port=28317 startup_timeout_sec=30 shutdown_timeout_sec=15 request_timeout_sec=10
public_addr=127.0.0.1:$public_port manager_addr=127.0.0.1:28319 control_addr=127.0.0.1:28320

# terminate_stack: SIGTERM the launcher and wait up to $shutdown_timeout_sec.
# Past the deadline it SIGKILLs the launcher and both children and returns
# 124; otherwise it returns the launcher's exit status. It never calls fail,
# so fail can use it.
terminate_stack() {
	local status=0
	[ -n "${launcher_pid:-}" ] || return 0
	kill -TERM "$launcher_pid" 2>/dev/null || :
	for _ in $(seq $((shutdown_timeout_sec * 5))); do
		kill -0 "$launcher_pid" 2>/dev/null || break
		sleep 0.2
	done
	if kill -0 "$launcher_pid" 2>/dev/null; then
		kill -KILL "$launcher_pid" ${manager_pid:+"$manager_pid"} ${ingress_pid:+"$ingress_pid"} 2>/dev/null || :
		wait "$launcher_pid" 2>/dev/null || :
		launcher_pid=
		return 124
	fi
	wait "$launcher_pid" || status=$?
	launcher_pid=
	return "$status"
}

fail() {
	printf 'FAIL %s\n' "$1" >&2
	# The stack's output is the only diagnosis a CI log keeps.
	if [ -s "$log" ]; then cat "$log" >&2; fi
	# Outside a sandbox's PID namespace the children, in their own process
	# groups, would otherwise keep the ports and the data-dir lock.
	terminate_stack || :
	exit 1
}

if [ "$(id -u)" = 0 ]; then
	fail "unprivileged builder: native-user mode refuses root, so this proof needs a non-root build user"
fi

mkdir -m 0700 "$home" "$home/data"
jq -n --arg home "$home" --argjson uid "$(id -u)" --argjson gid "$(id -g)" \
	--arg public "$public_addr" --arg manager "$manager_addr" --arg control "$control_addr" '{
    schema_version: 1, deployment_mode: "user-external", owner_uid: $uid, owner_gid: $gid,
    home_dir: $home, data_dir: "\($home)/data", run_dir: "\($home)/run",
    log_dir: "\($home)/log", backup_dir: "\($home)/backup",
    http_addr: $public, manager_addr: $manager, ingress_control_addr: $control,
    public_origin: "http://\($public)", drain_timeout_sec: 5
  }' >"$valid_instance"
restore_valid_instance() { rm -f "$instance_file" && install -m 0600 "$valid_instance" "$instance_file"; }
restore_valid_instance

# Upstream's scrubbed initialize environment (bin/native/cpamp-user-mode.sh).
# Its one output line is the one-time setup claim: kept 0600, never printed.
handoff=$home/initialize.out
install -m 0600 /dev/null "$handoff"
env -i PATH="$PATH" HOME="$home" TMPDIR="$work" CPAMP_DEPLOYMENT_PROFILE=linux-user-external \
	CPAMP_DATA_DIR="$home/data" USAGE_DB_PATH="$home/data/usage.sqlite" \
	CPA_MANAGER_DATA_KEY_PATH="$home/data/data.key" CPAMP_PUBLIC_ORIGIN="http://$public_addr" \
	"$manager" initialize >"$handoff" || fail "initialize: cpamp initialize exited non-zero"
if ! { [ "$(wc -l <"$handoff")" = 1 ] && grep -q '^/\.well-known/cpamp-bootstrap/ui#handoff=' "$handoff"; }; then
	fail "initialize: output is not one Bootstrap handoff line"
fi
for store_file in usage.sqlite data.key; do
	[ -f "$home/data/$store_file" ] || fail "initialize: data/$store_file not written"
done

config_check_env=()
set_config_check_env() { config_check_env=("$@"); }
config_check() { env -i PATH="$PATH" "${config_check_env[@]}" "$launcher" user-config-check --home="$home" 2>&1; }
edit_instance() { jq "$1" "$valid_instance" >"$work/edited.json" && install -m 0600 "$work/edited.json" "$instance_file"; }
symlink_instance() { mv "$instance_file" "$work/linked.json" && ln -s "$work/linked.json" "$instance_file"; }
# expect_refusal ROW MESSAGE CHANGE...: one change to the valid instance must
# make user-config-check exit non-zero with upstream's MESSAGE.
expect_refusal() {
	local row=$1 message=$2 output
	shift 2
	restore_valid_instance
	config_check_env=()
	"$@"
	if output=$(config_check); then fail "refusal $row: user-config-check accepted it"; fi
	[[ $output == *"$message"* ]] || fail "refusal $row: want '$message', got: $output"
}
config_check >/dev/null || fail "refusal control: the valid instance is refused"
expect_refusal "missing instance file" "not found; initialize a user-mode instance explicitly" rm "$instance_file"
expect_refusal "deployment_mode" 'unsupported user-mode deployment_mode "user-system"' edit_instance '.deployment_mode = "user-system"'
expect_refusal "owner_uid 0" "owner_uid=0 does not match current uid=$(id -u)" edit_instance '.owner_uid = 0'
expect_refusal "symlinked instance file" "too many levels of symbolic links" symlink_instance
expect_refusal "non-loopback manager_addr" "must bind a literal loopback IP" edit_instance '.manager_addr = "0.0.0.0:28319"'
expect_refusal "equal ports" "port collision on $public_port" edit_instance ".manager_addr = \"$public_addr\""
expect_refusal "CPAMP_RUNTIME_URL set" "conflicting embedded/slot variable CPAMP_RUNTIME_URL set" set_config_check_env CPAMP_RUNTIME_URL=http://127.0.0.1:1
restore_valid_instance

start_stack() {
	env -i PATH="$PATH" HOME="$home" TMPDIR="$work" "$probe=caller" CPAMP_MANAGER_BIN="$manager" \
		CPAMP_INGRESS_BIN="$ingress" CPAMP_STARTUP_TIMEOUT_SEC="$startup_timeout_sec" \
		"$launcher" --mode=native-user --home="$home" >>"$log" 2>&1 &
	launcher_pid=$!
	# The launcher waits for each child in turn, so allow both waits and 10 s.
	for _ in $(seq $((startup_timeout_sec * 10 + 50))); do
		kill -0 "$launcher_pid" 2>/dev/null || fail "$1 start: the launcher exited before run/launcher.ready"
		if [ -f "$run/launcher.ready" ]; then
			manager_pid=$(sed -n 's/^pid=//p' "$run/manager.pid")
			ingress_pid=$(sed -n 's/^pid=//p' "$run/ingress.pid")
			return
		fi
		sleep 0.2
	done
	fail "$1 start: run/launcher.ready not written within $((startup_timeout_sec * 2 + 10)) s"
}
child_commands() { ps -o comm= --ppid "$1" | sort | paste -sd ' ' || :; }
# expect_status ROW STATUS CURL_ARGS...: leaves the response in $headers and $body.
expect_status() {
	local row=$1 want=$2 got
	shift 2
	got=$(curl -s --max-time "$request_timeout_sec" -D "$headers" -o "$body" -w '%{http_code}' "$@" || :)
	[ "$got" = "$want" ] || fail "$row: status $got, want $want"
}
expect_body() { jq -e "$2" "$body" >/dev/null || fail "$1: body $(cat "$body") fails $2"; }
environment_matches() { grep -q -- "$2" < <(tr '\0' '\n' <"/proc/$1/environ"); }

start_stack first
[ "$(child_commands "$launcher_pid")" = "cpamp cpamp-ingress" ] ||
	fail "process tree: launcher children are '$(child_commands "$launcher_pid")', want 'cpamp cpamp-ingress'"
[ -z "$(child_commands "$manager_pid,$ingress_pid")" ] ||
	fail "process tree: a child spawned '$(child_commands "$manager_pid,$ingress_pid")'"
expect_status "Manager /health" 200 "http://$manager_addr/health"
expect_body "Manager /health" '. == {ok: true, service: "cpamp"}'
expect_status "Manager retired /v0/management/config" 404 "http://$manager_addr/v0/management/config"
expect_status "public /health" 200 "http://$public_addr/health"
# This candidate embeds no Full Web build, so the Manager cannot offer the
# Bootstrap UI and the Ingress fails closed. The web-assets change turns this
# row into the 303 redirect to /.well-known/cpamp-bootstrap/ui.
expect_status "public /management.html navigation" 503 -H 'Sec-Fetch-Mode: navigate' \
	-H 'Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8' "http://$public_addr/management.html"
grep -qx 'gateway pending configuration' "$body" ||
	fail "public /management.html navigation: body $(cat "$body"), want gateway pending configuration"
expect_status "control without token" 401 "http://$control_addr/internal/routing/fresh"
expect_status "control with token" 200 -H "Authorization: Bearer $(<"$run/ingress-control.token")" \
	"http://$control_addr/internal/routing/fresh"
expect_body "control with token" '.committed == false'
for child_pid in "$manager_pid" "$ingress_pid"; do
	! environment_matches "$child_pid" "^$probe=" || fail "child environment: $probe reached pid $child_pid"
done
environment_matches "$manager_pid" '^CPAMP_DEPLOYMENT_PROFILE=linux-user-external$' ||
	fail "child environment: Manager lacks CPAMP_DEPLOYMENT_PROFILE=linux-user-external"
environment_matches "$ingress_pid" '^CPAMP_INGRESS_DISABLE_GATEWAY=1$' ||
	fail "child environment: Ingress lacks CPAMP_INGRESS_DISABLE_GATEWAY=1"
[ ! -e "$home/bin" ] || fail "no self-install: the launcher created $home/bin"
[ -z "$(find "$home" -name slot-state.json)" ] || fail "no slots: slot-state.json written under $home"

stop_stack() {
	local status=0 child_pid run_file
	kill -0 "$launcher_pid" 2>/dev/null || fail "$1 stop: the launcher exited before SIGTERM"
	terminate_stack || status=$?
	[ "$status" != 124 ] || fail "$1 stop: launcher still running ${shutdown_timeout_sec} s after SIGTERM; killed"
	[ "$status" = 0 ] || fail "$1 stop: launcher exited $status after SIGTERM"
	for child_pid in "$manager_pid" "$ingress_pid"; do
		[ ! -e "/proc/$child_pid" ] || fail "$1 stop: child $child_pid outlived the launcher"
	done
	for run_file in cpamp.pid manager.pid ingress.pid launcher.ready launcher.drain ingress-control.token; do
		[ ! -e "$run/$run_file" ] || fail "$1 stop: run/$run_file left behind"
	done
}
stop_stack first
start_stack restart
stop_stack restart
