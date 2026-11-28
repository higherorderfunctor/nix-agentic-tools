{pkgs, ...}:
(import ../../../../lib/default.nix).ai.openai-platform-usage.usageReader {
  inherit pkgs;
  inherit (pkgs.ai.generic) python-stack;
}
