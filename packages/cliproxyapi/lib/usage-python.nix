# The packaged command and its owner checks share this interpreter and timezone database.
{
  pkgs,
  python-stack,
}: let
  args = {inherit pkgs python-stack;};
  cpa = import ./python-module.nix args;
  credential = (import ../../credential-usage/lib/default.nix).ai.credential-usage.pythonModule args;
in
  python-stack.withPackages (ps: [ps.pydantic ps.tzdata ps.urllib3 cpa credential])
