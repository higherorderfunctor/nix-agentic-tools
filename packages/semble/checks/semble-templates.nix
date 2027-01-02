# Review gate for Semble's upstream agent-integration facts.
{
  lib,
  pkgs,
  ...
}: {
  checks = let
    reviewed = import ../lib/templateCoverage.nix;
    records = import ../lib/integrations.nix;
    snapshot = import ../lib/extracted.nix {inherit lib;};
    expectedNames = ["body_cli.md" "body_mcp.md" "claude.md" "codex.toml" "copilot.md" "kiro.md"];

    hash = builtins.hashString "sha256";
    reviewedTemplateNames = builtins.attrNames reviewed.templates;
    snapshotTemplateNames = builtins.attrNames snapshot.templates;
    exactNames = expected: actual: builtins.sort builtins.lessThan expected == builtins.sort builtins.lessThan actual;
    recordShapeIsValid = record: builtins.attrNames record == ["disposition" "reviewedHash"];
    templateHashesMatch = lib.all (name: reviewed.templates.${name}.reviewedHash == hash snapshot.templates.${name}) expectedNames;
    reviewedSurface =
      lib.mapAttrs (_: tool: {
        arguments = builtins.attrNames (tool.inputSchema.properties or {});
        required = builtins.sort builtins.lessThan (tool.inputSchema.required or []);
      })
      snapshot.mcpTools;

    pinMarker = "semble[mcp]==";
    pinnedVersionParts = lib.splitString pinMarker snapshot.instructions;
    pinnedVersion =
      if lib.length pinnedVersionParts < 2
      then null
      else lib.head (lib.splitString "\"" (lib.elemAt pinnedVersionParts 1));

    declaredPromptDependenciesCovered =
      lib.all (tool:
        reviewed.mcpSurface.reviewedTools ? ${tool}
        && lib.all
        (argument: lib.elem argument reviewed.mcpSurface.reviewedTools.${tool}.arguments)
        records.mcpTools.${tool})
      (builtins.attrNames records.mcpTools);
    mcpPrompt = builtins.readFile ../mcp-agent-instructions.md;
    promptMentionsDeclaredDependencies =
      lib.all (tool:
        lib.hasInfix "`mcp__semble__${tool}`" mcpPrompt
        && lib.all (argument: lib.hasInfix "`${argument}`" mcpPrompt) records.mcpTools.${tool})
      (builtins.attrNames records.mcpTools);
  in {
    semble-template-coverage =
      assert lib.assertMsg (exactNames expectedNames snapshotTemplateNames) "Semble template snapshot does not contain the exact reviewed template set";
      assert lib.assertMsg (exactNames expectedNames reviewedTemplateNames) "Semble template coverage does not classify the exact upstream template set";
      assert lib.assertMsg (builtins.attrNames reviewed.mcpSurface == ["disposition" "reviewedTools"]) "Semble MCP surface coverage must contain exactly disposition and reviewedTools";
      assert lib.assertMsg (lib.all (name: recordShapeIsValid reviewed.templates.${name}) expectedNames) "Every Semble template coverage record must contain exactly disposition and reviewedHash";
      assert lib.assertMsg templateHashesMatch "A Semble agent template changed; review the derivative and update templateCoverage.nix";
      assert lib.assertMsg (pinnedVersion == snapshot.version) "Semble installer instructions pin ${pinMarker}${
        if pinnedVersion == null
        then "<missing>"
        else pinnedVersion
      } but the packaged version is ${snapshot.version}";
      assert lib.assertMsg (reviewed.mcpSurface.reviewedTools == reviewedSurface) "The Semble MCP tools/list surface changed; review packages/semble/mcp-agent-instructions.md and update templateCoverage.nix";
      # Natural-language prompt correctness remains a review obligation. These two
      # assertions mechanically join its declared dependencies, literal references,
      # and the complete reviewed tools/list contract without pretending to parse
      # arbitrary prose.
      assert lib.assertMsg declaredPromptDependenciesCovered "A declared Semble MCP prompt dependency is absent from the reviewed surface";
      assert lib.assertMsg promptMentionsDeclaredDependencies "packages/semble/mcp-agent-instructions.md omits a declared Semble MCP tool or argument";
        pkgs.runCommand "semble-template-coverage" {} ''
          set -euETo pipefail
          shopt -s inherit_errexit 2>/dev/null || :
          echo "ok — every pinned Semble template has a reviewed content disposition" > "$out"
        '';
  };
}
