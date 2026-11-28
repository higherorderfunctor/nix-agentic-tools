# Isolate the technique command from the caller's Python packages.
{
  pkgs,
  python-stack,
}: let
  python = import ./usage-python.nix {inherit pkgs python-stack;};
in
  (import ../../../lib/strict-shell-application.nix pkgs) {
    name = "openai-platform-usage";
    text = ''exec ${python}/bin/python3 -I -m openai_platform.usage.cli "$@"'';
  }
