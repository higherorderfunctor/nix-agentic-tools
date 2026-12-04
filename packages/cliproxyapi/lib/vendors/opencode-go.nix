# OpenCode Go contributes extracted model identities to the catalog and maps selected offers
# back to their native transport metadata for credential defaults and catalog checks.
{lib}: let
  inherit (import ../providers.nix {inherit lib;}) baseUrlType;
  go = import ../opencode-go-models.nix {inherit lib;};
  extracted = go.models;
  # Models with a delegate-routing preset but no canonical_id fall back to a maker here.
  # A concrete launch refuses a null maker (validateId in
  # delegate-routing/lib/select-families.nix), so without one, selecting the
  # opencode-go vendor through CPA would fail evaluation. A stealth model gets
  # a placeholder named after it; a disclosed maker is named as upstream does.
  # A canonical_id namespace, once upstream carries one, replaces a disclosed maker.
  disclosedMakers.step-5 = "stepfun";
  placeholderMakers = {
    iceman-contributor-free = "iceman";
  };
  # Map Go models to catalog identities. canonical_id names the maker;
  # owned_by names the serving vendor instead, so a model with neither
  # canonical_id nor an override gets a null maker. Called for the extracted
  # models and by checks/catalog.nix.
  identitiesOf = lib.mapAttrs (id: model: let
    canonical = model.canonical_id or null;
    namespace =
      if canonical == null
      then null
      else lib.head (lib.splitString "/" canonical);
  in {
    # A placeholder always wins: the upstream identity is undisclosed.
    maker =
      placeholderMakers.${
        id
      } or (
        if namespace != null
        then namespace
        else disclosedMakers.${id} or null
      );
    source =
      ["cliproxyapi:opencodeGo.models.${id}"]
      ++ lib.optional (placeholderMakers ? ${id}) "packages/delegate-routing/lib/opencode-go.nix: maker undisclosed"
      ++ lib.optional (namespace == null && disclosedMakers ? ${id}) "cliproxyapi:opencodeGo.models.${id}.description names the maker";
  });
  # External spellings belong to this owner, never the shared identity catalog.
  servedModels = lib.mapAttrs (id: model: [id] ++ lib.optional (model ? canonical_id) model.canonical_id) extracted;
  # Full extracted offers supply defaults; consumers choose their own model subsets.
  catalog = {
    models = identitiesOf extracted;
    vendors.opencode-go.models = builtins.attrNames extracted;
  };
  # Credentials and catalog checks use the measured models to build one CPA route per offer.
  opencodeGo = models: let
    # Gemini's generate-content has no API here; OpenCode serves every Go
    # text model on chat completions too, so it goes on chat.
    apiOf = {
      chat-completions = "chat";
      generate-content = "chat";
      messages = "anthropic";
      responses = "responses";
    };
    # Each catalog offer supplies one route for the credential. Even protocols the route
    # does not use must advertise a valid URL.
    placed =
      lib.mapAttrsToList (id: entry: let
        natives = builtins.attrNames entry.api;
        native =
          if lib.length natives == 1
          then lib.head natives
          else if id == "gemini-4-argon" && natives == ["generate-content" "interactions"]
          then "generate-content"
          else throw "cliproxyapi opencode-go: catalog model `${id}` has unsupported native APIs ${builtins.toJSON natives}.";
        invalidUrlApi = lib.findFirst (api: !(baseUrlType.check (entry.api.${api}.base_url or null))) null natives;
      in
        if !(apiOf ? ${native})
        then throw "cliproxyapi opencode-go: catalog model `${id}` has unknown native API `${native}`."
        else if invalidUrlApi != null
        then throw "cliproxyapi opencode-go: catalog model `${id}` requires a valid base_url for native API `${invalidUrlApi}`."
        else {
          inherit id native;
          api = apiOf.${native};
          contextLength = entry.limit.context or null;
          inputLength = entry.limit.input or null;
          inherit (entry.api.${native}) base_url;
        })
      # Manual transport-only catalogs predate the type field and describe chat models.
      (go.selectChat (lib.mapAttrs (_: model: {type = "chat";} // model) models));
    onApi = api: lib.filter (model: model.api == api) placed;
    # The base URL comes from the API's own native models; the exception's
    # URL is another protocol's. CPA's claude executor appends
    # /v1/messages, the codex executor /responses, openai-compatibility
    # /chat/completions.
    baseUrl = api: let
      urls = lib.unique (map (model: model.base_url) (lib.filter (model: model.native != "generate-content") (onApi api)));
      url = lib.head urls;
    in
      if lib.length urls != 1
      then throw "cliproxyapi opencode-go: API `${api}` has base URLs ${builtins.toJSON urls} in the catalog; expected exactly one."
      else if api != "anthropic"
      then url
      else if lib.hasSuffix "/v1" url
      then lib.removeSuffix "/v1" url
      else throw "cliproxyapi opencode-go: messages base URL `${url}` does not end in /v1, which CPA's claude executor appends.";
    apiNames = lib.unique (map (model: model.api) placed);
    knownLengths = field: offers:
      lib.listToAttrs (lib.concatMap (model:
        lib.optional (model.${field} != null) (lib.nameValuePair model.id model.${field}))
      offers);
  in {
    apis = lib.genAttrs apiNames (api: let
      offers = onApi api;
      # A missing total limit is unknown, even when the offer states an input limit.
      modelContextLengths = knownLengths "contextLength" offers;
    in
      {
        base-url = baseUrl api;
        models = map (model: model.id) offers;
      }
      // lib.optionalAttrs (modelContextLengths != {}) {inherit modelContextLengths;});
    codexShellArgCleanup = false;
    # Go refuses a request without a session ID (HTTP 400 MissingSessionID);
    # CPA expands `$CPA-SESSION-ID` in credential headers to its own session
    # identifier (internal/util/header_helpers.go).
    headers.x-opencode-session = "$CPA-SESSION-ID";
    # Only the selected-client projection reads input evidence, not CPA's API options.
    modelInputLengths = lib.genAttrs apiNames (api: knownLengths "inputLength" (onApi api));
    models = null;
    toolAliases = {};
  };
in {
  # Merged identities select vendor metadata; no transport facts leave this owner.
  construct = servedModels: merged:
    opencodeGo (lib.listToAttrs (map (id: let
      spellings = [id] ++ (servedModels.${id} or []);
      upstream = lib.findFirst (name: lib.elem name spellings || lib.elem (extracted.${name}.canonical_id or null) spellings) null (builtins.attrNames extracted);
    in
      if upstream == null
      then throw "cliproxyapi opencode-go: catalog model `${id}` has unknown served ids ${builtins.toJSON spellings}; no extracted transport metadata."
      else lib.nameValuePair upstream extracted.${upstream})
    merged.vendors.opencode-go.models));
  # Static definitions are read by modules/catalog.nix and standalone construction.
  inherit catalog servedModels;
  # checks/catalog.nix supplies synthetic catalogs to exercise maker resolution and placement refusals.
  inherit identitiesOf opencodeGo;
}
