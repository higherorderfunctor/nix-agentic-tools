# Resolve explicit per-model windows against route evidence for manual callers
# and runtime callbacks, without changing advertised capacity.
{lib}: {
  policy,
  routes ? null,
}: let
  # Null routes mean no inventory; empty models on a route mean open eligibility.
  eligible = id: route: route.models == [] || lib.elem id route.models;
  bounds = {
    context ? null,
    input ? null,
  }:
    lib.optional (input != null) input
    ++ lib.optional (context != null) context;
  decide = id: requested: let
    offers = lib.filter (eligible id) (lib.defaultTo [] routes);
    window = lib.foldl' lib.min requested (lib.concatMap (route: bounds (route.modelLimits.${id} or {})) offers);
  in
    if routes != null && offers == []
    then {warning = "Compaction for `${id}` was not applied: no selected route grants this model.";}
    else {inherit window;};
  decisions = assert lib.assertMsg (builtins.isAttrs policy && removeAttrs policy ["models"] == {}) "Expected an inference compaction policy with only `models`.";
    lib.mapAttrs decide (policy.models or {});
in {
  windows = lib.mapAttrs (_: decision: decision.window) (lib.filterAttrs (_: decision: decision ? window) decisions);
  warnings = lib.concatMap (decision: lib.toList (decision.warning or [])) (builtins.attrValues decisions);
}
