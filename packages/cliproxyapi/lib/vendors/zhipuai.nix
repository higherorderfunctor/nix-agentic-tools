# Z.ai owns static identities and credential defaults, keeping endpoints and tool repairs local.
{lib}: let
  # Read measured Z.ai facts at their owner, never through the catalog core.
  facts = import ../../../../lib/extracted/facts.nix {inherit lib;};
  # Missing or divergent facts fail at extraction's shared reader.
  extracted = facts.get (facts.load {dir = ../../extracted;}).aggregate "zhipuai";
  modelContextLengths = lib.mapAttrs (_: model: model.limit.context) extracted.modelDetails;
  # Z.ai serves GLM models; zhipuai is the maker namespace upstream ids use (OpenCode Go canonical_id).
  catalog = {
    models = lib.genAttrs (extracted.models ++ extracted.codingPlanOnly) (id: {
      maker = "zhipuai";
      source =
        if lib.elem id extracted.codingPlanOnly
        then ["cliproxyapi:zhipuai.codingPlanOnly"]
        else ["cliproxyapi:zhipuai.models"];
    });
    vendors.zhipuai.models = extracted.models;
  };
in {
  # Static contributions do not depend on the consumer's merged configuration.
  inherit catalog;
  # Both standalone callers and instances use this constructor and the selected identities.
  construct = servedModels: merged:
    extracted
    // {
      apis = lib.mapAttrs (_: api: api // {inherit modelContextLengths;}) extracted.apis;
      codexShellArgCleanup = true;
      models = map (id: let
        spellings = [id] ++ (servedModels.${id} or []);
      in
        lib.findFirst (name: lib.elem name extracted.models) id spellings)
      merged.vendors.zhipuai.models;
      toolAliases.ToolSearch = "ToolSearch_";
    };
  # Owner default spellings; consumers extend ai.cliproxyapi.servedModels.zhipuai.
  servedModels = lib.genAttrs extracted.models (id: [id]);
}
