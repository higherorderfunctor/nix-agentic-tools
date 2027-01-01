# Builds the three 2.x candidate binaries, including cpamp's `--version`
# install check. CI builds top-level packages and flake checks only, so
# without this the passthru candidates would never be fetched or compiled.
# Linux only, matching the user-mode proof that runs them. Imported by
# ../checks.nix.
{
  lib,
  pkgs,
  self,
  ...
}: let
  inherit (self.ciPackages.${pkgs.stdenv.hostPlatform.system}.cpa-manager-plus.passthru) cpamp cpampIngress cpampLauncher;
in {
  checks = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
    cpa-manager-plus-candidate = pkgs.linkFarm "cpa-manager-plus-candidate" {
      inherit cpamp;
      cpamp-ingress = cpampIngress;
      cpamp-launcher = cpampLauncher;
    };
  };
}
