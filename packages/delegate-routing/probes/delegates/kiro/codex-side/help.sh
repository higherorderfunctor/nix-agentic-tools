#!/usr/bin/env bash
set -euETo pipefail
shopt -s inherit_errexit 2>/dev/null || :
# usage: help.sh   — codex:R1: --version, --help of root/chat/acp/settings/agent/crew/mcp and the
# binary sha256 of the pinned kiro-cli, into <work>/help (work = $PROBE_OUT/kiro-help or a temp dir).
D="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR
# shellcheck source=../../common/pin.sh
source "$D/../../common/pin.sh"
U="${KIRO_PKG:?set KIRO_PKG to the prebuilt pinned kiro-cli.unwrapped}/bin"
out="$(probe_workdir kiro-help)/help"
mkdir -p "$out"
mkdir -p "$out/home"
kiro=(unshare -rn env -i HOME="$out/home" PATH="$U:/usr/bin:/bin" "$U/kiro-cli")
"${kiro[@]}" --version >"$out/version.txt"
"${kiro[@]}" --help >"$out/root.txt"
for command in chat acp settings agent crew mcp; do
	"${kiro[@]}" "$command" --help >"$out/$command.txt" 2>&1
done
sha256sum "$U/.kiro-cli-wrapped" >"$out/binary.sha256"
printf 'help: %s\n' "$out"
