# Group selected CPA offers (or concrete direct pins) into one manifest row per canonical model.
# Bind credential Readers to the models they cover before writing the pacing manifest.
{
  lib,
  catalog,
  cpaRoutes,
  credentialUsage,
  gptReaderCommand,
  launchRoutes,
  runtime,
  servedModels,
  techniques,
}: let
  # With no CPA client, only a concrete local pin identifies a launch-ready model.
  directOffers = let
    providers = import ../../cliproxyapi/lib/providers.nix {inherit lib catalog servedModels;};
    localRoutes = builtins.filter (route: route.target == runtime) launchRoutes;
    pins = lib.unique (lib.concatMap (route: map (technique: technique.model) route.techniques) localRoutes);
  in
    map (pin: let
      inherit (providers.canonical null pin.value) id;
    in {
      inherit id;
      maker = catalog.models.${id}.maker;
      model = pin.value;
    }) (builtins.filter (pin: !pin.isPattern) pins);
  selectedOffers = lib.filterAttrs (_: offers: offers != null) cpaRoutes;
  runtimeOffers = selectedOffers.${runtime} or directOffers;
  attributed = offer: (offer.instance or null) != null && (offer.credential or null) != null;
  publicOffer = offer: {
    inherit (offer) model;
    credential = offer.credential or null;
    instance = offer.instance or null;
  };
  modelReach = id: offers: {
    inherit id runtime;
    inherit (lib.head offers) maker;
    offers = lib.unique (map publicOffer offers);
  };
  byCredential = offers:
    lib.groupBy (offer: "${offer.instance}/${offer.credential}")
    (builtins.filter attributed offers);
  available = byCredential (lib.concatLists (builtins.attrValues selectedOffers));
  local = byCredential runtimeOffers;
  # Return fixed hours, a calendar-month marker, or null for an unsupported baseline key.
  baselinePeriod = window: let
    fixed = builtins.match "([1-9][0-9]*)([hd])" window;
  in
    if window == "monthly"
    then window
    else if fixed == null
    then null
    else
      lib.toInt (builtins.elemAt fixed 0)
      * (
        if builtins.elemAt fixed 1 == "d"
        then 24
        else 1
      );
  registration = name: settings: let
    inherit (settings) usage;
    technique = techniques.${usage.runtime}.${usage.technique} or null;
    builtInGpt = usage != null && usage.runtime == "codex" && usage.technique == "usage" && (technique.command or null) == gptReaderCommand;
    modelIds = offers: lib.unique (map (offer: offer.id) offers);
    models = modelIds local.${name};
    scope = _: meter:
      meter
      // {
        models =
          if meter.models == null
          then models
          else if lib.all (model: lib.elem model (modelIds available.${name})) meter.models
          then lib.intersectLists models meter.models
          else throw "delegate-routing.credentialUsage.${name}.meters: models must be offered by this credential";
      };
    periods = lib.mapAttrs (_: meter: baselinePeriod meter.window) (lib.filterAttrs (_: meter: meter.baseline) settings.meters);
    validBaseline = key: lib.elem settings.meters.${key}.layer ["main" "subscription"] && periods.${key} != null;
    meters =
      if !lib.all (meter: lib.elem meter.layer settings.layers) (builtins.attrValues settings.meters)
      then throw "delegate-routing.credentialUsage.${name}.meters: meters must name a registered layer"
      else if !lib.all validBaseline (builtins.attrNames periods)
      then throw "delegate-routing.credentialUsage.${name}.meters: a baseline must be on the main or subscription layer and use `monthly` or a positive whole number followed by `h` or `d`"
      else lib.filterAttrs (_: meter: meter.models != []) (lib.mapAttrs scope settings.meters);
  in {
    baselines = lib.mapAttrsToList (key: meter: {
      inherit (meter) models window;
      period = periods.${key};
      reader = name;
    }) (builtins.intersectAttrs periods meters);
    reader = {
      inherit meters;
      inherit (settings) layers pin transport;
      readerPool =
        if settings.readerPool == "codex" && builtInGpt
        then "gpt"
        else settings.readerPool;
      command =
        if usage == null || meters == {}
        then null
        else if technique != null && technique.enable && technique.kind == "usage" && technique.command != null && lib.trim technique.command != ""
        then technique.command
        else throw "delegate-routing.credentialUsage.${name}.usage: select an enabled Reader technique with a command";
    };
  };
  registrations =
    if lib.subtractLists (builtins.attrNames available) (builtins.attrNames credentialUsage) != []
    then throw "delegate-routing.credentialUsage: registrations must name a selected CPA credential"
    else lib.mapAttrs registration (builtins.intersectAttrs local credentialUsage);
  # Group only the scoped baseline windows reachable by each canonical model row.
  baselines = lib.concatMap (registered: registered.baselines) (builtins.attrValues registrations);
  baselinesByModel = lib.groupBy (binding: binding.model) (lib.concatMap
    (baseline:
      map (model: {
        inherit model;
        inherit (baseline) period reader window;
      })
      baseline.models)
    baselines);
  conflicts = lib.filterAttrs (_: bindings: builtins.length (lib.unique (map (binding: binding.period) bindings)) > 1) baselinesByModel;
  describeConflict = model: bindings: "${model}: ${lib.concatMapStringsSep ", " (binding: "${binding.reader} (${binding.window})") bindings}";
in
  if conflicts != {}
  then throw "delegate-routing.credentialUsage: model rows reach conflicting baseline periods (${lib.concatStringsSep "; " (lib.mapAttrsToList describeConflict conflicts)})"
  else {
    readers = lib.mapAttrs (_: registered: registered.reader) registrations;
    routes = lib.mapAttrsToList modelReach (lib.groupBy (offer: offer.id) runtimeOffers);
  }
