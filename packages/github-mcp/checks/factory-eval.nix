# Factory contracts for this owner or shared primitive.
{
  lib,
  pkgs,
  harness,
  ...
}: let
  inherit (import ../../../lib/testing/factory-harness.nix {inherit lib pkgs harness;}) mkTest;
in {
  checks = {
    # The rendered child argv carries --read-only only when readOnly is set.
    # Only stdio is checked: the HTTP launch bridges to this same stdio child.
    factory-github-mcp-read-only-args = let
      mcp = harness.mcpLib;
      stdioArgs = settings:
        mcp.effectiveArgs "github-mcp" (mcp.mkCfgShim {
          evaluatedSettings = mcp.evalSettings "github-mcp" settings;
        }) "stdio" [];
      name = "github-mcp-read-only-args";
    in
      mkTest name (harness.checkRows name {
        "default settings omit --read-only" = stdioArgs {} == ["--toolsets" "all"];
        "readOnly forwards --read-only" = stdioArgs {readOnly = true;} == ["--toolsets" "all" "--read-only"];
      });

    # The service submodule reads settingsOptions directly; the standalone
    # merge also lets callers omit the credential reference.
    factory-loadServer-github-mcp-from-package-dir = mkTest "loadServer-github-mcp-from-package-dir" (
      let
        serverDef = harness.mcpLib.loadServer "github-mcp";
      in
        serverDef.settingsOptions ? credentials
        && (harness.mcpLib.evalSettings "github-mcp" {}).credentials == null
    );
  };
}
