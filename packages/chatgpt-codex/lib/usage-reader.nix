# Use the caller’s Codex CLI unless the consumer selects a package.
{
  pkgs,
  python-stack,
  codex ? null,
  cpa ? null,
}: let
  publicPolicy = binding:
    builtins.intersectAttrs {
      retries = null;
      timeout = null;
    } (binding.policy or {});
  python = import ./usage-python.nix {inherit pkgs python-stack;};
in
  (import ../../../lib/strict-shell-application.nix pkgs) {
    name = "codex-usage";
    runtimeInputs = pkgs.lib.optional (codex != null) codex;
    text =
      pkgs.lib.optionalString (cpa != null) ''
        export CODEX_USAGE_CPA_BINDING=${pkgs.lib.escapeShellArg (builtins.toJSON {
          inherit (cpa) endpoint managementKeyFile;
          pin = cpa.pin or null;
          policy = publicPolicy cpa;
        })}
      ''
      + ''exec ${python}/bin/python3 -I -m chatgpt_codex.usage.cli "$@"'';
  }
