# Run the installed Reader without loading Python modules from the caller's directory.
{
  pkgs,
  python-stack,
}: let
  python = import ./usage-python.nix {inherit pkgs python-stack;};
in
  (import ../../../lib/strict-shell-application.nix pkgs) {
    name = "zhipuai-usage";
    text = ''exec ${python}/bin/python3 -I -m zhipuai_usage.usage.cli "$@"'';
  }
