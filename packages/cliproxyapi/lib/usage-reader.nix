# Keep the public command independent of the routing package that exports it.
{
  pkgs,
  python-stack,
}: let
  python = import ./usage-python.nix {inherit pkgs python-stack;};
in
  (import ../../../lib/strict-shell-application.nix pkgs) {
    name = "proxy-accounted-usage";
    text = ''exec ${python}/bin/python3 -I -m cliproxyapi.usage.cli "$@"'';
  }
