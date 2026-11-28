# Check the exported command, strictly type-check the Reader and exercise its checkout CLI offline.
{
  pkgs,
  self,
  ...
}: let
  inherit (pkgs.ai.generic) python-stack;
  python = import ../lib/usage-python.nix {inherit pkgs python-stack;};
  command = self.packages.${pkgs.stdenv.hostPlatform.system}.opencode-usage;
in {
  checks.opencode-go-usage = pkgs.runCommand "opencode-go-usage" {nativeBuildInputs = [pkgs.pyright python];} ''
    set -euETo pipefail
    shopt -s inherit_errexit 2>/dev/null || :
    pyright --project ${../usage} --pythonpath "$(command -v python3)"
    if diagnostic=$(${pkgs.lib.getExe command} 2>&1); then exit 1; fi
    [[ $diagnostic == 'opencode-usage: expected route claude or codex' ]]
    ${python}/bin/python3 -B ${../.}/checks/usage/test_usage.py
    touch "$out"
  '';
}
