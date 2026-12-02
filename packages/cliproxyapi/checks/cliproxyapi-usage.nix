# The CPA transport binds one credential and forwards through api-call against
# recorded replies, direct HTTP keeps its token on one origin, and the transport
# type-checks strictly beside the generic transport it shares.
{pkgs, ...}: let
  inherit (pkgs.ai.generic) python-stack;
  usagePython = import ../lib/usage-python.nix {inherit pkgs python-stack;};
  reader = import ../lib/usage-reader.nix {inherit pkgs python-stack;};
  strict = ''
    set -euETo pipefail
    shopt -s inherit_errexit 2>/dev/null || :
  '';
in {
  checks = {
    cliproxyapi-accounted-usage = pkgs.runCommand "cliproxyapi-accounted-usage" {nativeBuildInputs = [usagePython];} ''
      ${strict}
      mkdir -p cliproxyapi/checks
      cp -r ${../usage} cliproxyapi/usage
      cp -r ${./usage} cliproxyapi/checks/usage
      python3 -I -B cliproxyapi/checks/usage/test_usage.py ${reader}/bin/proxy-accounted-usage
      touch "$out"
    '';
    cliproxyapi-usage-transport = pkgs.runCommand "cliproxyapi-usage-transport" {nativeBuildInputs = [usagePython];} ''
      ${strict}
      python3 -I -B ${./transport}/test_transport.py
      touch "$out"
    '';
    cliproxyapi-usage-types = pkgs.runCommand "cliproxyapi-usage-types" {nativeBuildInputs = [pkgs.pyright usagePython];} ''
      ${strict}
      pyright --project ${../usage} --pythonpath "$(command -v python3)"
      touch "$out"
    '';
  };
}
