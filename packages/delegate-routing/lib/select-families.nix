# Non-empty selector fields are conjunctive; selectors themselves are alternatives.
{
  lib,
  servedModels ? {},
}: let
  inherit (import ./vocabulary.nix) tiers;
  tierRanks = builtins.listToAttrs (lib.imap0 (value: name: {inherit name value;}) tiers);
  automatic = {
    runtime,
    extraRuntimes,
    manualExternalDelegates,
  }:
    [runtime] ++ lib.subtractLists manualExternalDelegates (lib.unique extraRuntimes);
  flatten = families:
    lib.concatMap
    (vendor: lib.mapAttrsToList (name: family: family // {inherit name vendor;}) families.${vendor})
    (builtins.attrNames families);
  select = families: selectors:
    lib.sort
    (a: b: tierRanks.${a.tier} < tierRanks.${b.tier})
    (builtins.filter
      (family:
        lib.any
        (selector: let
          fields = lib.filterAttrs (_: values: values != []) selector;
          values = {
            families = family.name;
            tiers = family.tier;
            vendors = family.vendor;
          };
        in
          fields != {} && lib.all (field: builtins.elem values.${field} fields.${field}) (builtins.attrNames fields))
        selectors)
      (flatten families));
in {
  inherit automatic flatten select;

  # Rendered skills and acceptance inventory share this view. Kiro workflows
  # replace the main session's invoke tool regardless of technique overrides.
  effectiveTechniques = config: let
    cli = config.ai.kiro.cli or {};
    portable = config.ai.programs.delegate-routing;
    agentFilesAvailable =
      (config.ai.claude.enable or false)
      && (import ../../../lib/ai/ai-common.nix {inherit lib;}).resolveOverride {
        topValue = portable.enable;
        cliValue = portable.runtimes.claude.enable or null;
      };
    # Home Manager delivers the global setting, so its value decides. Devenv
    # cannot read or write that global file; it trusts the friendly switch and
    # warns at shell entry when the setting is absent.
    workflowSetting = cli.native.settings.chat.enableWorkflows or null;
    workflowAvailable =
      if workflowSetting == null
      then cli.workflows.enable or false
      else workflowSetting;
  in
    lib.mapAttrs (runtime: settings:
      lib.mapAttrs (name: node:
        node
        // {
          enable =
            node.enable
            && (runtime != "kiro" || name != "invoke_sub_agent" || !workflowAvailable)
            && (runtime != "kiro" || name != "run_workflow" || workflowAvailable)
            && (runtime != "claude" || name != "Agent with generated agent file" || agentFilesAvailable);
        })
      settings.techniques)
    config.ai.programs.delegate-routing.runtimes;

  # Concrete launches require a known maker; unknown offers remain inspectable.
  validateId = catalog: offers: id: let
    providers = import ../../cliproxyapi/lib/providers.nix {inherit lib catalog servedModels;};
    matching =
      if offers == null
      then []
      else lib.filter (offer: offer.model == id) offers;
    identities =
      if offers == null
      then [canonical.id]
      else lib.unique (map (offer: offer.id) matching);
    canonical = providers.canonical null id;
  in
    if offers != null && matching == []
    then throw "delegate-routing: model `${id}` is not offered by the selected CPA client."
    else if (offers == null && canonical.errors != []) || lib.length identities != 1
    then throw "delegate-routing: ambiguous launch identity `${id}`."
    else if (catalog.models.${lib.head identities}.maker or null) == null
    then throw "delegate-routing: concrete model `${id}` requires a catalog identity with a maker."
    else id;
}
