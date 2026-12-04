# `ai.settings.inference` → Claude Code: point Claude at the selected proxy through its
# settings files and, where a lowering needs it, launcher flags.
#
# The resolved endpoint (see lib/ai/inference/default.nix) runs the lowering of its
# backend, which alone decides what Claude gets: `settings` land in
# `native.settings` at default priority, so the settings.json each backend
# already writes (user on Home Manager, project on devenv) carries them and a
# consumer's own value for a leaf wins; optional `launcherFlags` reach the
# managed launcher. Resolved compaction windows add per-model settings and
# diagnostics independently of the endpoint.
#
# CLIProxyAPI builds `/model` picker rows from API-key routes' declared models
# and OAuth routes' pickerModels. Backend delivery and its rationale are in
# dev/fragments/ai-inference/ai-inference-runtimes.md.
{
  lib,
  pkgs,
}: let
  keyHelper = import ../../../lib/ai/inference/key-helper.nix {inherit lib pkgs;};
  inferenceLib = import ../../../lib/ai/inference {inherit lib;};
  # Each lowering takes a request with the module backend (`hm` or `devenv`)
  # and the resolved proxy.
  lowerings.cliproxyapi = {
    backend,
    resolvedInference,
  }: let
    inherit (resolvedInference) credentials key url;
    helper = keyHelper {
      inherit key;
      option = "ai.claude.settings.inference.key";
    };
    # The picker shows each raw id once. Route order chooses its description
    # because several granted credentials can serve the same request.
    rows =
      lib.foldl' (listed: row:
        if lib.any (known: known.model == row.model) listed
        then listed
        else listed ++ [row])
      []
      (lib.concatMap (credential:
        map (model: {
          description = "${credential.name} through CLIProxyAPI";
          inherit model;
        })
        (credential.models ++ (credential.pickerModels or [])))
      credentials);
    # toFile: the rows hold no store paths, and evaluation can read it back.
    picker = builtins.toFile "claude-inference-model-picker.json" (builtins.toJSON {modelPicker.options = rows;});
  in {
    modelPickerOptions = rows;
    # Claude reads and caches this descriptor before applying settings env.
    # A settings-only blank therefore still leaks its key to the proxy.
    # devenv's picker rows travel as `--settings`, the one non-user scope a
    # project can reach; they replace any user `modelPicker` in that session,
    # since the highest scope that defines it wins outright.
    launcherFlags =
      ["--unset CLAUDE_CODE_API_KEY_FILE_DESCRIPTOR"]
      ++ lib.optional (backend == "devenv" && rows != []) "--add-flags ${lib.escapeShellArg "--settings ${picker}"}";
    # Settings env overrides inherited API keys, bearer tokens and custom
    # headers, so a lower-scope credential cannot accompany the reference
    # resolved by apiKeyHelper, and inherited Bedrock, Vertex or Foundry
    # switches, which would send model traffic past the proxy. Without a
    # proxy, nonessential traffic reaches api.anthropic.com directly; the
    # proxy-scoped quiet default stops it.
    settings =
      {
        apiKeyHelper = lib.escapeShellArg (lib.getExe helper);
        disableClaudeAiConnectors = true;
        env = {
          ANTHROPIC_API_KEY = "";
          ANTHROPIC_AUTH_TOKEN = "";
          ANTHROPIC_BASE_URL = url;
          ANTHROPIC_CUSTOM_HEADERS = "";
          CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC = "1";
          CLAUDE_CODE_USE_BEDROCK = "";
          CLAUDE_CODE_USE_FOUNDRY = "";
          CLAUDE_CODE_USE_VERTEX = "";
        };
      }
      // lib.optionalAttrs (backend == "hm" && rows != []) {modelPicker.options = rows;};
  };

  forLowerings = lowerings: let
    inferenceLowering = inferenceLib.forRuntime "claude" lowerings;
    launcherFlags = {
      backend,
      resolvedInference,
    } @ request:
      (inferenceLowering.lower (builtins.seq backend (builtins.seq resolvedInference request))).launcherFlags or [];
    # Module and manual callers get leaf defaults and warnings together, so a
    # window below Claude's minimum is reported instead of rounded up.
    delivery = {
      backend,
      resolvedInference,
      resolvedCompaction ? inferenceLib.resolveCompaction {policy = {};},
    }: let
      # Claude Code 2.1.332 describes the floor in its bundled modelSettings schema.
      minimumWindow = 100000;
      proxy = inferenceLowering.lower {inherit backend resolvedInference;};
      representable = lib.filterAttrs (_: window: window >= minimumWindow) resolvedCompaction.windows;
      settings = lib.recursiveUpdate (proxy.settings or {}) (lib.optionalAttrs (representable != {}) {
        modelSettings = lib.mapAttrs (_: window: {autoCompactWindow = window;}) representable;
      });
    in {
      config.ai.claude.native.settings = lib.mapAttrsRecursive (_: lib.mkDefault) settings;
      warnings =
        resolvedCompaction.warnings
        ++ lib.mapAttrsToList (id: window: "Claude cannot apply the compaction window ${toString window} for `${id}`: its minimum is ${toString minimumWindow} tokens.")
        (removeAttrs resolvedCompaction.windows (builtins.attrNames representable));
    };
  in {
    inherit (inferenceLowering) assertions;
    # Consumers of the published picker ids use the lowering's evaluated rows.
    modelPickerOptions = request: (inferenceLowering.lower request).modelPickerOptions or [];
    inherit delivery launcherFlags;
  };
in
  forLowerings lowerings
  // {
    # Checks give a test-only backend its own lowering beside CLIProxyAPI's.
    withLowerings = extra: forLowerings (lowerings // extra);
  }
