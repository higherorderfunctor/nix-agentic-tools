# Kiro-specific factory-of-factory.
#
# Returns a backend-agnostic runtime record describing the Kiro AI app;
# `lib.ai.app.hmTransform` and `lib.ai.app.devenvTransform` project it into
# the Home Manager and devenv modules. One delivery description serves both
# backends: read-only copies of settings/cli.json and settings/mcp.json,
# steering, skills, agents and hooks under `<configDir>`,
# with environment variables baked into the launcher on both backends.
{
  lib,
  pkgs,
  ...
}: let
  # docs/plans/kiro-v3-research-raw/phase2/f14-frontmatter.md: timeout is milliseconds, capped at 600000.
  supportsStdioTimeout = server:
    (server.url or null)
    != null
    || (server.timeout or null) == null
    || server.timeout <= 600000;
  renderTimeoutServer = name: server:
    lib.ai.renderServer pkgs name (
      if supportsStdioTimeout server
      then server
      else removeAttrs server ["timeout"]
    );
  packaging = import ./packaging.nix;
  # Launcher/chat wrapper: idempotent flag injection plus the HM env bake.
  # Lifted out of this file so it has a seam a check can drive directly.
  # See packages/kiro-cli/lib/wrapPackage.nix.
  kiroWrapper = import ./wrapPackage.nix {inherit lib pkgs;};
  inherit (kiroWrapper) wrapperReasons;
  usageTracking = import ./usageTracking.nix {inherit lib pkgs;};
  cliOptions = import ./cliOptions.nix {inherit lib;};
  wrapKiroPackage = kiroWrapper.wrapPackage;
  # The consumer's `ai.kiro.cli.{acp,chat}` values, as the launcher reads them.
  launchOptionsOf = cfg: {inherit (cfg.cli) acp chat;};

  agent = import ../../../lib/ai/agent.nix {inherit lib;};
  frontmatter = import ../../../lib/frontmatter.nix {inherit lib;};

  # Shared AI helpers (filterNulls, flattenDotKeysUntil, …). Hoisted to
  # the top-level `let` so option TYPES and renderers can reach it too — both
  # backend blocks previously imported it separately.
  aiCommon = import ../../../lib/ai/ai-common.nix {inherit lib;};
  aiTypes = import ../../../lib/ai/types.nix {inherit lib;};
  openKeys = import ../../../lib/open-keys {inherit lib;};
  proxyLib = import ../../../lib/ai/proxy.nix {inherit lib;};

  inherit (aiTypes) enabledTextOrNull;

  # Eval-pure read of committed binary facts (no IFD); see ./kiroAggregate.nix.
  extracted = import ../../../lib/extracted/facts.nix {inherit lib;};
  kiroFact = extracted.get (import ./kiroAggregate.nix {inherit lib;}).aggregate;
  modelSuggestions = extracted.get (extracted.load {dir = ../../kiro-model-catalog/extracted;}).aggregate "models";

  rolloutCoverage = import ../extract/rollout-coverage.nix;
  rolloutFeatures = kiroFact "rolloutFeatures";
  rolloutPatchabilityAssertions = import ./rolloutPatchabilityAssertions.nix;
  enabledRolloutFeatures = cfg:
    lib.filter (name: cfg.cli.features.${name}.enable) rolloutFeatures;
  effectiveRolloutFeatures = cfg:
    lib.filter (name: rolloutCoverage.needsPatch (kiroFact "rolloutStates.${name}"))
    (enabledRolloutFeatures cfg);

  inherit (import ./friendly-features.nix) featureSettingImplications friendlyRolloutFeatures;
  rolloutFriendlyOptions = lib.mapAttrs' (name: feature: lib.nameValuePair feature name) friendlyRolloutFeatures;
  needsGlobalNotice = setting: !(builtins.elem "chat.${setting}" workspaceOverridableSettings);

  # A hook action: `command` (subprocess) or `agent` (inline prompt appended to
  # the model context). `command` is S1 store-backed; extra fields round-trip via
  # the freeform JSON tail.
  kiroAction = lib.types.submodule {
    freeformType = (pkgs.formats.json {}).type;
    options = {
      type = lib.mkOption {
        type = lib.types.enum ["command" "agent"];
        default = "command";
        description = "`command` runs a subprocess; `agent` appends `prompt` to the model context (no subprocess, ignores timeout).";
      };
      # Typed hook wiring (northbound), shared with Claude and Codex. S1: a
      # package coerces to its executable store path, so supporting files ride
      # the closure at absolute, cwd-independent paths (Kiro runs hooks with
      # cwd = project root): meta.mainProgram → getExe, a `pname` →
      # bin/<pname>, a bare-file derivation → its outPath; a string passes.
      command = lib.mkOption {
        type = lib.types.nullOr lib.ai.hooks.commandType;
        default = null;
        description = "For type=command: a package (coerced to its getExe path — companion files ride the store closure) or a string.";
      };
      prompt = lib.mkOption {
        type = aiTypes.optionalTextSource {
          description = "the prompt appended to the current model context";
          enableDefault = false;
        };
        default = {};
        description = "For type=agent: the prompt appended to the current model context.";
      };
    };
  };

  # The engine accepts a canonical trigger or any alias of one.
  kiroHookTriggerNames = kiroFact "hookTriggers" ++ builtins.attrNames (kiroFact "hookTriggerAliases");

  # A single v3 hook record (keyed by hook name in `ai.kiro.hooks`). Un-modeled
  # fields round-trip via the freeform JSON tail.
  kiroHookRecord = lib.types.submodule {
    freeformType = (pkgs.formats.json {}).type;
    options = {
      trigger = lib.mkOption {
        type = lib.types.either (lib.types.enum kiroHookTriggerNames) lib.types.str;
        description = "Lifecycle trigger — soft enum of the engine's canonical triggers and their aliases (an alias resolves to its canonical trigger in the engine), from the drift-checked sidecar; any string accepted for forward-compat.";
      };
      matcher = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Tool-name matcher (Pre/PostToolUse); null for triggers that take none.";
      };
      action = lib.mkOption {
        type = kiroAction;
        default = {};
        description = "What the hook does when it fires.";
      };
      timeout = lib.mkOption {
        type = lib.types.nullOr lib.types.int;
        default = null;
        description = "Timeout in seconds (Kiro default 60; 0 disables). Agent actions have no subprocess timeout and warn when this is set.";
      };
      enabled = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
        description = "Whether the hook is enabled (Kiro default true).";
      };
      description = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Human-readable description.";
      };
      # Co-location key (Nix-side only; stripped before emission — NOT a Kiro
      # hook field). Records sharing a `file` are written together into one
      # `<configDir>/hooks/<file>.json` `{version,hooks:[…]}` envelope — the
      # typed path to N-hooks-in-one-file that the raw `hooksJson` escape hatch
      # gives (e.g. autoMemory's four hooks in kiro-memory.json). null → the
      # record's own attr name (one file per record; the back-compat default).
      file = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          Co-location key: records sharing a `file` are written into one
          `<configDir>/hooks/<file>.json` envelope (multiple hooks per file).
          Defaults to the record's attribute name (one file per record). A
          Nix-side grouping key only — stripped from the emitted JSON.
        '';
      };
    };
  };

  # Kiro's runtime capability set (`VALID_CAPABILITIES`). Kept a SOFT enum —
  # `either (enum …) str` — because Kiro validates capabilities against a
  # runtime table and SKIPS an unknown one with a warning rather than
  # rejecting the file, so a closed Nix enum would be stricter than the
  # binary. `power` and `sandbox_network` were absent from the hand-written
  # list this replaced. Note `all` expands to the ten builtins plus `mcp` and
  # does NOT cover `sandbox_network`.
  kiroCapabilities = [
    "all"
    "builtin"
    "context"
    "diagnostics"
    "filesystem"
    "fs_read"
    "fs_write"
    "mcp"
    "power"
    "sandbox_network"
    "shell"
    "skill"
    "subagent"
    "web_fetch"
    "web_search"
  ];

  # One capability rule. Shared by `ai.kiro.permissions` (which renders
  # `settings/permissions.yaml`) and by a typed agent's own `permissions.rules`
  # — same wire shape in both places, so it is defined once.
  kiroPermissionRule = lib.types.submodule {
    options = {
      capability = lib.mkOption {
        type = lib.types.either (lib.types.enum kiroCapabilities) lib.types.str;
        description = "Capability category (soft enum; any string accepted — Kiro skips unknown ones with a warning).";
      };
      effect = lib.mkOption {
        type = lib.types.enum ["allow" "ask" "deny"];
        description = "deny | ask | allow (resolved by restrictiveness: deny > ask > allow).";
      };
      match = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [];
        description = "Glob patterns (mcp: server/tool; `*` only, no `**`/`?`).";
      };
      exclude = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [];
        description = "Glob patterns exempting resources from this rule.";
      };
    };
  };

  # A knowledge-base resource entry. `resources` elements are either a bare
  # URI string (`file://…` / `skill://…`) or one of these.
  kiroKnowledgeBaseResource = lib.types.submodule {
    options = {
      type = lib.mkOption {
        type = lib.types.enum ["knowledgeBase"];
        default = "knowledgeBase";
        description = "Discriminator; the only accepted value.";
      };
      source = lib.mkOption {
        type = lib.types.str;
        description = "Must be a `file://` URI with a non-empty path.";
      };
      name = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Display name.";
      };
      description = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Human-readable description.";
      };
      indexType = lib.mkOption {
        type = lib.types.nullOr (lib.types.enum ["best" "fast"]);
        default = null;
        description = "Index strategy (a real closed enum in Kiro's schema).";
      };
      include = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [];
        description = "Glob patterns to include.";
      };
      exclude = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [];
        description = "Glob patterns to exclude.";
      };
      autoUpdate = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
        description = "true → re-index on agent load; false/null → never.";
      };
    };
  };

  # Agent-scoped permission block (`permissions` in an agent file).
  kiroAgentPermissions = lib.types.submodule {
    options = {
      rules = lib.mkOption {
        type = lib.types.listOf kiroPermissionRule;
        default = [];
        description = "Capability rules scoping down what this agent may do.";
      };
      policies = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [];
        description = ''
          Named preset policy ids expanded inline into scoped rules. Kiro ships
          `allow-all`, `dev-shell`, `edit-workspace`, `read-all`,
          `read-only-shell`, `read-workspace`; an unknown id is skipped with a
          warning, so this stays a plain string list rather than a closed enum.
        '';
      };
    };
  };

  # A typed v3 agent record. Field set mirrors `JsonAgentFileSchema` as read
  # out of the ACP bundle (`acp-server.js`, 2.16.0). Un-modeled fields —
  # notably `mcpServers` and inline `hooks` — round-trip through the freeform
  # JSON tail; they are deliberately NOT modeled here because both already
  # have their own typed pools in this module whose composition with an
  # agent-scoped copy is a design question, not a mechanical mapping.
  #
  # Only `dispatchKind` and the nested `effect`/`indexType` are real closed
  # enums in Kiro's schema, so only those are `types.enum` here. Kiro's other
  # enum-looking fields are runtime tables that skip-with-warning, and the
  # schema itself lives in package-bound KAS. Only hook triggers currently
  # have a drift-checked extractor; unmeasured runtime enums stay `str`.
  #
  # v3 agent schema (`<configDir>/agents/<name>.{json,md}`; global
  # ~/.kiro or project .kiro): { name, description, model, prompt,
  # tools:[tag|"*"], mcpServers:{<name>:{command,args,env,timeout}},
  # resources:["file://..."|"skill://..."],
  # permissions:{rules:[{capability,effect,match,exclude}],policies:[…]},
  # welcomeMessage }.
  # Tool tags: read write shell web subagent knowledge todo_list @mcp
  # @builtin *. `.md` = YAML frontmatter + system-prompt body.
  # Default agent: `kiro-cli agent set-default <name>`.
  #
  # ALWAYS EMIT `name` — two parsers disagree about it, and the strict
  # one fails closed (measured on 2.16.0):
  #   * Rust CLI (2.16.0 kiro-cli-chat) parses agents as JSON ONLY and REQUIRES
  #     `name`. A `.json` file without it is rejected outright with
  #     "missing field name" on EVERY `kiro-cli` invocation, so that
  #     agent never loads. Its directory scan also SILENTLY skips `.md`
  #     agents — measured on 2.16.0, a frontmatter agent beside a valid
  #     JSON one produced no diagnostic and simply never appeared in
  #     `kiro-cli agent list`, so absence there says nothing about
  #     whether a `.md` agent is well-formed.
  #   * Node/ACP bundle (`acp-server.js`) marks `name` `.optional()` in
  #     both its JSON and frontmatter schemas ("explicit agent name that
  #     overrides filename-based ID") and falls back to the filename
  #     stem, so the IDE/ACP path keeps working and HIDES the defect.
  # When present, `name` overrides the filename-derived id, so emit it
  # equal to the `<name>` attr key unless a rename is intended.
  #
  # `.md` agents therefore serve the ACP/IDE path only; `agentsDir` delivers
  # them for that path.
  kiroAgentRecord = lib.types.submodule {
    freeformType = (pkgs.formats.json {}).type;
    options = {
      name = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          Agent id. Defaults to the attribute key, which is also the filename
          stem. Kiro's Rust CLI REQUIRES this field and rejects an agent file
          without it, while the ACP path treats it as optional and falls back
          to the filename — so it is always emitted.
        '';
      };
      description = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Human-facing guidance shown in `kiro-cli agent list`.";
      };
      format = lib.mkOption {
        type = lib.types.enum ["json" "markdown"];
        default = "json";
        description = ''
          Generated file format. A JSON agent can be dispatched and is
            available to Kiro's list, validation, and default-selection
            commands; a Markdown agent can be dispatched but is absent from
            those commands.
        '';
      };
      prompt = lib.mkOption {
        type = aiTypes.optionalTextSource {
          description = "the agent's system prompt";
          enableDefault = false;
        };
        default = {};
        description = "System prompt.";
      };
      tools = lib.mkOption {
        type = lib.types.nullOr (lib.types.either lib.types.str (lib.types.listOf lib.types.str));
        default = null;
        description = ''Tool ids, or the literal `"*"` for all tools.'';
      };
      excludedTools = lib.mkOption {
        type = lib.types.nullOr (lib.types.listOf lib.types.str);
        default = null;
        description = "Tools to exclude, applied after `tools` matching.";
      };
      model = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Model override for this agent.";
      };
      effortLevel = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Reasoning effort for reasoning-capable models.";
      };
      includeMcpJson = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
        description = "Include all MCP tools (Kiro default false: MCP tools only via explicit `tools` patterns).";
      };
      includePowers = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
        description = "Include the kiroPowers tool (Kiro default false).";
      };
      welcomeMessage = lib.mkOption {
        type = aiTypes.optionalTextSource {
          description = "the message shown when switching to this agent";
          enableDefault = false;
        };
        default = {};
        description = "Message shown when switching to this agent.";
      };
      dispatchKind = lib.mkOption {
        type = lib.types.nullOr (lib.types.enum ["custom-agent" "spec" "sub-agent"]);
        default = null;
        description = ''
          Which dispatch adapter runs this agent. A real closed enum in Kiro's
          schema. This field does not affect `kiro-cli agent list`; what hides
          an agent from that listing is a `permissions` block, and the agent
          still loads and dispatches (measured on 2.26.0 with profiles that
          differed only in `permissions`, `dispatchKind` and the `subagent`
          tool).
        '';
      };
      resources = lib.mkOption {
        type = lib.types.listOf (lib.types.either lib.types.str kiroKnowledgeBaseResource);
        default = [];
        description = ''
          Context resources: `file://` / `skill://` URI strings, or knowledge-base
          records. Kiro drops an unrecognized entry with a warning.
        '';
      };
      permissions = lib.mkOption {
        type = lib.types.nullOr kiroAgentPermissions;
        default = null;
        description = "Capability policy scoping down this agent.";
      };
    };
  };

  # Drop nulls AND empty collections, recursively, so an agent file carries
  # only what was actually declared. `aiCommon.filterNulls` is not enough on
  # its own: it drops `null` and `{}` but KEEPS `[]`, so a list-valued option
  # whose default is `[]` (`resources`, and `match`/`exclude` inside a
  # permission rule) would leak `"resources": []` into every emitted agent.
  # Kept local rather than widening `filterNulls`, whose empty-list behavior
  # other emitters in this repo already depend on.
  # Recurses through LISTS as well as attrsets: `permissions.rules` and
  # `resources` are lists of submodules, and their elements carry their own
  # `[]` defaults (`match`/`exclude`, `include`/`exclude`). Walking attrsets
  # alone returns the list untouched and leaks `"match": []` into every rule.
  # List elements are pruned in place, never dropped — removing one would
  # change which rules apply, not just how the file reads.
  pruneEmptyAgentFields = value:
    if lib.isList value
    then map pruneEmptyAgentFields value
    else if lib.isAttrs value && !(lib.isDerivation value)
    then
      lib.filterAttrs (_: v: v != null && v != {} && v != [])
      (lib.mapAttrs (_: pruneEmptyAgentFields) value)
    else value;

  # Normalize one typed record for either renderer. `attrName` supplies `name`
  # unless the record overrides it. The delivery-only `format` field never
  # reaches either Kiro file format. Null optionals and empty collections are
  # dropped so the emitted file stays minimal.
  normalizeAgent = attrName: record: let
    named =
      removeAttrs record ["format"]
      // {
        name = record.name or null;
        prompt = enabledTextOrNull record.prompt;
        welcomeMessage = enabledTextOrNull record.welcomeMessage;
      };
    withName =
      named
      // {
        name =
          if named.name == null
          then attrName
          else named.name;
      };
  in
    pruneEmptyAgentFields withName;

  renderJsonAgent = normalized:
    builtins.toJSON normalized;

  renderMarkdownAgent = normalized:
    frontmatter.render {
      data = removeAttrs normalized ["prompt"];
      body = normalized.prompt or "";
    };

  frontmatterScalar = value:
    builtins.isBool value
    || builtins.isString value;

  markdownNestedFields = normalized:
    builtins.attrNames (lib.filterAttrs (_field: value:
        !(frontmatterScalar value || (lib.isList value && builtins.all frontmatterScalar value)))
      (removeAttrs normalized ["prompt"]));

  mkNativeAgentPlan = name: record: let
    normalized = normalizeAgent name record;
  in {
    inherit normalized record;
    nestedFields = markdownNestedFields normalized;
  };

  mkAgentFormatAssertions = plans:
    lib.concatLists (lib.mapAttrsToList (name: plan:
        lib.optionals (plan.record.format == "markdown") (map (field: {
            assertion = false;
            message = "ai.kiro.native.agents.${name}: Markdown cannot represent nested field `${field}`; JSON carries it. Set `format = \"json\"` or remove the field.";
          })
          plan.nestedFields))
      plans);

  validNativeAgentPlans = plans:
    lib.filterAttrs (_name: plan:
      plan.record.format != "markdown" || plan.nestedFields == [])
    plans;

  # A native record → the file entry selected by its delivery-only format.
  nativeAgentEntry = configDir: name: plan:
    if plan.record.format == "markdown"
    then
      lib.nameValuePair "${configDir}/agents/${name}.md" {
        content = lib.mkDefault {
          text = renderMarkdownAgent plan.normalized;
        };
        format = lib.mkDefault "markdown";
        surface = "agents";
      }
    else
      lib.nameValuePair "${configDir}/agents/${name}.json" {
        content = lib.mkDefault {
          text = renderJsonAgent plan.normalized;
        };
        format = lib.mkDefault "json";
        surface = "agents";
      };

  # A raw entry → its file entry, the same `{source|text}` on BOTH backends
  # (they once disagreed, and devenv wrote a path's store-path STRING as the
  # body). `agent.fileContent` tests `isPathLike`, not `lib.isPath`, so a
  # store-path string (a flake input's `"${src}/agent.json"`) is a file to
  # copy, not JSON text whose body is its own path. A path keeps its own
  # suffix, so an `agentsDir` Markdown agent lands as `.md`; JSON text and
  # JSON files land as `.json`.
  rawAgentEntry = configDir: name: value: let
    isMarkdown = agent.isPathLike value && lib.hasSuffix ".md" (toString value);
  in
    lib.nameValuePair "${configDir}/agents/${name}.${
      if isMarkdown
      then "md"
      else "json"
    }" {
      content = lib.mkDefault (agent.fileContent value);
      format = lib.mkDefault (
        if isMarkdown
        then "markdown"
        else "json"
      );
      surface = "agents";
    };

  # Render one typed record → its v3 hook object (an element of an envelope's
  # `hooks` list). `name` = the attr key; null optionals dropped (record +
  # action). `file` is the Nix-only co-location key — stripped, not a Kiro field.
  kiroHookObject = name: record:
    {inherit name;}
    // lib.filterAttrs (_: v: v != null) (removeAttrs record ["action" "file"])
    // {
      action = lib.filterAttrs (_: v: v != null) (
        record.action
        // {prompt = enabledTextOrNull record.action.prompt;}
      );
    };

  # Effective co-location file key for a record: explicit `file`, else its attr
  # name (→ one file per record, the back-compatible default).
  kiroHookFileKey = name: record:
    if record.file != null
    then record.file
    else name;

  # Lower ALL typed records → { <fileKey> → { version, hooks:[…] } }, grouping
  # records that share a fileKey into ONE envelope so N hooks can live in one
  # file (the typed path off the raw `hooksJson` escape hatch). Records within a
  # file are ordered by attr name (mapAttrsToList is sorted → deterministic).
  kiroTypedHookFiles = hooks:
    lib.mapAttrs
    (_fileKey: entries: {
      version = "v1";
      hooks = map (e: kiroHookObject e.name e.record) entries;
    })
    (lib.groupBy
      (e: kiroHookFileKey e.name e.record)
      (lib.mapAttrsToList (name: record: {inherit name record;}) hooks));

  # Combine raw `hooksJson` (JSON escape hatch, formatted for delivery) + typed `hooks` (lowered +
  # grouped to envelope JSON) into one <file-key> → JSON-string attrset, consumed
  # by BOTH backends. Typed wins on a key collision. A raw `hooksJson` value may
  # be a PATH (read its contents) or a string; resolve to string CONTENT here so
  # both backends write the file body — devenv's `writeText` would otherwise embed
  # the path string, and resolving keeps the two backends identical.
  mkAllHookFiles = cfg:
    lib.mapAttrs (_: c:
      if builtins.isPath c
      then builtins.readFile c
      else c)
    cfg.hooksJson
    // lib.mapAttrs (_fileKey: envelope: builtins.toJSON envelope) (kiroTypedHookFiles cfg.hooks);

  # Hook names use a tighter charset than engine paths. Keep an ASSERTION: it is
  # the diagnostic a consumer gets for a `hooksDir` full of files Kiro's own
  # loader would choke on, and a named assertion names the option while a
  # throw from inside a plan does not. Require a leading alphanumeric then
  # `[A-Za-z0-9._-]` (covers kiro-memory, pre-commit, lint).
  hookNameRegex = "[A-Za-z0-9][A-Za-z0-9._-]*";
  hookNameSafe = name: builtins.match hookNameRegex name != null;

  # Where Kiro reads hooks from. BOTH hook surfaces land here.
  hookTargetDir = cfg: "${cfg.configDir}/hooks";

  # `hooksDir` contributes the source directory's TOP-LEVEL `*.json` files,
  # enumerated at eval (same idiom as `lib/ai/dir-helpers.nix`;
  # a `hooksDir` pointing at a derivation OUTPUT is therefore IFD, which the
  # activation-time `cp -rL` this replaced was not).
  #
  # Three things are deliberately dropped vs. that `cp -rL`, each of them
  # something Kiro never loaded AND the old whole-dir prune never removed: nested
  # subdirectories are not recursed, non-`.json` entries (a README, a
  # `.gitkeep`) are not copied, and the installed mode is the
  # engine's read-only 0444 rather than 0644. The `.json` filter is
  # also what keeps a `.gitkeep` from tripping the copy-mode name regex,
  # which bars leading dots.
  hooksDirEntries = dir:
    lib.concatMapAttrs (
      name: kind:
        if (kind == "regular" || kind == "symlink") && lib.hasSuffix ".json" name
        then {${name} = {store = dir + "/${name}";};}
        else {}
    )
    (builtins.readDir dir);

  # Lower inline hooks or hooksDir into one staged set, so switching surfaces
  # retires the previous files. The two are mutually exclusive (see
  # `mkAssertions`), so the branch never has to merge them.
  #
  # Delivery defaults to REAL files at the module's declared mode: the v3
  # engine's hook scan keeps only
  # `entry.isFile()` entries, so a symlinked hook silently never loads
  # (kirodotdev/Kiro#9787).
  mkHookUnits = cfg:
    if cfg.hooksDir != null
    then hooksDirEntries cfg.hooksDir
    else
      lib.mapAttrs' (name: content:
        lib.nameValuePair "${name}.json" {text = content;})
      (mkAllHookFiles cfg);

  # Import every old copy ledger even when Kiro is disabled at first upgrade.
  kiroMigrationConfig = {cfg, ...}: {
    ai.kiro.legacyLedgers = [
      {
        codec = "dir";
        ledger = "materialize/kiro-hooks.manifest";
        path = hookTargetDir cfg;
      }
      {
        codec = "dir";
        ledger = "materialize/kiro-settings.manifest";
        path = "${cfg.configDir}/settings";
      }
      {
        codec = "dir";
        ledger = "materialize/kiro-steering.manifest";
        path = "${cfg.configDir}/steering";
      }
    ];
  };

  # Shared assertion set for both backends: mutually exclusive inline/dir
  # pairs, hook file-name charset, package composition, and native option
  # guards.
  # Steering entry shape/path validation belongs to the files engine.
  mkAssertions = cfg: let
    # Assertion evaluation must not call a missing custom-package rollout
    # function before the dedicated assertion below can report that shape.
    resolvedPackage =
      if cfg.cli.package == null
      then null
      else if (effectiveRolloutFeatures cfg) != [] && !(cfg.cli.package ? withRolloutFeatures)
      then cfg.cli.package
      else resolvePackage cfg;
  in
    [
      {
        assertion = !(cfg.cli.native.settings ? ${additionalDirectoriesKey});
        message = "Use the nested option ${additionalDirectoriesOption}, not the flat key \"${additionalDirectoriesKey}\".";
      }
      {
        # No resolved package at all (`package = null`) means no wrapper is
        # built, so this constraint — which is about what the WRAPPER can
        # select from — does not apply; it must not fire on null alone.
        assertion = cfg.cli.useFhsSandbox || cfg.cli.package == null || resolvedPackage ? unwrapped;
        message = ''
          ai.kiro.cli: `useFhsSandbox = false` needs the resolved `package` to
          expose `passthru.unwrapped`, which `pkgs.ai.kiro-cli` and its rollout
          variants from this flake's overlay provide. The resolved package has
          no unwrapped payload to select. Either keep the FHS sandbox or use an
          overlay-provided kiro-cli package whose rollout variants preserve
          that passthru.
        '';
      }
      {
        assertion = !((cfg.hooks != {} || cfg.hooksJson != {}) && cfg.hooksDir != null);
        message = "ai.kiro: cannot set both inline hooks (`hooks`/`hooksJson`) and `hooksDir` — choose one.";
      }
      {
        assertion =
          (effectiveRolloutFeatures cfg) == [] || cfg.cli.package == null || cfg.cli.package ? withRolloutFeatures;
        message = ''
          ai.kiro.cli.features: enabled features requiring a rollout patch need
          a `package` exposing `passthru.withRolloutFeatures`, which
          `pkgs.ai.kiro-cli` from this flake's overlay provides. Disable those
          features or select an overlay-provided kiro-cli package.
        '';
      }
    ]
    ++ lib.mapAttrsToList (name: feature: {
      assertion = !cfg.cli.${name}.enable || cfg.cli.features.${feature}.enable;
      message = "ai.kiro.cli.${name}.enable is on but ai.kiro.cli.features.${feature}.enable is explicitly false";
    })
    friendlyRolloutFeatures
    ++ rolloutPatchabilityAssertions {
      inherit kiroFact rolloutFeatures;
      inherit (cfg.cli) features;
    }
    # One charset check over every hook FILE, whichever surface produced it:
    # `hooksJson` keys and typed records' file keys become `<name>.json`, which
    # matches exactly when `<name>` does, and `hooksDir` files keep their own
    # names. The other three guards the materializer's entry assertions
    # carried — exactly one content field, a render command only for a copy,
    # an octal mode — are structural in `own` and refused there, so only the
    # names need saying.
    ++ [
      (
        let
          bad = builtins.filter (name: !hookNameSafe name) (builtins.attrNames (mkHookUnits cfg));
        in {
          assertion = bad == [];
          message = "ai.kiro: hook file names must match ${hookNameRegex} (they are unit addresses in ${hookTargetDir cfg}); offending: ${lib.concatStringsSep ", " bad}";
        }
      )
    ];

  # Where each steering unit lands, shared by the emitters below and
  # `contentTargets`.
  steeringPath = cfg: name: "${cfg.configDir}/steering/${name}.md";
  contextSteeringPath = cfg: "${cfg.configDir}/steering/${cfg.context.filename}";

  # An always-on rule, which AGENTS.md carries when Kiro shares it. Resolve the
  # portable priority list before routing so `auto` and `manual` stay in native
  # steering even when they have no matcher.
  isSharedRule = name: rule:
    aiCommon.resolveInclusion {
      inherit name rule;
      runtime = "kiro";
    }
    == "always";

  # Steering emitters route first, render second, and contribute the final
  # native files to `ai.kiro._generatedFiles`. Rule steering is a
  # read-only copy on devenv and a link on Home Manager (see
  # `kiroMigrationConfig`); the Home Manager context file stays a link.
  mkSteeringEmitters = {
    cfg,
    mergedRules,
    mergedContext,
    hasMergedContext,
    sharedAgentsMd,
  }: let
    hasContext = hasMergedContext;
    # The shared AGENTS.md carries the unscoped always-on rules on devenv.
    steeringRules =
      if sharedAgentsMd
      then lib.filterAttrs (name: rule: !(isSharedRule name rule)) mergedRules
      else mergedRules;
  in [
    # Attrs-shape ai.rules / ai.kiro.rules → `<name>.md` entries,
    # translated through kiroTransformer (inclusion: +
    # fileMatchPattern: frontmatter). Source-backed rules resolve to text at
    # eval through aiCommon.readContent.
    {
      ai.kiro._generatedFiles =
        lib.mapAttrs (_path: text: {
          content = lib.mkDefault {inherit text;};
          format = "markdown";
          # Kiro project steering must be a real read-only copy.
          method = {
            devenv = "ro";
            hm = "symlink";
          };
          surface = "rules";
        }) (aiCommon.renderRules {
          context = name: {inherit name;};
          path = steeringPath cfg;
          rules = steeringRules;
          runtime = "kiro";
          transformer = lib.ai.transformers.kiro.kiroTransformer;
        });
    }
    # Global context → `<contextFilename>` (default AGENTS.md — Kiro
    # reads it natively as always-included content). Written without
    # frontmatter; root context precedes per-CLI context.
    (lib.mkIf (hasContext && !sharedAgentsMd) {
      ai.kiro._generatedFiles.${contextSteeringPath cfg} = {
        content = lib.mkDefault (aiTypes.textSourceFile mergedContext);
        format = "markdown";
        surface = "context";
      };
    })
  ];

  # Translate the `trustedMcpTools` list into v3 `permissions.yaml` rules and
  # merge with explicit `permissions`. KAS reads tool policy only from that
  # file; no Kiro process hands it a `--trust-tools` list. See
  # docs/plans/kiro-v3-permissions.md.
  #   "@srv"      -> { capability = mcp; match = ["srv/*"]; }
  #   "@srv/tool" -> { capability = mcp; match = ["srv/tool"]; }  (1:1)
  #   "subagent"  -> { capability = subagent; }
  #   "use_aws" / other bare tokens -> dropped (aws_tool removed in v3)
  mkPermissionRules = cfg: let
    trusted = cfg.cli.trustedMcpTools;
    mcpMatches =
      map (t: let
        body = lib.removePrefix "@" t;
      in
        if lib.hasInfix "/" body
        then body
        else "${body}/*")
      (builtins.filter (lib.hasPrefix "@") trusted);
    bare = builtins.filter (t: !(lib.hasPrefix "@" t)) trusted;
    hasSubagent = builtins.elem "subagent" bare;
    dropped = builtins.filter (t: t != "subagent") bare;
    translated =
      lib.optional (mcpMatches != []) {
        capability = "mcp";
        effect = "allow";
        match = mcpMatches;
      }
      ++ lib.optional hasSubagent {
        capability = "subagent";
        effect = "allow";
      };
    # Always emit capability+effect; match/exclude only when non-empty.
    renderRule = r:
      {inherit (r) capability effect;}
      // lib.optionalAttrs ((r.match or []) != []) {inherit (r) match;}
      // lib.optionalAttrs ((r.exclude or []) != []) {inherit (r) exclude;};
    rules = map renderRule (cfg.permissions ++ translated);
  in
    if dropped != []
    then
      lib.warn
      "ai.kiro.cli.trustedMcpTools entries not representable as v3 permissions, dropped: ${lib.concatStringsSep ", " dropped}"
      rules
    else rules;

  # Kiro carries tool trust only as v3 permission rules, read from
  # `~/.kiro/settings/` and `~/.kiro/workspace-roots/<hash>/` (acp-server.js
  # policy loader). Both sit outside the devenv root, and a devenv shell must
  # not define a new root (no KIRO_HOME) to reach them, so only Home Manager
  # writes them. The options that exist only to feed them
  # (`ai.kiro.cli.trustedMcpTools`, `ai.kiro.permissions`) are declared under
  # the record's `hm.options` and do not exist on devenv.
  kiroRulesDelivered = backend: backend == "hm";
  # The generic MCP `toolPolicy` in Kiro's spelling, defined only where rules
  # are delivered. `auto` joins the trusted tools (an allow rule through
  # mkPermissionRules) and `prompt` and `disabled` become ask and deny rules,
  # which Kiro resolves by restrictiveness (deny > ask > allow). An empty list
  # contributes no definition, so a consumer's own defaults survive.
  kiroToolPolicy = mergedServers: let
    policy = aiCommon.mcpToolPolicy mergedServers;
    rule = effect: rows:
      lib.optional (rows != []) {
        capability = "mcp";
        inherit effect;
        match = map (row: "${row.server}/${row.tool}") rows;
      };
    trusted = map (row: "@${row.server}/${row.tool}") policy.auto;
    rules = rule "ask" policy.prompt ++ rule "deny" policy.disabled;
  in
    lib.mkMerge [
      (lib.mkIf (trusted != []) {ai.kiro.cli.trustedMcpTools = trusted;})
      (lib.mkIf (rules != []) {ai.kiro.permissions = rules;})
    ];
  # The `auto`, `prompt` and `disabled` tools this backend cannot deliver:
  # every one on devenv, none on Home Manager.
  kiroUndeliveredTools = {
    backend,
    path,
    value,
    ...
  }: let
    policy = aiCommon.mcpToolPolicy {${lib.last path} = value;};
  in
    lib.optionals (!kiroRulesDelivered backend) (lib.sort builtins.lessThan (map (row: row.tool) (policy.auto ++ policy.disabled ++ policy.prompt)));

  # Shared by the manual factory and both module backends. Applying either
  # selector first preserves the other through the package's passthru contract.
  resolveRolloutPackage = cfg:
    if (effectiveRolloutFeatures cfg) == []
    then cfg.cli.package
    else cfg.cli.package.withRolloutFeatures (effectiveRolloutFeatures cfg);
  resolvePackage = cfg: let
    package = resolveRolloutPackage cfg;
    patches = bundlePatchesOf cfg;
  in
    if patches == {} || package == null
    then package
    else if !(package ? withBundlePatches)
    then throw "ai.kiro.cli.tweaks, ai.kiro.cli.prompts, worktree setup and chat.additionalDirectories require a package exposing passthru.withBundlePatches (use this flake's kiro-cli package)."
    else package.withBundlePatches patches;

  # resolvePackage selects the package variant from these module options.
  tweakNames = ["relativeFileCheckPaths"];
  bundlePatchesOf = cfg: let
    activePrompts = lib.filterAttrs (_: entry: entry.enable) cfg.cli.prompts;
    worktrees = cfg.normalized.worktrees;
  in
    packaging.normalizeBundlePatches {
      prompts = lib.mapAttrs (_: entry: {inherit (entry) match replace target;}) activePrompts;
      replace = lib.filter (name: cfg.cli.tweaks.${name}) tweakNames;
      sessionRoots = hasAdditionalDirectories cfg;
      worktrees = lib.optionalAttrs worktrees.enable {
        inherit (worktrees) base location;
      };
    };
  additionalDirectoriesKey = "chat.additionalDirectories";
  additionalDirectoriesOption = "ai.kiro.cli.native.settings.${additionalDirectoriesKey}";
  defaultConfigDir = ".kiro";
  hasAdditionalDirectories = cfg: !builtins.elem (cfg.cli.native.settings.chat.additionalDirectories or null) [null []];

  # Kiro honors a PROJECT-LOCAL `.kiro/settings/cli.json` only for the keys on
  # the allowlist its TUI carries; everything else in that file is read and
  # discarded with no warning. The devenv backend writes exactly that file, so
  # it must refuse a key Kiro would drop rather than emit a plausible-looking
  # no-op. Home Manager writes the GLOBAL file, where every key is honored —
  # that is why this is a lowering difference and not a divergent option.
  workspaceOverridableSettings = kiroFact "workspaceOverridableSettings";

  # The FLATTEN BOUNDARY: every dotted path kiro's binary names as a complete
  # setting key. Union of the two measured lists, because they cover different
  # ground — the key registry is all `chat.*`, the workspace allowlist adds
  # `toolSearch.*`, `compaction.*` and `knowledge.*` — and taking the union is
  # the policy the sidecar deliberately leaves to its consumer.
  #
  # Without it, cli.json's flat-dotted format has no way to express an
  # OBJECT-VALUED setting: the walk descends through `chat.modelDefaults` into
  # the per-model records below it and writes
  # `chat.modelDefaults.<model>.<field>`, a key kiro never matches. Both
  # backends were affected; the setting was simply unusable from Nix.
  kiroSettingKeys = lib.unique (kiroFact "settingKeys" ++ workspaceOverridableSettings);

  flattenKiroSettings = aiCommon.flattenDotKeysUntil kiroSettingKeys;
  flatNativeSettings = cfg: flattenKiroSettings (aiCommon.filterNulls cfg.cli.native.settings);

  # The extracted lists omit these Rust-side global settings and the key the
  # session-roots patch reads. These are complete literal file keys;
  # object-valued settings remain opaque below them.
  knownNativeSettingKeys = lib.unique (kiroSettingKeys ++ ["app.disableAutoupdates" additionalDirectoriesKey "telemetry.enabled"]);

  # The patch reads the project file itself, so devenv delivers this key
  # beyond the TUI's allowlist.
  workspaceHonoredSettings = workspaceOverridableSettings ++ [additionalDirectoriesKey];
  nativeSettingsKnown = openKeys.fromPaths {
    names = knownNativeSettingKeys;
    paths = [];
  };

  # The dotted keys a given config would write, in the flattened form the
  # settings file actually carries — the same `flattenKiroSettings` both backends
  # use, so what is checked is exactly what would be written.
  #
  # Deliberately the WRITTEN key, not the option path. The two used to diverge
  # for an object-valued setting, which made this report `chat.modelDefaults`
  # as a rejected key when the real fault was the flattener walking past it;
  # `flattenKiroSettings` stops at a known key, so the written key is now the
  # setting key and the two agree.
  nativeSettingKeys = cfg:
    builtins.attrNames (flatNativeSettings cfg);

  # devenv-ONLY. Never add this to `mkAssertions`: under Home Manager these same
  # keys are correct, and asserting there would reject a working config.
  mkDevenvWorkspaceSettingsAssertions = cfg: let
    written = nativeSettingKeys cfg;
    dropped = builtins.filter (k: !(builtins.elem k workspaceHonoredSettings)) written;
    listed = lib.concatStringsSep ", " dropped;
  in
    lib.optional (dropped != []) {
      assertion = false;
      message = ''
        ai.kiro.cli.native.settings: devenv writes these settings to the PROJECT-LOCAL
        ${cfg.configDir}/settings/cli.json, and kiro honors only an allowlist
        of keys there. These keys would be written and then
        silently discarded at runtime: ${listed}

        Workspace-overridable keys for the pinned kiro:
        ${lib.concatStringsSep ", " workspaceHonoredSettings}

        Keys outside that list cannot be delivered at project scope. Configure
        global-only settings under home-manager (`ai.kiro.cli.native.settings`, which owns the global
        ~/.kiro/settings/cli.json). Without home-manager the global file
        is Kiro's own: `kiro-cli settings <key> <value>`.

        That list describes the binary this flake PINS, read out of
        `workspaceOverridableSettings` in `packages/kiro-cli/extracted/`. It is not re-derived from an
        overridden `ai.kiro.cli.package`, so a newer kiro whose allowlist has
        grown is still judged against the pinned one — bump the pin (and
        its sidecar) rather than working around this.
      '';
    };

  # Only imply settings at a scope where the pinned client honors them.
  featureImplications = backend: cfg:
    lib.mkMerge (
      lib.mapAttrsToList (name: feature:
        lib.mkIf cfg.cli.${name}.enable {
          ai.kiro.cli.features.${feature}.enable = lib.mkDefault true;
        })
      friendlyRolloutFeatures
      ++ lib.mapAttrsToList (name: setting:
        lib.mkIf (cfg.cli.${name}.enable && (backend == "hm" || !needsGlobalNotice setting)) {
          ai.kiro.cli.native.settings.chat.${setting} = lib.mkDefault true;
        })
      featureSettingImplications
    );

  # Rendered mcp.json body (DRY: both backends AND the mkMcpJsonScript
  # template use this — was duplicated inline per backend). `kiroServers`
  # is the preprocessed pool: credential headers already `${env:VAR}`,
  # credential urls already a `${VAR}` envsubst sentinel (mcpSecrets.nix).
  mcpJsonText = kiroServers:
    builtins.toJSON {
      mcpServers = lib.mapAttrs renderTimeoutServer kiroServers;
    };

  # Render settings/mcp.json to stdout at activation (HM) / shell entry
  # (devenv). This only assembles content; the plan persists it as a
  # read-only copy.
  # A credential url is substituted in HERE: `urlSecretEnv` vars are
  # exported from their decrypted secret and `envsubst`'d into the
  # template with an EXPLICIT var list, so header `${env:...}`
  # placeholders (which Kiro expands at launch) survive untouched. Empty
  # `urlSecretEnv` → the template is used verbatim. `targetExpr` names the
  # destination for the one message that mentions it, anchored on the exported
  # backend root rather than on a variable the writer used to set.
  # Real-file delivery (never a store
  # symlink) is what lets a secret url land and dodges the
  # symlink<->real-file toggle + the devenv files.* silent skip.
  #
  # `anchorRoot` reproduces, for the ONE backend that had it, the
  # `cd "$DEVENV_ROOT"` the devenv materialize task used to run: a relative
  # credential `file`/`helper` path resolved against the PROJECT root there,
  # while under Home Manager it has always resolved against the activation's
  # cwd. The renderer exports its root itself; the files engine only supplies
  # the backend environment. Engine apply follows the secrets point (including
  # sops-nix on HM); other providers register their native node there. An
  # unreadable or empty secret fails activation loudly instead of writing `"url": ""` and leaving the server to fail at runtime.
  mkMcpJsonScript = {
    anchorRoot ? false,
    targetExpr,
    templateFile,
    urlSecretEnv,
  }: let
    hasUrlSecret = urlSecretEnv != {};
    exports = lib.concatMapStringsSep "\n" (variable:
      (import ../../../lib/redact {inherit lib;}).assign {
        inherit pkgs variable;
        option = "ai.kiro.mcpServers URL ${variable}";
        value = urlSecretEnv.${variable};
        export = true;
      }) (builtins.attrNames urlSecretEnv);
    envsubstVars =
      lib.concatMapStringsSep " " (v: "\${${v}}") (builtins.attrNames urlSecretEnv);
    # Emit the template (envsubst only URL vars, leaving header placeholders).
    assemble =
      if hasUrlSecret
      then "${exports}\n${pkgs.gettext}/bin/envsubst ${lib.escapeShellArg envsubstVars} < ${templateFile}"
      else ''${pkgs.coreutils}/bin/cat ${templateFile}'';
    # Runs as `content.run` in the files engine's own `bash -c`, which adds the
    # strict header. The subshell only confines the exported secret (and the
    # `cd`) to the render, so secret lifetime is a property of the renderer
    # itself. Failure still propagates: the subshell exits non-zero.
  in
    aiCommon.scopedActivation ''
      set -euETo pipefail
      shopt -s inherit_errexit 2>/dev/null || :
      export PATH="${lib.makeBinPath [pkgs.coreutils]}''${PATH:+:$PATH}"
      export NAT_OWN_ROOT="${
        if anchorRoot
        then "$DEVENV_ROOT"
        else "$HOME"
      }"
      ${lib.optionalString anchorRoot ''
        cd "$NAT_OWN_ROOT"
      ''}TARGET="${targetExpr}"
      ${assemble}
    '';

  # `ai.shell` / `ai.kiro.cli.shell` reach Kiro as `SHELL` in the builder's
  # `launcherEnvironment`. Kiro's v3 engine selects its command shell with
  # `process.env.SHELL || "/bin/sh"`, so `SHELL` is the whole knob, and `||`
  # makes an unusable path fail loudly at spawn rather than be ignored.
  # (`KIRO_CHAT_SHELL` exists only in the Rust binary and is absent from the
  # v3 JS bundle, and the wrapper forces `--v3`, so it does not apply.
  # Recorded so it is not re-chased.)
  #
  # Both backends install the IDENTICAL wrapper — the two call sites carried
  # byte-for-byte the same argument set, duplicated once per backend. Derived
  # once here and handed to the shared transform's `installPackage` hook,
  # which owns the `home.packages` / `packages` lowering.
  #
  # Env vars are BAKED INTO THE LAUNCHER on both backends, never exported into
  # devenv's `env` attrset: a shell-wide export reaches the developer's own
  # session and every other process in it, not just Kiro. `secretEnv` in
  # particular must `cat` the decrypted file at launch rather than bake a
  # static value, so it could never have been a plain env write. On HM the
  # symlinkJoin wrapper is the only export mechanism at all, so env vars ride
  # along with the `--v3` / `acp --agent-engine=v3` injection either way.
  kiroInstallPackage = {
    cfg,
    launcherEnvironment,
    launcherEnvironmentDefaults,
    mergedServers,
    ...
  }:
    wrapKiroPackage {
      inherit (cfg.cli) extraPackages usageTracking useFhsSandbox;
      launchOptions = launchOptionsOf cfg;
      package = resolvePackage cfg;
      environmentDefaults = launcherEnvironmentDefaults;
      # A false global setting must also release the package's environment guard.
      environmentVariables =
        lib.optionalAttrs (((flatNativeSettings cfg)."app.disableAutoupdates" or null) == false) {
          KIRO_NO_AUTO_UPDATE = "0";
        }
        // launcherEnvironment;
      inherit ((import ./mcpSecrets.nix {inherit lib;}).renderKiroSecrets mergedServers) secretEnv;
      secretOptionPaths =
        lib.foldl' (acc: entry:
          acc // {${entry.name} = lib.concatStringsSep ", " (lib.unique ((lib.optional (acc ? ${entry.name}) acc.${entry.name}) ++ [entry.value]));}) {}
        (lib.concatLists (lib.mapAttrsToList (name: server:
            lib.mapAttrsToList (header: _: {
              name = (import ./mcpSecrets.nix {inherit lib;}).deriveEnvVar name "header_${header}";
              value = "${
                if builtins.hasAttr name cfg.mcpServers
                then "ai.kiro.mcpServers"
                else "ai.mcpServers"
              }.${name}.headers.${header}";
            }) (lib.filterAttrs (_: builtins.isAttrs) (server.headers or {})))
          mergedServers));
    };
in
  lib.ai.app.mkRuntime {
    # Carried as DATA, not a module argument — see mkRuntime.nix.
    inherit pkgs;
    name = "kiro";
    executables = ["kiro-cli"];
    optionNamespaces.launcher = ["cli"];
    # The native agent layer (see mkRuntime.nix): each normalized agent
    # lowers into `ai.kiro.native.agents.<name>`, a typed agent record.
    # `tools` is not lowered — Kiro takes capability tags, not the
    # Claude/Copilot tool names a normalized record carries.
    agentNativeType = kiroAgentRecord;
    agentTransformer = agent.renderKiro;
    # `.md` agents serve the ACP/IDE path; the Rust agent scan skipped them on
    # 2.16.0 (see the `kiroAgentRecord` comment).
    agentsDirSuffixes = [".json" ".md"];
    agentsDescriptionSuffix = "A normalized or native record is written as `<configDir>/agents/<name>.json` or `.md` according to its `format`; a raw file is written as is, keeping a `.md` path's suffix.";
    contextFilename = "AGENTS.md";
    ruleModule = aiCommon.kiroRuleModule;
    # No "settings": Kiro persists effort only inside per-model
    # `chat.modelDefaults` records, so the normalized pool has no lossless
    # target and declares no `ai.kiro.settings` (see docs/settings-shape.md).
    # A shared `ai.settings.reasoningEffort` request warns because Kiro has
    # no lossless normalized target.
    surfaceSupport = {
      agents = {
        gaps = [
          {
            each = true;
            path = ["tools"];
            when = {
              cfg,
              name,
              ...
            }:
              (cfg.native.agents.${name}.tools or null) == null;
            reason = {name, ...}: "Kiro takes capability tags, not Claude/Copilot tool names. Set ${lib.showOption ["ai" "kiro" "native" "agents" name "tools"]} (capability tags) and permissions to apply the guardrail there.";
          }
        ];
      };
      context = {};
      environmentVariables = {};
      hooks = {
        backends = [];
        reason = "Kiro's v3 trigger schema has no lossless mapping from portable command hooks; its native hooks are a separate surface (packages/kiro-cli/lib/mkKiro.nix).";
      };
      jail = {};
      mcpServers.gaps = [
        {
          each = true;
          path = ["timeout"];
          when = {value, ...}: !supportsStdioTimeout value;
          reason = _: "Kiro caps per-server timeouts at 600000 ms; larger values are omitted.";
        }
        {
          each = true;
          path = ["toolPolicy"];
          when = args: kiroUndeliveredTools args != [];
          reason = args: "Kiro reads tool policy only from permission rules under ~/.kiro (settings/permissions.yaml or workspace-roots/<hash>/), outside the devenv root, which neither writes there nor defines a new root, so only Home Manager delivers it and these tools keep Kiro's default: ${lib.concatStringsSep ", " (kiroUndeliveredTools args)}.";
        }
      ];
      proxy = {};
      rules = {
        gaps = [
          {
            each = true;
            path = ["inclusion"];
            when = {
              name,
              value,
              ...
            }:
              aiCommon.resolveInclusion {
                runtime = "kiro";
                inherit name;
                rule = value;
              }
              == "manual";
            reason = "Kiro CLI does not load manual steering; this mode only works in IDE clients.";
          }
        ];
      };
      settings = {
        backends = [];
        reason = "Kiro persists settings such as effort only per model in chat.modelDefaults, so normalized settings have no lossless target. For reasoning effort, use ai.kiro.cli.native.settings.chat.modelDefaults.<model>.effort.";
      };
      shell = {};
      skills = {};
      worktrees = {};
    };
    defaults = {
      package = pkgs.ai.kiro-cli;
      packageText = import ../../../lib/ai/nat-package-text.nix {inherit lib;} "kiro-cli";
    };
    options = {
      cli = {
        # Options Kiro takes only as an `acp` or `chat` flag, typed from the
        # extracted `--help` tables (./cliOptions.nix) and delivered by the
        # launcher on both backends.
        inherit (cliOptions.options) acp;
        allowUnrecognizedSettings = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [];
          example = [''"chat.futureSetting"''];
          description = ''
            Suppress spelling warnings for intentional unrecognized complete
            setting keys. This does not change devenv's workspace allowlist.
            ${openKeys.allowlistSyntax}
          '';
        };
        backgroundExecution.enable = lib.mkEnableOption "background execution";
        inherit (cliOptions.options) chat;
        codeToSpec.enable = lib.mkEnableOption "Code-to-Spec Explore and analysis tools (devenv also needs global chat.enableC2s)";
        extraPackages = lib.mkOption {
          type = lib.types.listOf lib.types.package;
          default = [];
          example = lib.literalExpression "with pkgs; [file which]";
          description = ''
            Packages whose binary directories are added to Kiro's PATH. The
            launcher initially prepends them while preserving the inherited
            PATH, or uses an explicit `environmentVariables.PATH` as the base
            when configured.

            This is the reliable way to expose tools inside Kiro's Linux FHS
            visibility sandbox: `/nix/store` is mounted and PATH is inherited,
            while host `/usr` is replaced by the synthesized root. Linux FHS
            startup can put its synthesized command directories ahead afterward,
            so this option supplies missing tools rather than overriding tools
            already in that root. The addition is scoped to Kiro's launcher and
            is never exported into the Home Manager session or devenv project
            shell. On Darwin, where Kiro has no FHS wrapper, the runtime-local
            prefix remains first.
          '';
        };
        features = lib.genAttrs rolloutFeatures (name: {
          enable = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              Enable the upstream ${name} rollout feature. Names and state come
              from the pinned binary. Upstream state: ${builtins.toJSON (kiroFact "rolloutStates.${name}")}.
              Features available to all stable users
              at 100% leave the package untouched; other enabled features
              patch the binary's embedded manifest. A raw
              feature enables availability only; use the friendly switch when
              the feature also needs a client setting.
            '';
          };
        });
        kvim.enable = lib.mkEnableOption "the /kvim Neovim pane (requires nvim on PATH; no package is added automatically)";
        # Kiro-specific settings are read-only copies on both backends.
        native.settings = lib.mkOption {
          type = lib.types.submodule {
            freeformType = (pkgs.formats.json {}).type;
            options = {
              chat = lib.mkOption {
                type = lib.types.submodule {
                  freeformType = (pkgs.formats.json {}).type;
                  options = {
                    defaultModel = lib.mkOption {
                      type =
                        lib.types.nullOr
                        (lib.types.either (lib.types.enum modelSuggestions) lib.types.str);
                      default = null;
                      description = ''
                        Default chat model. Suggestions are generated from Kiro's
                        authenticated CLI model catalog in kiro-model-catalog.
                        Availability depends on your account; any string is accepted.
                      '';
                    };
                    additionalDirectories = lib.mkOption {
                      type = lib.types.nullOr (lib.types.listOf lib.types.nonEmptyStr);
                      default = null;
                      description = ''
                        Extra workspace roots for new and resumed sessions. A fork with
                        a cwd uses only its request roots; without a cwd it uses its
                        parent's supplied roots. Use strings, not
                        Nix paths. The global and the project file both contribute;
                        lists add to the roots the client sends. A relative global
                        entry resolves beside `settings/cli.json` under `KIRO_HOME`
                        (or `~/.kiro`), a project entry from the session's cwd.
                        Membership grants no write and the root's `.kiro/settings/mcp.json`
                        is not read. A nonempty list installs a patched KAS bundle on
                        both backends and overrides an inherited `KIRO_KAS_SERVER_PATH`;
                        unset, the stock bundle runs.
                      '';
                    };
                    enableC2s = lib.mkOption {
                      type = lib.types.nullOr lib.types.bool;
                      default = null;
                      description = "Enable Code-to-Spec analysis tools. Home Manager implies this with cli.codeToSpec.enable; devenv needs this global setting configured outside the project.";
                    };
                    enableThinking = lib.mkOption {
                      type = lib.types.nullOr lib.types.bool;
                      default = null;
                      description = "Enable thinking/reasoning mode.";
                    };
                    enableWorkflows = lib.mkOption {
                      type = lib.types.nullOr lib.types.bool;
                      default = null;
                      description = ''
                        Enable workflow commands and tools on the v3 kas engine.
                        The pinned rollout is generally available. Home Manager
                        implies this at default priority with cli.workflows.enable;
                        an explicit value wins. Devenv needs this global setting
                        configured outside the project. Start a fresh session after
                        changing it, since Kiro persists it per session.
                      '';
                    };
                    keybindings = lib.mkOption {
                      type = lib.types.submodule {
                        freeformType = (pkgs.formats.json {}).type;
                        options =
                          lib.genAttrs
                          (map (lib.removePrefix "chat.keybindings.") (lib.filter (lib.hasPrefix "chat.keybindings.") (kiroFact "settingKeys")))
                          (name:
                            lib.mkOption {
                              type = lib.types.nullOr lib.types.str;
                              default = null;
                              description = "Key binding for ${name}, using Kiro's key syntax. Null leaves the vendor default unchanged.";
                            });
                      };
                      default = {};
                      description = "Chat key bindings generated from the pinned setting registry; Home Manager also accepts unknown keys through freeform settings.";
                    };
                  };
                };
                default = {};
                description = "Chat-related settings.";
              };
              telemetry = lib.mkOption {
                type = lib.types.submodule {
                  freeformType = (pkgs.formats.json {}).type;
                  options = {
                    enabled = lib.mkOption {
                      type = lib.types.nullOr lib.types.bool;
                      default = null;
                      description = "Enable telemetry reporting.";
                    };
                  };
                };
                default = {};
                description = "Telemetry settings.";
              };
            };
          };
          default = {};
          description = ''
            The whole of `settings/cli.json`, written as a read-only copy on
            activation (HM, `~/.kiro/settings/cli.json`, always) or shell entry
            (devenv, the project file, only when something is declared). Kiro's
            own writers (`/model`, the settings panel, `kiro-cli settings`)
            rename a new file over it; the next activation or shell entry backs
            that file up and restores the declaration, so in-app changes do not
            persist.

            Selected known keys are typed; unknown complete file keys produce a spelling
            warning on both backends and pass through on Home Manager. Inspection uses the extracted
            setting registry and workspace list, plus the known key
            `app.disableAutoupdates` and the typed `telemetry.enabled` key, and stops below each complete key's value. The lists are not a
            complete schema. Under devenv every key outside the workspace
            allowlist is refused, including `app.disableAutoupdates`,
            `chat.enableWorkflows` and `telemetry.enabled`. Those are global-only
            settings; the type accepts them because Home Manager writes the file
            where they work. Home Manager defaults `app.disableAutoupdates` to
            true when Nix installs Kiro; an explicit false releases the package
            environment guard too.

            Nested Nix lowers to kiro's flat dotted keys, and it stops at a
            COMPLETE key rather than flattening all the way, so an object-valued
            setting works: `chat.modelDefaults.<model>.<field>` is written as
            `"chat.modelDefaults"` with the record intact underneath. The
            boundary is `settingKeys` from `packages/kiro-cli/extracted/`, so it tracks
            version bumps.

            THE TWO BACKENDS DO NOT HONOR THE SAME KEYS, because they write
            different files. HM writes the GLOBAL `~/.kiro/settings/cli.json`,
            where kiro honors everything. devenv writes the PROJECT-LOCAL
            `<configDir>/settings/cli.json`, which kiro merges over the global one
            through an allowlist — every other key is read and discarded with no
            warning. The devenv backend therefore REFUSES every non-allowlisted
            key at eval rather than writing a file that looks applied and is not.
            Home Manager keeps unknown keys usable before the facts catch up. The
            assertion names the keys the pinned kiro does honor there. That
            allowlist is extracted from the binary
            (`packages/kiro-cli/extracted/`, `workspaceOverridableSettings`),
            so it tracks version bumps instead of being curated here.
          '';
        };
        # Typed edits to the vendor workflow prompts, lowered with the tweaks
        # into one build-time KAS patch selection on Home Manager and devenv.
        prompts = lib.mkOption {
          type = lib.types.attrsOf (lib.types.submodule {
            options = {
              enable = lib.mkOption {
                type = lib.types.bool;
                default = true;
                description = "Whether to apply this prompt edit. Set to false to skip a named edit supplied by another module.";
              };
              match = lib.mkOption {
                type = lib.types.nonEmptyStr;
                description = "Text to find, exactly once, in the target prompt's original text.";
              };
              replace = lib.mkOption {
                type = lib.types.str;
                description = "Text that takes its place; an empty string deletes the match.";
              };
              target = lib.mkOption {
                type = lib.types.enum ["agents.workflow.creator" "agents.workflow.planner" "workflow.orchestration"];
                description = "The promoted prompt to edit.";
              };
            };
          });
          default = {};
          example.heading = {
            match = "# Workflow Orchestration";
            replace = "# Workflow Orchestration\n\nFollow the project workflow.";
            target = "workflow.orchestration";
          };
          description = ''
            Named find-and-replace edits to the vendor workflow prompts. Every
            `match` must occur exactly once in its target's original text and no
            two entries on one target may overlap, or the build fails naming the
            entry, never the vendor text. Entries are checked against the
            original text, so one edit never sees another's replacement. An
            empty set adds no edits; enabled tweaks still apply. Set an
            entry's `enable` to false to omit it. `{{primary}}`
            and `{{repo}}` are filled per session from the session's working
            directory, before Kiro renders the prompt: the primary checkout
            (also from a linked worktree) and its name. A session outside one
            ordinary repository keeps the original text for each entry that
            uses them. The selected text must still occur exactly once after
            the other edits, in an agent's trimmed body or the steering text.
            Neither that text nor the replacement may change Mustache delimiters.
            Enabling any entry overrides an inherited `KIRO_KAS_SERVER_PATH`.
          '';
        };
        # Opt-in patches to the vendor KAS engine bundle. Every tweak defaults
        # off, and with none enabled the managed install launches the stock
        # bundle from the pinned release, without changing its prompt bytes.
        tweaks = {
          relativeFileCheckPaths = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              Replace the vendor workflow instructions and worked example that use
              absolute stop-condition paths: the step writes the stop-condition file, and `fileCheck.path`
              checks it, at the same plain workspace-relative path, without
              templates. Absolute worktree paths can be rejected for sibling worktrees.
              Uses the shared build-time KAS patch selection on Home Manager and
              devenv. Missing or duplicate selected source text fails the build.
              Enabling any tweak overrides an inherited `KIRO_KAS_SERVER_PATH`;
              with no edits selected, an explicit `KIRO_KAS_SERVER_PATH` is kept.
            '';
          };
        };
        usageTracking = usageTracking.options;
        useFhsSandbox = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = ''
            Whether to use this package's own Linux FHS environment. The default
            keeps its runtime support for the generic-glibc `bun` that
            Kiro extracts dynamically. Set this to false to launch this flake's
            pinned unwrapped package directly, restoring ordinary host namespace
            visibility at the cost of that compatibility guarantee. This has no
            practical effect on Darwin, where the package is already the unwrapped
            payload.
          '';
        };
        workflows.enable = lib.mkEnableOption "Kiro CLI workflows (devenv also needs global chat.enableWorkflows)";
      };
      # Config directory (HOME-relative for HM, project-relative for
      # devenv). All file writes use this as root prefix. Exposed as an
      # option so consumers can override without forking the factory.
      configDir = lib.mkOption {
        type = lib.types.str;
        default = defaultConfigDir;
        description = "Config directory relative to HOME / devenv root.";
      };
      # -- Hooks -----------------------------------------------------------
      # Typed as `kiroHookRecord`; raw hook envelopes go in `hooksJson`. Kiro
      # OWNS the schema; there is no upstream format we wrap.
      #
      # v3 hook schema (`<configDir>/hooks/<name>.json`): { version:"v1",
      # hooks:[{ name, description?, trigger, matcher?,
      # action:{type:"command"|"agent", command|prompt}, timeout?(60),
      # enabled?(true) }] }. Triggers (PascalCase): SessionStart Stop
      # PreToolUse PostToolUse PreTaskExec PostTaskExec UserPromptSubmit
      # PostFileCreate PostFileSave PostFileDelete Manual. v2 embedded hooks
      # still work transitionally; `kiro-cli agent migrate` converts.
      # Typed v3 hook records (keyed by hook name) — the northbound surface.
      # Each lowers into a `{ version:"v1", hooks:[…] }` envelope written under
      # `<configDir>/hooks/<file>.json` in both backends — `<file>` is the
      # record's attr name by default, or its `file` key to co-locate several
      # records in one envelope.
      hooks = lib.mkOption {
        type = lib.types.attrsOf kiroHookRecord;
        default = {};
        description = ''
          Typed v3 hook records, keyed by hook name. Each lowers into a
          `{ version = "v1"; hooks = [ … ]; }` envelope written to
          `<configDir>/hooks/<file>.json` on both backends — `<file>` defaults to
          the record's attribute name (one file per record), or is set explicitly
          via the record's `file` key to CO-LOCATE several records in one envelope
          (multiple hooks sharing one file, e.g. several in kiro-memory.json).
          `trigger` is a soft enum from the drift-checked sidecar. Raw pre-baked
          envelopes go in `hooksJson`. v3 schema only — v2 embedded hooks are NOT
          modeled (they live in agent config; `kiro-cli agent migrate` converts
          them to v3).
        '';
        example = lib.literalExpression ''
          {
            lint = {
              trigger = "PostToolUse";
              matcher = "fs_write";
              action.command = "just lint";
              timeout = 30;
            };
          }
        '';
      };
      # Raw hook envelope JSON (escape hatch) — formatted before delivery to
      # `<configDir>/hooks/<name>.json`. Prefer the typed `hooks`; this exists for
      # pre-baked envelopes (autoMemory ships one here).
      hooksJson = lib.mkOption {
        type = lib.types.attrsOf (lib.types.either lib.types.lines lib.types.path);
        default = {};
        description = "Raw hook envelope JSON formatted and delivered to <configDir>/hooks/<name>.json (escape hatch; prefer typed `hooks`). Set the file entry's format to raw to retain exact bytes.";
      };
      # External hooks directory. NOT symlinked — the directory's
      # top-level `*.json` files are enumerated at eval and materialized
      # as REAL files under `<configDir>/hooks` (kiro v3 drops symlinked
      # hooks), through the same ledger as the inline surfaces. See
      # `mkHookUnits` for what is and is not carried over.
      hooksDir = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = ''
          External directory of hook JSON files. Its top-level `*.json`
          entries are materialized as REAL files into
          `<configDir>/hooks` (not symlinked — the Kiro v3 hook scan
          drops symlinks). Subdirectories and non-`.json` entries are
          ignored; Kiro loads neither.
        '';
      };
    };
    # Home Manager only: Kiro reads tool policy only from permission rules
    # under ~/.kiro (settings/permissions.yaml or workspace-roots/<hash>/).
    # A devenv shell never writes outside the project and must not define a
    # new root to reach them, so these options do not exist there at all:
    # setting one under `ai.kiro.*` on devenv is an unknown-option error, not
    # a warning. The shared `ai.mcpServers.<name>.toolPolicy` surface warns
    # there through `surfaceSupport.mcpServers`.
    hm.options = {
      cli.trustedMcpTools = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [];
        description = "MCP tool patterns to auto-approve. Each `@server` or `@server/tool` entry, and `subagent`, becomes an allow rule merged into `~/.kiro/settings/permissions.yaml` (under `configDir`), the only place the v3 engine reads tool trust; other bare names warn and are dropped. Home Manager only: Kiro reads that file from the user's home, and a devenv shell neither writes outside the project nor defines a new root, so this option does not exist on devenv.";
        example = ["@context7-mcp" "@git-intel-mcp/hotspots" "subagent"];
      };
      # Mirrors Kiro's `rules:` schema 1:1 (capability / effect / match /
      # exclude). The `trustedMcpTools` list is translated and merged in
      # (see mkPermissionRules).
      permissions = lib.mkOption {
        type = lib.types.listOf kiroPermissionRule;
        default = [];
        description = ''
          V3 capability-based permission rules, rendered to
          `<configDir>/settings/permissions.yaml` as `{ rules = [...]; }`
          (mirrors Kiro's schema). `trustedMcpTools` is translated and
          merged. Home Manager only: this option does not exist on devenv,
          because Kiro reads permissions only from the user's home.
        '';
        example = [
          {
            capability = "mcp";
            effect = "allow";
            match = ["context7-mcp/*" "git-intel-mcp/hotspots"];
          }
        ];
      };
    };
    config = {
      backend,
      cfg,
      config,
      launcherEnvironmentDefaults,
      mergedEnvironmentVariables,
      nativeAgents,
      rawAgents,
      mergedServers,
      mergedSkills,
      mergedRules,
      mergedContext,
      hasMergedContext,
      moduleEnvironmentVariables,
      options,
      resolvedShell,
      ...
    }: let
      helpers = import ../../../lib/ai/hm-helpers.nix {inherit lib;};
      isHm = backend == "hm";
      message = path: reason: "${lib.showOption path} is set but ${backend} does not deliver it to kiro (reason: ${reason})";
      hookWarnings = lib.concatMap (name: let
        hook = cfg.hooks.${name};
        # The payload the selected action.type ignores, and whether it is set.
        # Unset prompts still carry record fields; inspect their content.
        ignored =
          if hook.action.type == "agent"
          then {command = builtins.isString hook.action.command && hook.action.command != "";}
          else {prompt = aiCommon.hasContent hook.action.prompt;};
      in
        lib.optionals (hook.enabled != false) (
          lib.optional (hook.action.type == "agent" && hook.timeout != null)
          (message ["ai" "kiro" "hooks" name "timeout"] "Agent hook actions have no subprocess timeout.")
          ++ lib.concatLists (lib.mapAttrsToList (field: set:
              lib.optional set
              (message ["ai" "kiro" "hooks" name "action" field] "The selected action.type uses the other action payload."))
            ignored)
        )) (builtins.attrNames cfg.hooks);
      nativeAgentPlans = lib.mapAttrs mkNativeAgentPlan nativeAgents;
      globalKiroHome = mergedEnvironmentVariables.KIRO_HOME or (config.home.sessionVariables.KIRO_HOME or "");
      rootsFileReadable =
        if isHm
        then
          (
            if globalKiroHome == ""
            then "${config.home.homeDirectory}/${defaultConfigDir}"
            else globalKiroHome
          )
          == "${config.home.homeDirectory}/${cfg.configDir}"
        else cfg.configDir == defaultConfigDir;
      settingsDir = "${cfg.configDir}/settings";
      kiroSecrets = (import ./mcpSecrets.nix {inherit lib;}).renderKiroSecrets mergedServers;
      # "Did the consumer actually write this" test, shared with
      # lib/ai/delivery-warnings.nix and mkBackendTransform.nix's
      # installedPackages guard: a definition below the option-default
      # priority (1500) is someone's, not the bare default's. A root/runtime
      # pair counts as explicit when EITHER side clears that bar.
      explicitAt = paths: lib.any (path: (lib.attrByPath (path ++ ["highestPrio"]) 1500 options) < 1500) paths;
      # Paths behind each `wrapperReasons` key, in the same order `wrapPackage`
      # builds them. `environmentDefaults` (ai.proxy copied to ai.kiro.proxy),
      # `environmentVariables` and `secrets` are backed by root/per-runtime
      # pool pairs; the rest are Kiro-only options.
      wrapperReasonPaths = {
        environmentDefaults = map (field: ["ai" "kiro" "proxy" field]) (proxyLib.fields ++ ["instance"]);
        environmentVariables = [["ai" "environmentVariables"] ["ai" "kiro" "cli" "environmentVariables"]];
        extraPackages = [["ai" "kiro" "cli" "extraPackages"]];
        launchOptions = cliOptions.paths;
        secrets = [["ai" "mcpServers"] ["ai" "kiro" "mcpServers"]];
        usageTracking = [["ai" "kiro" "cli" "usageTracking" "enable"]];
      };
      worktreePaths = [["ai" "worktrees"] ["ai" "kiro" "worktrees"]];
      wrapperPackageReasons =
        lib.mapAttrsToList (key: reason:
          reason // {explicit = explicitAt wrapperReasonPaths.${key};})
        (wrapperReasons {
          environmentDefaults = launcherEnvironmentDefaults;
          environmentVariables = mergedEnvironmentVariables;
          inherit (cfg.cli) extraPackages usageTracking;
          launchOptions = launchOptionsOf cfg;
          inherit (kiroSecrets) secretEnv;
        });
      # Beside the wrapper's own reasons: package-dependent options the
      # wrapper itself does not read, but that still need the managed
      # package to do anything. `gitSshConfigWorkaround` defaults to `true`
      # and rides a SEPARATE channel (`moduleEnvironmentVariables`) from the
      # consumer-facing `environmentVariables` pool above, so it gets its own
      # reason and its own explicitness test — gating on activity alone would
      # warn on every default config, since the default itself is active.
      packageDependentReasons =
        wrapperPackageReasons
        ++ [
          {
            active = moduleEnvironmentVariables != {};
            explicit = explicitAt [["ai" "gitSshConfigWorkaround"]];
            name = "ai.gitSshConfigWorkaround";
          }
        ]
        ++ map (name: {
          active = cfg.cli.tweaks.${name};
          explicit = explicitAt [["ai" "kiro" "cli" "tweaks" name]];
          name = "ai.kiro.cli.tweaks.${name}";
        })
        tweakNames
        ++ [
          {
            active = (bundlePatchesOf cfg) ? prompts;
            explicit = explicitAt [["ai" "kiro" "cli" "prompts"]];
            name = "ai.kiro.cli.prompts";
          }
          {
            active = hasAdditionalDirectories cfg;
            explicit = explicitAt [["ai" "kiro" "cli" "native" "settings"]];
            name = additionalDirectoriesOption;
          }
          {
            active = (bundlePatchesOf cfg) ? worktrees;
            explicit = explicitAt (worktreePaths ++ [["ai" "kiro" "normalized" "worktrees"]]);
            name = lib.concatMapStringsSep " / " lib.showOption worktreePaths;
          }
        ]
        ++ [
          {
            active = resolvedShell != null;
            # The selected shell reaches Kiro only as SHELL in the managed launcher.
            explicit = explicitAt [["ai" "shell"] ["ai" "kiro" "cli" "shell"]];
            name = "ai.shell / ai.kiro.cli.shell";
          }
        ]
        ++ map (feature: let
          rawPath = ["ai" "kiro" "cli" "features" feature "enable"];
          friendly = rolloutFriendlyOptions.${feature} or null;
          friendlyPath = ["ai" "kiro" "cli" friendly "enable"];
          friendlySet = friendly != null && cfg.cli.${friendly}.enable && explicitAt [friendlyPath];
        in {
          active = cfg.cli.features.${feature}.enable && rolloutCoverage.needsPatch (kiroFact "rolloutStates.${feature}");
          explicit = explicitAt ([rawPath] ++ lib.optional (friendly != null) friendlyPath);
          name = lib.showOption (
            if friendlySet
            then friendlyPath
            else rawPath
          );
        })
        rolloutFeatures;
      # Defaults stay silent and nothing asserts on `package = null` alone —
      # only a setting the consumer actually wrote warns, once, as a group.
      inertPackageOptions =
        map (reason: reason.name)
        (lib.filter (reason: reason.active && reason.explicit) packageDependentReasons);
      packageWarnings =
        lib.optional (cfg.cli.package == null && inertPackageOptions != [])
        "ai.kiro.cli.package is null, so these settings are inert (they need the managed Kiro wrapper; the system binary runs without them): ${lib.concatStringsSep ", " inertPackageOptions}. Unset them or set ai.kiro.cli.package.";
      hasUrlSecret = kiroSecrets.urlSecretEnv != {};
      mcpRender = mkMcpJsonScript {
        # The task never changes cwd; only this renderer anchors relative
        # secret readers to the project. HM retains its activation cwd.
        anchorRoot = !isHm;
        targetExpr = "$NAT_OWN_ROOT/${settingsDir}/mcp.json";
        templateFile = pkgs.writeText "kiro-mcp.json" (mcpJsonText kiroSecrets.servers);
        inherit (kiroSecrets) urlSecretEnv;
      };
      flatSettings = flatNativeSettings cfg;
      permissionRules = lib.optionals isHm (mkPermissionRules cfg);
      steeringEmitters = mkSteeringEmitters {
        inherit cfg mergedContext hasMergedContext mergedRules;
        sharedAgentsMd = !isHm;
      };
    in
      lib.mkMerge ([
          (featureImplications backend cfg)
          (lib.mkIf (isHm && cfg.cli.package != null) {
            ai.kiro.cli.native.settings.app.disableAutoupdates = lib.mkDefault true;
          })
          # optionalAttrs, not mkIf: a definition of an undeclared option errors
          # even under a false mkIf, and devenv declares neither option.
          (lib.optionalAttrs (kiroRulesDelivered backend) (kiroToolPolicy mergedServers))
          (lib.optionalAttrs (!isHm && options ? enterShell) {
            enterShell = lib.concatStrings (lib.mapAttrsToList (name: setting:
                lib.optionalString (cfg.cli.${name}.enable && needsGlobalNotice setting) ''
                  ${pkgs.python3}/bin/python ${./global-feature-notice.py} "''${KIRO_HOME:-$HOME/.kiro}" \
                    ${lib.escapeShellArg name} ${lib.escapeShellArg "chat.${setting}"}
                '')
              featureSettingImplications);
          })
          (lib.mkIf cfg.cli.usageTracking.enable {
            ai.kiro.services.kiro-usage = usageTracking.service cfg.cli.usageTracking;
          })
          {
            assertions =
              mkAssertions cfg
              ++ [
                {
                  assertion = !(hasAdditionalDirectories cfg) || rootsFileReadable;
                  message =
                    "${additionalDirectoriesOption}: "
                    + (
                      if isHm
                      then "KIRO_HOME must match the Home Manager ai.kiro.configDir delivery directory."
                      else "devenv must deliver the project settings under ai.kiro.configDir = ${defaultConfigDir}."
                    );
                }
              ]
              ++ usageTracking.assertions cfg (mergedEnvironmentVariables // launcherEnvironmentDefaults)
              ++ mkAgentFormatAssertions nativeAgentPlans
              ++ lib.optionals (!isHm) (mkDevenvWorkspaceSettingsAssertions cfg);
          }
          (lib.optionalAttrs (options ? warnings) {
            warnings =
              packageWarnings
              ++ hookWarnings
              ++ (openKeys.inspect {
                known = nativeSettingsKnown;
                value = flatSettings;
                optionPath = ["ai" "kiro" "cli" "native" "settings"];
                allowed = cfg.cli.allowUnrecognizedSettings;
                allowOptionPath = ["ai" "kiro" "cli" "allowUnrecognizedSettings"];
              }).warnings;
          })
          {
            ai.kiro._generatedFiles = lib.mkMerge [
              {
                # Every key Kiro writes into cli.json is configuration (model,
                # effort, toggles, UI preferences), so the file is Nix's
                # whole. Its writers rename a temporary over the path, which
                # replaces a symlink or a 0444 file alike; a copy is restored
                # at the next run, where a symlink would block Home Manager's
                # link check or be skipped by devenv. Flattening stops at each
                # known dotted key, preserving object-valued keys. Home Manager
                # always owns the user-global file; devenv takes the project
                # file only when something is declared.
                "${settingsDir}/cli.json" = lib.mkIf (isHm || flatSettings != {}) {
                  content.value = flatSettings;
                  format = "json";
                  method = "ro";
                  surface = "settings";
                };
                # Kiro's engine only reads mcp.json; `kiro-cli mcp add` and hand
                # edits are its writers. Same ownership rule as cli.json. A URL
                # secret keeps the file owner-only.
                "${settingsDir}/mcp.json" = lib.mkIf (isHm || kiroSecrets.servers != {}) {
                  content.run = mcpRender;
                  format = "json";
                  method = "ro";
                  mode =
                    if hasUrlSecret
                    then "0400"
                    else "0444";
                  surface = "mcpServers";
                };
              }
              # Kiro v3's hook scan keeps only entry.isFile() (Kiro#9787), so
              # hooks need real copies. The engine claims individual files;
              # unrelated hand-placed hooks survive, including at N→0.
              # Filter unsafe names so mkAssertions retains the option-level
              # diagnostic before the final file map validates its paths.
              (lib.mapAttrs' (name: unit:
                lib.nameValuePair "${hookTargetDir cfg}/${name}" {
                  content =
                    if unit ? store
                    then {source = unit.store;}
                    else {inherit (unit) text;};
                  format = "json";
                  method = "ro";
                  surface = "hooks";
                }) (lib.filterAttrs (name: _unit: hookNameSafe name) (mkHookUnits cfg)))
              (helpers.mkSkillFiles {
                inherit (cfg) configDir;
                skills = mergedSkills;
              })
              {
                # Kiro reads permissions from ~/.kiro only; trust answers
                # cannot replace this store link.
                "${settingsDir}/permissions.yaml" = lib.mkIf (permissionRules != []) {
                  content.source = (pkgs.formats.yaml {}).generate "kiro-permissions.yaml" {
                    rules = permissionRules;
                  };
                  format = "yaml";
                  surface = "settings";
                };
              }
              # Native records and raw files, one file each; `agentsDir`
              # children arrive here as raw entries. One attrset, so a raw
              # and a native entry at one key (an assertion rejects that)
              # yield one file definition rather than a merge conflict that
              # would hide the assertion.
              # Filter invalid Markdown records so the named format assertion
              # remains the sole error before the frontmatter emitter runs.
              (lib.mapAttrs' (nativeAgentEntry cfg.configDir) (validNativeAgentPlans nativeAgentPlans)
                // lib.mapAttrs' (rawAgentEntry cfg.configDir) rawAgents)
            ];
          }
        ]
        ++ steeringEmitters);
    installPackage = kiroInstallPackage;
    # Home Manager: steering for every unit. devenv: the shared AGENTS.md for
    # the context and the unscoped always-on rules, steering for the rest.
    contentTargets = {
      backend,
      cfg,
      mergedRules,
      ...
    }:
      if backend == "hm"
      then {
        context = contextSteeringPath cfg;
        rules = lib.mapAttrs (name: _rule: steeringPath cfg name) mergedRules;
      }
      else {
        context = cfg.context.filename;
        rules =
          lib.mapAttrs (name: rule:
            if isSharedRule name rule
            then cfg.context.filename
            else steeringPath cfg name)
          mergedRules;
      };
    migrationConfig = kiroMigrationConfig;
    # Only unscoped always-on rules; steering carries the rest.
    sharedAgentsMd = {
      cfg,
      mergedRules,
      ...
    }: {
      key = cfg.context.filename;
      rules = lib.mapAttrs (_name: aiCommon.readContent) (lib.filterAttrs isSharedRule mergedRules);
    };
  }
