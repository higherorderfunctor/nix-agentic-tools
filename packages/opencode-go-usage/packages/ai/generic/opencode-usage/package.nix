{pkgs, ...}:
(import ../../../../lib/default.nix).ai.opencode-go-usage.usageReader {
  inherit pkgs;
  inherit (pkgs.ai.generic) python-stack;
}
