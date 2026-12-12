# Drift check: the host's fresh extraction of the flag registrations must match
# the committed Linux raw. The typed settings read these facts, so the needs
# they were written against travel with the check.
{
  extractedLib,
  pkgs,
  self,
  ...
}: {
  checks = (extractedLib {inherit pkgs;}).mkOwnerCheck {
    dir = ../extracted;
    name = "mcp-grafana";
    needs = [
      # A dependency's init flag the binary accepts, kept apart from the server's.
      {
        key = "cli.dependencyFlags.--standalone.kind";
        value = "bool";
      }
      # The shape main() registers in: a function, not a Var twin.
      {
        key = "cli.flags.--address.kind";
        value = "string";
      }
      {
        key = "cli.flags.--server-tls-cert-file.kind";
        value = "string";
      }
      # The fact key is flat; argv still needs the original name.
      {
        key = "cli.flags.--server-tls-cert-file.name";
        value = "--server.tls-cert-file";
      }
    ];
    package = self.ciPackages.${pkgs.stdenv.hostPlatform.system}.mcp-grafana;
  };
}
