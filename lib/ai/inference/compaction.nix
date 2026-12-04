# Manual callers and runtime callbacks pass a typed policy and route evidence
# to derive safe per-model windows and warnings without changing model capacity.
# An offer's modelLimits may include a caller-known responseReserve in tokens,
# but only if the caller has not already budgeted it.
{lib}: {
  policy,
  routes ? null,
}: let
  # Null routes mean no inventory; empty models on a route mean open eligibility.
  eligible = id: route: route.models == [] || lib.elem id route.models;
  bounds = {
    context ? null,
    input ? null,
    responseReserve ? null,
  }:
    lib.optional (input != null) input
    ++ lib.optional (context != null) context
    ++ lib.optional (context != null && responseReserve != null) (context - responseReserve);
  decide = id: requested: let
    offers = lib.filter (eligible id) (lib.defaultTo [] routes);
    window = lib.foldl' lib.min requested (lib.concatMap (route: bounds (route.modelLimits.${id} or {})) offers);
  in
    if routes != null && offers == []
    then {warning = "Compaction for `${id}` was not applied: no selected route grants this model.";}
    else if window <= 0
    then {warning = "Compaction for `${id}` was not applied: the known bounds leave no room for a positive window.";}
    else {inherit window;};
  decisions = lib.mapAttrs decide (policy.models or {});
in {
  windows = lib.mapAttrs (_: decision: decision.window) (lib.filterAttrs (_: decision: decision ? window) decisions);
  warnings = lib.concatMap (decision: lib.toList (decision.warning or [])) (builtins.attrValues decisions);
}
