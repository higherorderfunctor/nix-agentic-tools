# Public package for the existing cloudflare-usage command.
{pkgs, ...}:
(import ../../../../lib/default.nix).ai.cloudflare-usage.usageReader {
  inherit pkgs;
  inherit (pkgs.ai.generic) python-stack;
}
