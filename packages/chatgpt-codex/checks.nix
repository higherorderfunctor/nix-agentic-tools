{
  lib,
  pkgs,
  ...
}: let
  inherit (import ../delegate-routing/lib/usage-python.nix {inherit pkgs;}) usagePython;
  ps =
    if pkgs.stdenv.hostPlatform.isDarwin
    then pkgs.darwin.ps
    else pkgs.procps;
  source = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [./checks/usage ./usage];
  };
in {
  checks.chatgpt-codex-app-server-usage =
    pkgs.runCommand "chatgpt-codex-app-server-usage" {
      nativeBuildInputs = [ps];
    } ''
      set -euETo pipefail
      shopt -s inherit_errexit 2>/dev/null || :
      ${usagePython}/bin/python3 -I -B ${source}/checks/usage/test_app_server.py
      touch "$out"
    '';
  imports = [./checks/catalog.nix ./checks/chatgpt-codex-daemon-selection.nix ./checks/chatgpt-codex-extracted.nix ./checks/chatgpt-codex-hook-trust.nix ./checks/chatgpt-codex-inference.nix ./checks/chatgpt-codex-package-layout.nix ./checks/chatgpt-codex-project-doc-preflight.nix ./checks/chatgpt-codex-readonly-config.nix ./checks/chatgpt-codex-session-trust.nix ./checks/module-eval.nix ./checks/usage.nix];
}
