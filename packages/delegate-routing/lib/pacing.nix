# Group selected CPA offers (or concrete direct pins) into one manifest row per canonical model.
# Credential registrations supply the reachable layers and bound Readers.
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
    registered = builtins.attrValues settings.meters;
    validBaseline = meter: !meter.baseline || (lib.elem meter.layer ["main" "subscription"] && !lib.hasInfix ":" meter.window);
    meters =
      if !lib.all (meter: lib.elem meter.layer settings.layers) registered
      then throw "delegate-routing.credentialUsage.${name}.meters: meters must name a registered layer"
      else if !lib.all validBaseline registered
      then throw "delegate-routing.credentialUsage.${name}.meters: a baseline must be an unnested main or subscription window"
      else lib.filterAttrs (_: meter: meter.models != []) (lib.mapAttrs scope settings.meters);
  in {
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
  readers =
    if lib.subtractLists (builtins.attrNames available) (builtins.attrNames credentialUsage) != []
    then throw "delegate-routing.credentialUsage: registrations must name a selected CPA credential"
    else lib.mapAttrs registration (builtins.intersectAttrs local credentialUsage);
  baselinePoolsFor = name: reader: let
    baselineMeters = lib.filter (meter: meter.baseline) (builtins.attrValues reader.meters);
    makersFor = meter:
      lib.unique (map (offer: offer.maker) (lib.filter
        (offer: offer.maker != null && lib.elem offer.id meter.models)
        local.${name}));
  in
    lib.concatMap makersFor baselineMeters;
  baselinePools = lib.concatLists (lib.mapAttrsToList baselinePoolsFor readers);
  duplicateBaselines = builtins.attrNames (lib.filterAttrs (_: windows: builtins.length windows > 1) (lib.groupBy lib.id baselinePools));
in
  if duplicateBaselines != []
  then throw "delegate-routing.credentialUsage: only one baseline window per pool (${lib.concatStringsSep ", " duplicateBaselines})"
  else {
    inherit readers;
    routes = lib.mapAttrsToList modelReach (lib.groupBy (offer: offer.id) runtimeOffers);
  }
