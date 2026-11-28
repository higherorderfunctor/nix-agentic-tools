# Check the packaged command, then exercise the checkout CLI against loopback endpoints.
{
  pkgs,
  self,
  ...
}: let
  inherit (pkgs.ai.generic) python-stack;
  python = import ../lib/usage-python.nix {inherit pkgs python-stack;};
  reader = self.packages.${pkgs.stdenv.hostPlatform.system}.zhipuai-usage;
in {
  checks.zhipuai-usage = pkgs.runCommand "zhipuai-usage" {nativeBuildInputs = [pkgs.pyright python];} ''
    set -euETo pipefail
    shopt -s inherit_errexit 2>/dev/null || :
    pyright --project ${../usage} --pythonpath "$(command -v python3)"
    status=0
    ${pkgs.lib.getExe reader} 2>route-error || status=$?
    test "$status" = 1
    grep -Fx 'usage: expected route claude or codex' route-error
    python3 -I -B ${../.}/checks/usage/test_usage.py
    touch "$out"
  '';
}
