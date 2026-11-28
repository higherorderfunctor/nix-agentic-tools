# Check the direct transport types, the checkout against the fake server, and the published command.
{
  pkgs,
  self,
  ...
}: let
  python = import ../lib/usage-python.nix {
    inherit pkgs;
    inherit (pkgs.ai.generic) python-stack;
  };
  packages = self.packages.${pkgs.stdenv.hostPlatform.system};
  inherit (packages.delegate-routing-content.usageScripts) openai-platform-usage;
in {
  checks.openai-platform-usage = assert openai-platform-usage == packages.openai-platform-usage;
    pkgs.runCommand "openai-platform-usage-check" {
      __darwinAllowLocalNetworking = true;
      nativeBuildInputs = [pkgs.pyright python];
    } ''
      set -euETo pipefail
      shopt -s inherit_errexit 2>/dev/null || :
      pyright --project ${../usage} --pythonpath ${python}/bin/python3
      ${python}/bin/python3 -B ${../.}/checks/usage/test_usage.py
      ${pkgs.lib.getExe openai-platform-usage} --help >/dev/null
      touch "$out"
    '';
}
