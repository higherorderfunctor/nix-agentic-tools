# The server definition `lib/mcp.nix` reads for an `ai.mcpServers.ms-365-mcp`
# entry: the typed settings of ../lib/extracted.nix, lowered to the server's
# argv. The server keeps its own login and token cache, so no setting carries a
# secret.
{lib, ...}: let
  extracted = import ../lib/extracted.nix {inherit lib;};
in {
  meta = {
    modes.stdio = "ms-365-mcp-server";
    scope = "remote";
  };

  inherit (extracted) settingsOptions;

  settingsToEnv = _cfg: _mode: {};

  settingsToArgs = cfg: _mode: extracted.settingsToArgs cfg.settings;
}
