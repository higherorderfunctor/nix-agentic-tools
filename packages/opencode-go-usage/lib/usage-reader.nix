# Keep the route positional and credential environment intact for the Reader.
{
  pkgs,
  python-stack,
}: let
  python = import ./usage-python.nix {inherit pkgs python-stack;};
in
  (import ../../../lib/strict-shell-application.nix pkgs) {
    name = "opencode-usage";
    text = ''exec ${python}/bin/python3 -I -m opencode_go.usage.cli "$@"'';
  }
