# OpenCode Go contributes extracted model identities to the catalog and maps selected offers
# back to their native transport metadata for credential defaults and catalog checks.
{lib}: let
  inherit (import ../providers.nix {inherit lib;}) baseUrlType;
  go = import ../opencode-go-models.nix {inherit lib;};
  extracted = go.models;
  # A routed stealth model needs a placeholder named after it because
  # delegate-routing refuses to launch a model with a null maker.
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
      } or namespace;
    source =
      ["cliproxyapi:opencodeGo.models.${id}"]
      ++ lib.optional (placeholderMakers ? ${id}) "packages/delegate-routing/lib/opencode-go.nix: maker undisclosed";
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
        recommended = entry.recommended_api or null;
        native =
          if lib.length natives == 1
          then lib.head natives
          else if id == "gemini-4-argon" && natives == ["generate-content" "interactions"]
          then "generate-content"
          else if natives == ["chat-completions" "messages"]
          then
            if builtins.isString recommended && lib.elem recommended natives
            then recommended
            else throw "cliproxyapi opencode-go: catalog model `${id}` must recommend one of its native APIs ${builtins.toJSON natives}, got ${builtins.toJSON recommended}."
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
  in {
    apis = lib.genAttrs (lib.unique (map (model: model.api) placed)) (api: {
      base-url = baseUrl api;
      models = map (model: model.id) (onApi api);
    });
    codexShellArgCleanup = false;
    # Go refuses a request without a session ID (HTTP 400 MissingSessionID);
    # CPA expands `$CPA-SESSION-ID` in credential headers to its own session
    # identifier (internal/util/header_helpers.go).
    headers.x-opencode-session = "$CPA-SESSION-ID";
    models = null;
    toolAliases = {};
  };
  # Merged identities select vendor metadata; no transport facts leave this owner.
  constructFrom = offers: servedModels: merged:
    opencodeGo (lib.listToAttrs (map (id: let
        spellings = [id] ++ (servedModels.${id} or []);
        exact = lib.filter (name: lib.elem name spellings) (builtins.attrNames offers);
        canonical = lib.filter (name: lib.elem (offers.${name}.canonical_id or null) spellings) (builtins.attrNames offers);
        # Two differently priced offers can share a canonical identity. Prefer
        # the exact id, then an exact served name, then an unambiguous canonical alias.
        candidates =
          if offers ? ${id}
          then [id]
          else if exact != []
          then exact
          else canonical;
      in
        if candidates == []
        then throw "cliproxyapi opencode-go: catalog model `${id}` has unknown served ids ${builtins.toJSON spellings}; no extracted transport metadata."
        else if lib.length candidates != 1
        then throw "cliproxyapi opencode-go: catalog model `${id}` has ambiguous served ids ${builtins.toJSON candidates}; use an exact Go offer id."
        else let
          upstream = lib.head candidates;
        in
          lib.nameValuePair upstream offers.${upstream})
      merged.vendors.opencode-go.models));
in {
  construct = constructFrom extracted;
  # Static definitions are read by modules/catalog.nix and standalone construction.
  inherit catalog servedModels;
  # checks/catalog.nix supplies synthetic catalogs to exercise maker resolution and placement refusals.
  inherit constructFrom identitiesOf opencodeGo;
}
