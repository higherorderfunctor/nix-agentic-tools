# Keep the standalone command independent of the caller's Python environment.
{
  pkgs,
  python-stack,
}: let
  python = import ./usage-python.nix {inherit pkgs python-stack;};
in
  (import ../../../lib/strict-shell-application.nix pkgs) {
    name = "cloudflare-usage";
    meta = {
      description = "Read daily Cloudflare Workers AI neurons through CPA";
      mainProgram = "cloudflare-usage";
    };
    text = ''exec ${python}/bin/python3 -I -m cloudflare_usage.usage.cli "$@"'';
  }
