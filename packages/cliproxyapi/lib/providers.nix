# The shared library and instance modules use this table to turn named
# credentials into CPA family blocks and per-client routing rules.
{
  lib,
  catalog ? null,
  servedModels ? (import ./vendors {inherit lib;}).servedModels,
}: let
  inherit (lib) mkOption types;
  redact = import ../../../lib/redact {inherit lib;};
  inherit (import ./vendors {inherit lib catalog servedModels;}) opencodeGo vendors;

  # CPA's OpenAICompatibleProviderKey preserves one exact name and one prefix.
  # Provider names are ASCII (../modules/instances.nix), so toLower agrees.
  apis = lib.mapAttrs (_: entry:
    {
      harnessApi = true;
      modelObjects = false;
    }
    // entry) {
    anthropic = {
      family = "claude";
      provider = _: "claude";
    };
    chat = {
      family = "openai-compatibility";
      provider = name: let
        lower = lib.toLower name;
        prefix = "openai-compatible-";
      in
        if lower == "openai-compatibility" || lib.hasPrefix prefix lower
        then lower
        else prefix + lower;
    };
    passthrough = {
      family = "passthrough";
      fields = ["path" "unwrap" "usage-path"];
      harnessApi = false;
      modelObjects = true;
      options = {
        path = mkOption {
          type = redact.types.maybeRedacted types.nonEmptyStr;
          description = "Upstream path, optionally containing redact references.";
        };
        unwrap = mkOption {
          type = types.nullOr types.nonEmptyStr;
          default = null;
          description = "Object-key path of the result object to return.";
        };
        usage-path = mkOption {
          type = types.nullOr types.nonEmptyStr;
          default = null;
          description = "Object-key path of usage in the original response; unset uses usage.";
        };
      };
      provider = name: "passthrough-" + lib.toLower name;
    };
    # The codex executor's cloaking dresses requests as the Codex CLI for
    # ChatGPT's backend; a third-party Responses endpoint wants them as sent.
    responses = {
      family = "codex";
      key.disable-codex-cloaking = true;
      provider = _: "codex";
    };
  };

  # Printable ASCII makes CPA's Unicode TrimSpace a no-op, so the rule and
  # shared-URL check in ../modules/instances.nix compare the same string.
  baseUrlType = types.strMatching "https?://[!-~]+";
  # CPA trims model names before registering them
  # (sdk/cliproxy/service_models.go); printable-ASCII edges make that trim a
  # no-op, so identity checks see the name CPA serves. The interior is free.
  modelType = types.strMatching "[!-~](.*[!-~])?" // {description = "model name whose first and last characters are printable ASCII other than space";};

  # CPA 8.1.11 cloak modes (internal/config/config_types.go:838-844). CPA
  # lowercases and trims the value, then treats any other value as "auto" with
  # cloaking configured (claude_executor_cloaking.go:2729-2754), so a typo would
  # turn cloaking on. Shared with the settings refinement in ./default.nix.
  cloakModeType = types.enum ["always" "auto" "never" "uncloak"];

  passthroughModelType = types.submodule {
    options = {
      alias = mkOption {
        type = types.nullOr modelType;
        default = null;
        description = "Client-facing model alias.";
      };
      name = mkOption {
        type = modelType;
        description = "Upstream model name.";
      };
    };
  };

  apiKeyType = types.submodule {
    options = {
      apis = mkOption {
        type = types.submodule {
          options = lib.mapAttrs (api: entry:
            mkOption {
              type = types.nullOr (types.submodule {
                options =
                  {
                    base-url = mkOption {
                      type = baseUrlType;
                      description = "The upstream base URL for this API.";
                    };
                    models = mkOption ({
                        type =
                          if entry.modelObjects
                          then types.nonEmptyListOf passthroughModelType
                          else types.nullOr (types.nonEmptyListOf modelType);
                        description = "Models served on this API. Passthrough requires name/alias objects here; other APIs can use the credential's models.";
                      }
                      // lib.optionalAttrs (!entry.modelObjects) {
                        default = null;
                      });
                  }
                  // lib.optionalAttrs (!entry.modelObjects) {
                    modelContextLengths = mkOption {
                      type = types.attrsOf types.ints.positive;
                      default = {};
                      description = "Explicit total context limits in tokens for exact upstream model names. Overrides vendor limits per model. Names must appear in the effective models list before maker exclusions.";
                    };
                  }
                  // (entry.options or {});
              });
              default = null;
              description = "Serve ${api} through `api-keys.${entry.family}`.";
            })
          apis;
        };
        default = {};
        description = "The APIs this upstream credential serves, each with its base URL.";
      };
      cloakMode = mkOption {
        type = types.nullOr cloakModeType;
        default = null;
        example = "uncloak";
        description = "CPA cloak mode for this key on the Anthropic API (`api-keys.claude[].keys[].cloak.mode`). `uncloak` (or `never`) strips the Claude Code User-Agent, the claude-code beta, and exact Claude Code identity and billing system blocks, so Anthropic does not bill the request as Claude Code. `auto` and `always` make CPA dress other clients as Claude Code. Unset renders nothing. Other APIs fail evaluation.";
      };
      codexShellArgCleanup = mkOption {
        type = types.bool;
        default = false;
        description = "Remove redundant approval fields from exec_command and shell_command function calls returned through the chat API. Explicit escalation requests keep their justification.";
      };
      key = mkOption {
        type = redact.types.redacted;
        description = "The upstream key, as a redact reference.";
      };
      models = mkOption {
        type = types.nullOr (types.nonEmptyListOf modelType);
        default = null;
        example = ["glm-5.3"];
        description = "Models served on chat, Anthropic or Responses when that API sets no models of its own. Passthrough requires its own model objects.";
      };
      priority = mkOption {
        type = types.nullOr types.int;
        default = null;
        description = "CPA credential priority on every served API. Higher values win among available credentials, subject to CPA transport preference and session affinity; unset uses CPA's default of 0. Negative values permit fallback behind default-priority OAuth logins.";
      };
      toolAliases = mkOption {
        type = types.attrsOf types.str;
        default = {};
        description = "Client-to-upstream tool names on the Anthropic API. Names must contain 1-64 letters, digits, underscores or hyphens; upstream names must be unique and may not name another alias source. An empty map disables aliases.";
      };
    };
  };

  served = provider: lib.filterAttrs (_: value: value != null) provider.apis;
  # The models one served API offers; null when neither level declares any,
  # which ../modules/instances.nix refuses.
  modelsOf = provider: api:
    if apis.${api}.modelObjects
    then provider.apis.${api}.models
    else lib.defaultTo provider.models provider.apis.${api}.models;

  # Check explicit keys against the effective API list before maker exclusions.
  refuseUnlistedContextLengths = name: provider:
    if provider == null
    then null
    else let
      problems = lib.concatMap (api: let
        lengths = provider.apis.${api}.modelContextLengths or {};
        unknown = lib.subtractLists (lib.defaultTo [] (modelsOf provider api)) (builtins.attrNames lengths);
      in
        lib.optional (lengths != {} && unknown != []) "credentials.${name}.apiKey.apis.${api}.modelContextLengths names unlisted models: ${lib.concatStringsSep ", " unknown}") (builtins.attrNames (served provider));
    in
      if problems == []
      then provider
      else throw (lib.head problems);

  # Exact canonical ids win; scoped aliases never borrow another vendor's spelling.
  canonical = vendor: spelling: let
    mappings =
      if vendor == null
      then builtins.attrValues servedModels
      else [(servedModels.${vendor} or {})];
    matches = lib.sort builtins.lessThan (lib.unique (lib.concatMap (mapping:
      builtins.attrNames (lib.filterAttrs (_: spellings: lib.elem spelling spellings) mapping))
    mappings));
  in
    if catalog.models ? ${spelling}
    then {
      id = spelling;
      errors = [];
    }
    # An undeclared finite spelling still has an identity, but no inferred maker.
    else if matches == []
    then {
      id = spelling;
      errors = [];
    }
    else if lib.length matches == 1
    then {
      id = lib.head matches;
      errors = [];
    }
    # Never choose the first ambiguous alias, including for unscoped custom vendors.
    else {
      id = spelling;
      errors = ["ambiguous model alias `${spelling}`: ${lib.concatStringsSep ", " matches}; use a canonical catalog id."];
    };
  # Normalize each credential once so rendering, grants and overlap checks share filtered offers.
  normalizeCredential = name: credential: let
    # Name the credential and exclusion option in each refusal.
    path = "ai.cliproxyapi credential `${name}`.excludeMakers";
    # Reject maker names absent from the merged catalog.
    unknown = lib.subtractLists (lib.unique (map (model: model.maker or null) (builtins.attrValues catalog.models))) credential.excludeMakers;
    # Keep offers unless their resolved maker is excluded.
    keep = model: let
      # Resolve strings and passthrough model objects in the credential vendor scope.
      resolved = canonical credential.vendor (
        if builtins.isAttrs model
        then model.name
        else model
      );
      # Unknown identities have no inferred maker and remain available.
      maker = catalog.models.${resolved.id}.maker or null;
    in
      if resolved.errors != []
      then throw "${path}: ${lib.concatStringsSep "; " resolved.errors}"
      else !(lib.elem maker credential.excludeMakers);
    # Remove excluded offers and drop APIs left with no models.
    filtered = lib.mapAttrs (api: value:
      if value == null
      then null
      else let
        # Use the API model list or its credential-level default.
        models = modelsOf credential.apiKey api;
        # Preserve null so the missing-model assertion can report it.
        remaining =
          if models == null
          then null
          else lib.filter keep models;
      in
        if remaining == []
        then null
        else value // {models = remaining;})
    credential.apiKey.apis;
  in
    if credential.excludeMakers == []
    then credential
    else if credential.oauth != null
    then throw "${path}: OAuth credentials cannot exclude makers; remove excludeMakers."
    else if unknown != []
    then throw "${path}: unknown catalog makers ${lib.concatStringsSep ", " unknown}."
    # Neither-kind credentials with valid exclusions must reach the exactly-one assertion.
    else if credential.apiKey == null
    then credential
    else credential // {apiKey = credential.apiKey // {apis = filtered;};};

  vendorOf = credential:
    if credential.vendor == null
    then {}
    else vendors.${credential.vendor};
  contextLengthsFor = vendorApis: api: value:
    (vendorApis.${api}.modelContextLengths or {}) // (value.modelContextLengths or {});

  # Project known bounds for one granted API's filtered offers, before CPA
  # shares advertisements across credentials. Input evidence requires the measured origin.
  routeLimits = credential: api: models: let
    vendor = vendorOf credential;
    value = credential.apiKey.apis.${api};
    contexts = contextLengthsFor (vendor.apis or {}) api value;
    inputs =
      if value.base-url == (vendor.apis.${api}.base-url or null)
      then vendor.modelInputLengths.${api} or {}
      else {};
  in
    lib.listToAttrs (lib.concatMap (model:
      lib.optional (contexts ? ${model} || inputs ? ${model}) (lib.nameValuePair model (
        lib.optionalAttrs (contexts ? ${model}) {context = contexts.${model};}
        // lib.optionalAttrs (inputs ? ${model}) {input = inputs.${model};}
      )))
    models);

  # One upstream credential's blocks: { <family> = [block]; }. `headers` are
  # its vendor's, already references; CPA applies a group's headers to each
  # of its keys (internal/config/config_v8.go, sharedKeyFields). `vendorApis`
  # supplies per-API defaults; the credential's `modelContextLengths` wins per model.
  blocks = headers: vendorApis: name: provider:
    lib.mapAttrs' (api: value: let
      contextLengths = contextLengthsFor vendorApis api value;
    in
      lib.nameValuePair apis.${api}.family [
        ({
            inherit name;
            inherit (value) base-url;
            keys = [
              ({api-key = provider.key;}
                // (apis.${api}.key or {})
                // lib.optionalAttrs (api == "anthropic" && (provider.cloakMode or null) != null) {cloak.mode = provider.cloakMode;})
            ];
            models = map (model:
              if apis.${api}.modelObjects
              then lib.filterAttrs (_: value: value != null) model
              else
                {name = model;}
                // lib.optionalAttrs (contextLengths ? ${model}) {
                  max-context-length = contextLengths.${model};
                }) (lib.defaultTo [] (modelsOf provider api));
          }
          // lib.filterAttrs (_: field: field != null) (lib.getAttrs (apis.${api}.fields or []) value)
          // lib.optionalAttrs (headers != {}) {inherit headers;}
          // lib.optionalAttrs (provider.priority != null) {inherit (provider) priority;}
          // lib.optionalAttrs (api == "anthropic" && provider.toolAliases != {}) {tool-aliases = provider.toolAliases;}
          // lib.optionalAttrs (api == "chat" && provider.codexShellArgCleanup) {codex-shell-arg-cleanup = true;})
      ])
    (served provider);

  # CPA keeps the last capacity registered for a model id across API families.
  # Give lowered rows the same lowest known limit so registration order cannot change it.
  shareContextLengths = lowered: let
    families = lib.catAttrs "family" (lib.filter (api: !api.modelObjects) (builtins.attrValues apis));
    allBlocks = lib.concatMap (family: lowered.${family} or []) families;
    modelLimits = lib.concatMap (block:
      lib.concatMap (model: lib.optional (model ? max-context-length) {${model.name} = model.max-context-length;}) block.models)
    allBlocks;
    limits = lib.zipAttrsWith (_: values: lib.foldl' lib.min (lib.head values) (lib.tail values)) modelLimits;
    withSharedLimit = model:
      model
      // lib.optionalAttrs (limits ? ${model.name}) {
        max-context-length = limits.${model.name};
      };
  in
    lib.mapAttrs (family: blocks:
      if lib.elem family families
      then map (block: block // {models = map withSharedLimit block.models;}) blocks
      else blocks)
    lowered;

  # The rule that reaches upstream credential `name`'s block for `api`, and only it.
  rule = name: provider: api: {
    base-urls = [provider.apis.${api}.base-url];
    kind = "apikey";
    provider = apis.${api}.provider name;
  };
  credentialType = types.submodule ({
    config,
    name,
    ...
  }: {
    options = {
      apiKey = mkOption {
        type = types.nullOr apiKeyType;
        apply = refuseUnlistedContextLengths name;
        default = null;
        description = "An API-key upstream credential declared in Nix, with its models and APIs.";
      };
      excludeMakers = mkOption {
        type = types.listOf types.nonEmptyStr;
        default = [];
        description = "Remove models whose catalog maker is listed from every API of this credential. Unknown makers and nonempty OAuth exclusions are refused; models without a catalog maker remain available.";
      };
      exclusive = mkOption {
        type = types.bool;
        default = false;
        description = "Refuse overlapping conversational model offers from distinct credentials routed by the same client key. Passthrough is excluded.";
      };
      oauth = mkOption {
        type = types.nullOr (types.submodule {
          # OAuth priority belongs to CPA login-file metadata; declaring
          # oauth.priority here would accept a value no config field can apply.
          options = {
            account = mkOption {
              type = redact.types.redacted;
              description = "Exact account email as a redact reference. CPA matches OAuth logins by their trimmed account email.";
            };
            vendor = mkOption {
              type = types.strMatching "[a-z][a-z0-9-]*";
              description = "Vendor's CPA provider field, such as `claude` (Anthropic) or `codex` (OpenAI).";
            };
          };
        });
        default = null;
        description = "An OAuth upstream credential held in CPA's auth directory. Declare exactly one of oauth or apiKey.";
      };
      vendor = mkOption {
        type = types.nullOr (types.enum (builtins.attrNames vendors));
        default = null;
        # Built-in transport constructors need finite offers; reject maker-wide
        # input here before either constructor maps over a null model list.
        apply = vendor:
          if vendor != null && catalog != null && catalog.vendors.${vendor}.models == null
          then throw "ai.cliproxyapi credential vendor `${vendor}` requires a finite ai.catalog.vendors.${vendor}.models list for transport defaults; set maker = null and declare models, or omit vendor and configure apiKey explicitly."
          else vendor;
        description = "Built-in vendor defaults for this API-key upstream credential. zhipuai uses Z.ai's standard API; a Coding Plan may require overriding the chat base URL. opencode-go places each OpenCode Go catalog model on its native API, and sends CPA's session ID as x-opencode-session. Every API and model default can be overridden; supply apiKey.key as a redact reference.";
      };
    };
    config = lib.mkIf (config.vendor != null) {
      apiKey = {
        # Keep measured defaults out of the explicit option and its name validation.
        apis = lib.mapAttrs (_: value: lib.mkDefault (removeAttrs value ["modelContextLengths"])) vendors.${config.vendor}.apis;
        codexShellArgCleanup = lib.mkDefault vendors.${config.vendor}.codexShellArgCleanup;
        models = lib.mkDefault vendors.${config.vendor}.models;
        toolAliases = lib.mkDefault vendors.${config.vendor}.toolAliases;
      };
    };
  });
  # A raw upstream model id as a picker row names it: non-empty, with no
  # whitespace for a harness to trim into a different id.
  pickerModelIdType = types.strMatching "[^[:space:]]+" // {description = "a model id without whitespace";};
  clientKeyType = types.submodule {
    options = {
      key = mkOption {
        type = redact.types.redacted;
        description = "Client key the Harness presents to CPA, as a redact reference.";
      };
      routes = mkOption {
        type = types.nonEmptyListOf (types.submodule {
          options = {
            api = mkOption {
              type = types.nullOr (types.enum (builtins.attrNames apis));
              default = null;
              description = "API of the API-key upstream credential. Omit only for OAuth or an API-key credential serving one API. CPA translates Harness protocols; this can select chat for Codex CLI.";
            };
            credential = mkOption {
              type = types.str;
              description = "Name in this Instance's credentials. Routes preserve this list's order without promising CPA fallback order.";
            };
            pickerModels = mkOption {
              type = types.listOf pickerModelIdType;
              default = [];
              description = "Raw upstream model ids to show in Claude Code's `/model` picker for this OAuth route. The first route listing an id supplies its description. CPA selects an eligible credential from the client's grants. API-key routes get their rows from their declared models. A nonempty pickerModels on an API-key route fails evaluation.";
            };
          };
        });
        description = "Ordered names of the only upstream credentials this client key may reach.";
      };
    };
  };
  apiKeys = instance: lib.mapAttrs (_: credential: credential.apiKey) (lib.filterAttrs (_: credential: credential.apiKey != null) instance.credentials);
  route = instance: path: choice: let
    credential = instance.credentials.${choice.credential} or null;
    available =
      if credential == null || credential.apiKey == null
      then []
      else builtins.attrNames (served credential.apiKey);
    api =
      if choice.api != null
      then choice.api
      else if lib.length available == 1
      then lib.head available
      else null;
  in
    if credential == null
    then {problem = "${path} names unknown upstream credential `${choice.credential}`.";}
    else if credential.oauth != null
    then
      if choice.api != null
      then {problem = "${path}: OAuth credential `${choice.credential}` does not select an API; remove api.";}
      else {
        rule = {
          provider = credential.oauth.vendor;
          kind = "oauth";
          accounts = [credential.oauth.account];
        };
      }
    else if choice.pickerModels != []
    then {problem = "${path}: API-key credential `${choice.credential}` takes its picker rows from its declared models; remove pickerModels.";}
    else if api == null
    then {problem = "${path}: API-key credential `${choice.credential}` needs api because it does not serve exactly one API.";}
    else if !(lib.elem api available)
    then {problem = "${path}: upstream credential `${choice.credential}` does not serve API `${api}`.";}
    else let
      models = lib.defaultTo [] (modelsOf credential.apiKey api);
    in {
      inherit api models;
      modelLimits = lib.optionalAttrs apis.${api}.harnessApi (routeLimits credential api models);
      rule = rule choice.credential credential.apiKey api;
    };
  # CPA marks every upstream header secret (extract/annotations.json), so a
  # vendor header's literal value reaches the config through a command
  # reference that prints it at each start. The value is a literal, so a
  # `$` in it is not an expansion (SC2016).
  literalHeader = pkgs: value:
    redact.command (lib.getExe (import ../../../lib/strict-shell-application.nix pkgs {
      name = "cliproxyapi-header";
      text = ''
        # shellcheck disable=SC2016
        printf '%s' ${lib.escapeShellArg value}
      '';
    }));
in {
  inherit apiKeys apis baseUrlType canonical clientKeyType cloakModeType credentialType literalHeader modelsOf normalizeCredential opencodeGo route rule served vendors;
  lower = pkgs: credentials: let
    lowered = lib.zipAttrsWith (_: lib.concatLists) (lib.mapAttrsToList (name: credential: let
      vendor = vendorOf credential;
    in
      blocks (lib.mapAttrs (_: literalHeader pkgs) (vendor.headers or {})) (vendor.apis or {}) name credential.apiKey)
    (lib.filterAttrs (_: credential: credential.apiKey != null) credentials));
  in
    shareContextLengths lowered;
}
