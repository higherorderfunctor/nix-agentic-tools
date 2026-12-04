# Modules use this library to inherit and validate inference settings, resolve
# proxy endpoints and bound per-model windows. The endpoint's backend selects
# the runtime lowering; compaction policy can apply without an endpoint.
{lib}: let
  inherit (lib) mkOption types;
  redact = import ../../redact {inherit lib;};
  urlPattern = "https?://([A-Za-z0-9.-]+|\\[[0-9A-Fa-f:.]+[]])(:[0-9]+)?";
  urlDescription = "the proxy origin only, `http://<host>:<port>`, with no path";
  selectionOptions = {
    clientKey = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Named client of the selected Instance, required when the Instance declares clients and refused otherwise; its key and routes belong to that Instance.";
    };
    instance = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "main";
      description = "A proxy instance its owner registers, such as an `ai.cliproxyapi.instances` entry, selected with `clientKey` when it declares clients.";
    };
    key = mkOption {
      type = types.nullOr redact.types.redacted;
      default = null;
      description = "Client key for an external `url`, as a redact reference read when the Harness starts.";
    };
    url = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "External CPA origin, selected with `key`: ${urlDescription}.";
    };
  };
  selectorsOf = lib.intersectAttrs selectionOptions;
  isSelected = selection: selection.url != null || selection.instance != null;
  # An external `url` is a CLIProxyAPI configured by hand: with no registry
  # entry to name its backend, it is the one selection this library assigns
  # an owner, and it lowers as `cliproxyapi`.
  externalBackend = "cliproxyapi";
  # Each field's selector of the other form: a runtime selecting it drops the
  # root's copy of the field.
  otherSelectorOf = {
    clientKey = "url";
    instance = "url";
    key = "instance";
    url = "instance";
  };
  # `{entry}` for the enabled instance `name`, or `{problem}` saying why
  # `option` cannot select it.
  lookup = registry: option: name: let
    entry = registry.${name} or null;
  in
    if entry == null
    then {problem = "${option} names `${name}`, which no proxy owner registers; registered instances: ${lib.concatStringsSep ", " (builtins.attrNames registry)}.";}
    else if !entry.enable
    then {problem = "${option} names `ai.${entry.backend}.instances.${name}`, which is disabled.";}
    else {inherit entry;};
  problems = registry: path: selection: let
    name = lib.showOption path;
    has = field: selection.${field} != null;
    found = lookup registry "${name}.instance" selection.instance;
  in
    lib.optional (has "url" && has "instance") "${name}.url and ${name}.instance both select a proxy; set one."
    ++ lib.optional (has "url" && !has "key") "${name}.url needs `key`: without one the Harness may send its own login token to CPA."
    ++ lib.optional (has "key" && !has "url") "${name}.key is set without `url`; Instance selections use `clientKey`."
    ++ lib.optional (has "clientKey" && !has "instance") "${name}.clientKey is set without `instance`."
    ++ lib.optionals (has "url") (lib.optional (builtins.match urlPattern selection.url == null) "${name}.url must be ${urlDescription}; got `${selection.url}`.")
    ++ lib.optionals (has "instance") (lib.toList (found.problem or []))
    ++ lib.optionals (has "instance" && found ? entry) (clientProblems name selection found.entry);
  # Only an instance that declares clients takes, and needs, a `clientKey`.
  clientProblems = name: selection: entry: let
    owner = "ai.${entry.backend}.instances.${selection.instance}";
  in
    if entry.clients == null
    then lib.optional (selection.clientKey != null) "${name}.clientKey is set, but `${owner}` declares no clients."
    else if selection.clientKey == null
    then ["${name}.instance needs `clientKey`."]
    else lib.optional (!(builtins.hasAttr selection.clientKey entry.clients)) "${name}.clientKey names `${selection.clientKey}`, which is not a client of `${owner}`.";
  assertionsFor = registry: path: selection:
    map (message: {
      assertion = false;
      inherit message;
    }) (problems registry path selection);
  resolveCompaction = import ./compaction.nix {inherit lib;};
in {
  inherit assertionsFor;
  # `ai.<runtime>.settings.inference` definitions copying each set root field at default
  # priority, so a runtime value wins field by field. An unset root field adds
  # no definition, so a runtime's own default-priority value meets no
  # conflict. A copy is withdrawn once the runtime selects the other form (an
  # instance under a root `url`, or the reverse), and the root `clientKey`
  # once the runtime selects another instance that declares no clients;
  # switching clears nothing by hand. Each condition sits inside an `mkIf`:
  # the definitions themselves never read the runtime selection they define.
  # A copy reads the runtime's other selector only while the root's is null,
  # so that selector has no copy to read back; `instance` never reads
  # `clientKey`. Compaction defaults are independent of selection: windows copy
  # per ID, the fallback as one value a runtime may null.
  copyDown = registry: root: runtime: let
    declaresNoClients = name: (registry.${name} or {}).clients or {} == null;
  in
    lib.mapAttrs (field: value: let
      other = otherSelectorOf.${field};
      switchedForm = root.${other} == null && runtime.${other} != null;
      clientless = field == "clientKey" && runtime.instance != null && runtime.instance != root.instance && declaresNoClients runtime.instance;
    in
      lib.mkIf (!switchedForm && !clientless) (lib.mkDefault value))
    (lib.filterAttrs (_: value: value != null) (selectorsOf root))
    // lib.optionalAttrs (root.compaction.fallback != null) {
      compaction.fallback = lib.mkDefault root.compaction.fallback;
    }
    // lib.optionalAttrs (root.compaction.models != {}) {
      compaction.models = lib.mapAttrs (_: lib.mkDefault) root.compaction.models;
    };
  # One call binds a runtime's lowering table to both its lowering and its
  # unsupported-backend assertion, so the `{}` fallback and its refusal always
  # read the same table; callers add `assertions` beside `lower`. Nothing
  # selected lowers to nothing.
  forRuntime = runtime: lowerings: {
    assertions = resolved:
      lib.optional (resolved != null && !(lowerings ? ${resolved.backend})) {
        assertion = false;
        message = "ai.${runtime}.settings.inference selects a `${resolved.backend}` proxy instance, which ${runtime} cannot use; it supports ${lib.concatStringsSep ", " (builtins.attrNames lowerings)}.";
      };
    lower = {resolvedInference, ...} @ request:
      if resolvedInference == null
      then {}
      else (lowerings.${resolvedInference.backend} or (_: {})) request;
  };
  registryOption = mkOption {
    type = types.attrsOf (types.submodule {
      options = {
        backend = mkOption {
          type = types.str;
          description = "The owner that registers the instance, `ai.<backend>`; a runtime runs only this backend's lowering.";
        };
        clients = mkOption {
          type = types.nullOr (types.attrsOf (types.attrsOf types.raw));
          default = null;
          description = "Named clients a selection's `clientKey` picks, whose attributes reach the backend's lowering; null for an instance selected by name alone.";
        };
        enable = mkOption {
          type = types.bool;
          default = true;
          description = "Whether the instance runs; selecting a disabled instance fails evaluation.";
        };
        url = mkOption {
          type = types.strMatching urlPattern;
          description = "The instance's origin without a path.";
        };
      };
    });
    default = {};
    internal = true;
    visible = false;
    description = "Proxy instances by name, added by their owners, who claim each name in `ai.claims.inference-instance`.";
  };
  # The instance's `backend` and `url`, plus the selected client's attributes
  # when the instance declares clients; null for a selection `problems`
  # refuses. An external `url` resolves with `externalBackend`.
  resolve = registry: selection: let
    found = lookup registry "" selection.instance;
    endpoint = {inherit (found.entry) backend url;};
    clients = found.entry.clients;
  in
    if !isSelected selection
    then null
    else if selection.instance == null
    then {
      inherit (selection) key url;
      backend = externalBackend;
      credentials = [];
    }
    else if !(found ? entry)
    then null
    else if clients == null
    then
      if selection.clientKey == null
      then endpoint
      else null
    else if selection.clientKey != null && clients ? ${selection.clientKey}
    then clients.${selection.clientKey} // endpoint
    else null;
  inherit resolveCompaction;
  # Module callers use the selected instance's credentials as route evidence.
  # An external endpoint's empty credentials list is not a closed inventory.
  resolveSelectedCompaction = nativeCompactionModels: selection: endpoint:
    resolveCompaction {
      inherit nativeCompactionModels;
      policy = selection.compaction or {};
      routes =
        if (selection.instance or null) == null
        then null
        else endpoint.credentials or null;
    };
  resolvedOption = mkOption {
    default = null;
    description = "Resolved inference endpoint selected by this runtime, or null when no endpoint is selected.";
    type = types.nullOr (types.submodule {
      freeformType = types.attrsOf types.raw;
      options = {
        backend = mkOption {
          type = types.str;
          description = "The selected instance's backend, whose lowering the runtime runs.";
        };
        url = mkOption {
          type = types.strMatching urlPattern;
          description = "Proxy origin without a path.";
        };
      };
    });
  };
  # A runtime selection with the root fields copied in: checked whole when it
  # selects, otherwise only the fields the runtime changed, so an opt-out
  # ignores what it inherits. An unchanged copy is asserted at `ai.settings.inference`.
  runtimeAssertionsFor = registry: path: root: runtime: let
    rootSelection = selectorsOf root;
    selection = selectorsOf runtime;
    own = lib.mapAttrs (field: value:
      if value == rootSelection.${field}
      then null
      else value)
    selection;
  in
    lib.optionals (selection != rootSelection) (assertionsFor registry path (
      if isSelected selection
      then selection
      else own
    ));
  selectionOption = {root ? false}:
    mkOption {
      type = types.submodule {
        options =
          selectionOptions
          // {
            compaction.fallback = mkOption {
              type = types.nullOr (types.submodule {
                options = {
                  minContext = mkOption {
                    type = types.ints.positive;
                    description = "Route total in tokens that every eligible route of a served model must publish for the fallback to apply.";
                  };
                  window = mkOption {
                    type = types.ints.positive;
                    description = "Fallback working window in tokens, bounded by known route limits.";
                  };
                };
              });
              default = null;
              description = "Opt-in window for served models that have no explicit window and are not tuned by the runtime itself. Applies when every eligible route publishes a total of at least `minContext`; null leaves native tuning and explicit windows alone. Independent of endpoint selection.";
            };
            compaction.models = mkOption {
              type = types.attrsOf types.ints.positive;
              default = {};
              description = "Requested working windows in tokens by exact served model ID, bounded by known route limits. Independent of endpoint selection.";
            };
          };
      };
      default = {};
      description =
        if root
        then "Select a proxy instance with `instance` (+ `clientKey` when it declares clients), or external CPA with `url` + `key`. Each set field copies down to `ai.<runtime>.settings.inference` at default priority, so a runtime value wins field by field; a runtime selecting the other form drops the root's fields of that form. Instance routes select named upstream credentials; no runtime publishes keys or rules."
        else "Narrow `ai.settings.inference` field by field for this runtime; see `ai.<runtime>.settings` for inheritance and opt-out behavior.";
    };
}
