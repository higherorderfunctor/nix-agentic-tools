{pkgs, ...}: {
  imports = [
    ./checks/command-shell.nix
    ./checks/docs-skill.nix
    ./checks/kimchi-codeql-network.nix
    ./checks/kimchi-codeql-request-callers.nix
    ./checks/kimchi-codeql-request-evidence.nix
    ./checks/kimchi-codeql.nix
    ./checks/kimchi-egress-scan-pins.nix
    ./checks/kimchi-extracted.nix
    ./checks/kimchi-surface-judgments.nix
    ./checks/module-eval.nix
    ./checks/native-options.nix
    ./checks/package-identity.nix
    ./checks/pr-watch-resource.nix
    ./checks/workflows-source.nix
  ];
  testing.homeManagerAiPackages.kimchi = pkgs.writeShellScriptBin "kimchi" ''
    set -euETo pipefail
    shopt -s inherit_errexit 2>/dev/null || :
    exec true
  '';
}
