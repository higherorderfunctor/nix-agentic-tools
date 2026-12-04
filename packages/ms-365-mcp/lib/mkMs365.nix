# Factory-of-factory for ms-365-mcp, called as `lib.ai.mcpServers.mkMs365`.
# The entry it returns is a raw command whose args carry the settings-generated
# argv; an entry that names the package instead renders the same mapping
# through modules/mcp-server.nix.
{
  lib,
  pkgs,
  ...
}: let
  owner = "ms-365-mcp";
  extracted = import ./extracted.nix {inherit lib;};
  mcpLib = import ../../../lib/mcp.nix {inherit lib;};
  factory = lib.ai.mcpServer.mkMcpServer {
    name = owner;
    defaults = {
      package = pkgs.ai.mcpServers.${owner};
      type = "stdio";
      command = (mcpLib.loadServer owner).meta.modes.stdio;
      args = [];
    };
  };
in
  consumerArgs: let
    evaluated = mcpLib.evalSettings owner (consumerArgs.settings or {});
  in
    factory (
      consumerArgs
      // {
        args = extracted.settingsToArgs evaluated ++ (consumerArgs.args or []);
        settings = {};
      }
    )
