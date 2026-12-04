# Resolve compaction policy against route evidence for manual callers and
# runtime callbacks: explicit per-model windows, else an opt-in fallback for
# untuned large routes. Advertised capacity never changes.
{lib}: {
  policy,
  routes ? null,
  # Served IDs the runtime tunes itself; the fallback leaves them to it.
  nativeCompactionModels ? [],
}: let
  fallback = policy.fallback or null;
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
  # A fallback window needs a qualifying total on every eligible offer. One
  # large known offer beside an opaque route is reported; a small or wholly
  # unknown ID is not what the fallback is for.
  fallbackFor = id: let
    offers = lib.filter (eligible id) routes;
    total = route: (route.modelLimits.${id} or {}).context or null;
    qualifies = route: (total route) != null && (total route) >= fallback.minContext;
    opaque = lib.filter (route: total route == null) offers;
  in
    if lib.all qualifies offers
    then decide id fallback.window
    else lib.optionalAttrs (opaque != [] && lib.any qualifies offers) {blocked = map (route: route.name) opaque;};
  decisions = assert lib.assertMsg (builtins.isAttrs policy && removeAttrs policy ["fallback" "models"] == {}) "Expected an inference compaction policy with only `models` and `fallback`.";
    lib.mapAttrs decide (policy.models or {})
    // lib.optionalAttrs (fallback != null && routes != null) (
      lib.genAttrs (
        lib.subtractLists (builtins.attrNames (policy.models or {}) ++ nativeCompactionModels)
        (lib.unique (lib.concatMap (route: route.models) routes))
      )
      fallbackFor
    );
  blocked = lib.filterAttrs (_: decision: decision ? blocked) decisions;
  named = lib.concatMapStringsSep ", " (id: "`${id}`");
in {
  windows = lib.mapAttrs (_: decision: decision.window) (lib.filterAttrs (_: decision: decision ? window) decisions);
  warnings =
    lib.concatMap (decision: lib.toList (decision.warning or [])) (builtins.attrValues decisions)
    ++ lib.optional (blocked != {}) "Fallback compaction does not cover ${named (builtins.attrNames blocked)}: an eligible route (${named (lib.unique (lib.concatMap (decision: decision.blocked) (builtins.attrValues blocked)))}) publishes no total, so a qualifying window cannot be guaranteed.";
}
