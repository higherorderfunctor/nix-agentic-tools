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
      # The shape main() registers in: a function, not a Var twin.
      {
        key = "cli.flags.--address.kind";
        value = "string";
      }
      # A name holding a dot, which `children` splits on and drops; `expect`
      # still reaches it by its exact path.
      {
        key = "cli.flags.--server.tls-cert-file.kind";
        value = "string";
      }
    ];
    package = self.ciPackages.${pkgs.stdenv.hostPlatform.system}.mcp-grafana;
  };
}
