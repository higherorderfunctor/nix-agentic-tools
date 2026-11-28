# Run the command and its type checker with the same transport and envelope modules.
{
  pkgs,
  python-stack,
}: let
  args = {inherit pkgs python-stack;};
  credentialModule = (import ../../credential-usage/lib/default.nix).ai.credential-usage.pythonModule args;
  readerModule = import ./python-module.nix args;
in
  python-stack.withPackages (ps: [ps.pydantic ps.urllib3 credentialModule readerModule])
