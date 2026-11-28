# The Codex usage Reader type-checks strictly against the envelope and the
# transports it imports. Its public command still accepts legacy CPA settings.
{pkgs, ...}: let
  inherit (pkgs.ai.generic) python-stack;
  python = import ../lib/usage-python.nix {inherit pkgs python-stack;};
  reader = (import ../lib/default.nix).ai.chatgpt-codex.usageReader {
    inherit pkgs python-stack;
  };
in {
  checks.chatgpt-codex-usage-types = pkgs.runCommand "chatgpt-codex-usage-types" {nativeBuildInputs = [pkgs.pyright python];} ''
    set -euETo pipefail
    shopt -s inherit_errexit 2>/dev/null || :
    pyright --project ${../usage} --pythonpath "$(command -v python3)"
    python3 -B ${../.}/checks/usage/test_usage.py
    status=0
    env -i PATH="$TMPDIR" DELEGATE_USAGE_CPA_CODEX_URL=http://127.0.0.1 \
      ${reader}/bin/codex-usage >stdout 2>stderr || status=$?
    test "$status" = 1
    test ! -s stdout
    diff -u <(printf '%s\n' 'usage: incomplete codex proxy configuration') stderr
    touch "$out"
  '';
}
