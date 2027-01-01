# Runs ./user-mode.sh against the 2.x candidate binaries: upstream's launcher
# in --mode=native-user as the unprivileged build user, from `cpamp
# initialize` through two starts and stops. Linux only, because upstream
# refuses native-user elsewhere. Imported by ../checks.nix;
# ../docs/cpa-manager-plus-user-mode.md records what it pins.
{
  lib,
  pkgs,
  self,
  ...
}: let
  inherit (self.ciPackages.${pkgs.stdenv.hostPlatform.system}.cpa-manager-plus.passthru) cpamp cpampIngress cpampLauncher;
  # procps also serves the launcher: it runs `ps` to record each child's start
  # and command line in run/*.pid.
  tools = with pkgs; [coreutils curl findutils gnugrep gnused jq procps];
in {
  checks = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
    cpa-manager-plus-user-mode = pkgs.runCommand "cpa-manager-plus-user-mode" {} ''
      set -euETo pipefail
      shopt -s inherit_errexit 2>/dev/null || :
      bash ${./user-mode.sh} ${lib.makeBinPath tools} ${lib.getExe cpampLauncher} ${lib.getExe cpamp} ${lib.getExe cpampIngress}
      touch "$out"
    '';
  };
}
