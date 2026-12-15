# The typed settings of ms-365-mcp as a consumer of `ai.mcpServers.ms-365-mcp`
# meets them: the argv they lower to through the factory and through the server
# module, and the classification they are generated from.
{
  lib,
  pkgs,
  harness,
  ...
}: let
  inherit (import ../../../lib/testing/factory-harness.nix {inherit lib pkgs harness;}) mkTest;
  inherit (harness) checkRows hmLib rejectsChange;
  mcpLib = import ../../../lib/mcp.nix {inherit lib;};
  extracted = import ../lib/extracted.nix {inherit lib;};
  factory =
    import ../lib/mkMs365.nix
    {
      lib = hmLib;
      pkgs = pkgs // {ai = (pkgs.ai or {}) // {mcpServers = ((pkgs.ai or {}).mcpServers or {}) // {ms-365-mcp = pkgs.hello;};};};
    };
  argsFor = input: (factory {settings = input;}).args;
  # `{}` is a setting row, named after its flag.
  settingRows = flags: lib.genAttrs flags (_: {});
  # The entry a consumer declares: `ai.mcpServers.<key> = { package; settings; }`.
  packageEntry = mcpLib.renderServer pkgs "ms-365-mcp" (mcpLib.mkStdioEntry {
    package = pkgs.hello;
    settings = {
      messageSignoff = false;
      readOnly = true;
    };
  });
  # A classification and an option table that each hold one flag the other
  # lacks; `reportOf` reads names only.
  diff = extracted.reportOf {
    classification = settingRows ["--b" "--c"];
    options = settingRows ["--a" "--b"];
  };
in {
  checks = {
    factory-ms-365-argv = mkTest "ms-365-mcp-argv" (checkRows "settings to argv" {
      "a true boolean is the bare flag" = argsFor {readOnly = true;} == ["--read-only"];
      "the short-only flag is passed under the name its row gives it" = argsFor {verbose = true;} == ["-v"];
      "a false negated setting is passed as its --no- flag" = argsFor {messageSignoff = false;} == ["--no-message-signoff"];
      "a true negated setting passes nothing, since its flag would say the opposite" = argsFor {messageSignoff = true;} == [];
      "a value with spaces is one argv word" = argsFor {messageSignoffPrefix = "Sent by an agent";} == ["--message-signoff-prefix=Sent by an agent"];
      "an excluded flag is refused as an unknown option" = rejectsChange argsFor {
        valid = {readOnly = true;};
        invalid = {
          readOnly = true;
          http = "127.0.0.1:3000";
        };
        expected = ["--read-only"];
      };
      "two flags naming one setting are refused" = rejectsChange extracted.settingNames {
        valid = settingRows ["--foo"];
        invalid = settingRows ["--foo" "--no-foo"];
        expected = {"--foo" = "foo";};
      };
      "the package entry runs the server binary with the settings argv" = packageEntry.command == "${pkgs.hello}/bin/ms-365-mcp-server" && packageEntry.args == ["--no-message-signoff" "--read-only"];
    });

    factory-ms-365-report = mkTest "ms-365-mcp-report" (checkRows "option classification" {
      "the committed option table and the classification agree: ${builtins.toJSON extracted.report}" =
        extracted.report
        == {
          staleClassification = [];
          unclassifiedOptions = [];
        };
      "a classification row whose flag the table no longer prints is stale" = diff.staleClassification == ["--c"];
      "a printed option without a classification row is unclassified" = diff.unclassifiedOptions == ["--a"];
    });
  };
}
