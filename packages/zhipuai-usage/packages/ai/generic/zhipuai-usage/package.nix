{pkgs, ...}:
(import ../../../../lib/default.nix).ai.zhipuai-usage.usageReader {
  inherit pkgs;
  inherit (pkgs.ai.generic) python-stack;
}
