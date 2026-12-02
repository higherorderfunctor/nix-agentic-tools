# shellcheck shell=bash
if usage_cpa codex; then exit 0; fi

codex-app-server-usage | usage_project codex || {
	printf '%s\n' 'usage: invalid codex usage response' >&2
	exit 1
}
