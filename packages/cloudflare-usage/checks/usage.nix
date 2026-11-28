# Exercise the owner sources against local CPA traffic and check the public entry point.
{
  pkgs,
  self,
  ...
}: let
  inherit (pkgs.ai.generic) python-stack;
  python = import ../lib/usage-python.nix {inherit pkgs python-stack;};
  package = self.packages.${pkgs.stdenv.hostPlatform.system}.cloudflare-usage;
in {
  checks = pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
    cloudflare-usage = pkgs.runCommand "cloudflare-usage" {nativeBuildInputs = [pkgs.pyright python];} ''
      set -euETo pipefail
      shopt -s inherit_errexit 2>/dev/null || :
      pyright --project ${../usage} --pythonpath "$(command -v python3)"
      PACKAGED_CLOUDFLARE_USAGE=${package}/bin/cloudflare-usage python3 -B ${../.}/checks/usage/test_usage.py
      if ${package}/bin/cloudflare-usage 2>diagnostic; then exit 1; fi
      ${pkgs.gnugrep}/bin/grep -Fx 'usage: expected route claude or codex' diagnostic
      touch "$out"
    '';
  };
}
