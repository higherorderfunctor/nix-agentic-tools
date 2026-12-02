{pkgs, ...}: let
  inherit (import ../delegate-routing/lib/usage-python.nix {inherit pkgs;}) usagePython;
in {
  checks.chatgpt-codex-app-server-usage = pkgs.runCommand "chatgpt-codex-app-server-usage" {} ''
    set -euETo pipefail
    shopt -s inherit_errexit 2>/dev/null || :
    ${usagePython}/bin/python3 -I -B ${./.}/checks/usage/test_app_server.py
    touch "$out"
  '';
  imports = [./checks/catalog.nix ./checks/chatgpt-codex-daemon-selection.nix ./checks/chatgpt-codex-extracted.nix ./checks/chatgpt-codex-hook-trust.nix ./checks/chatgpt-codex-inference.nix ./checks/chatgpt-codex-package-layout.nix ./checks/chatgpt-codex-project-doc-preflight.nix ./checks/chatgpt-codex-readonly-config.nix ./checks/chatgpt-codex-session-trust.nix ./checks/module-eval.nix];
}
