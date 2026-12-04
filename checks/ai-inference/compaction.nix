# Exercise the compaction resolver directly and through both runtime
# transforms, using real CPA grants to supply the Home Manager and devenv bounds.
{
  harness,
  lib,
  pkgs,
  ...
}: let
  inherit (harness) aiBase checkRows evalDevenvModules evalHmModules mkTest rejectsChange;
  inherit (import ../../lib/ai/inference {inherit lib;}) resolveCompaction;
  redact = import ../../lib/redact {inherit lib;};
  key = redact.file "/run/secrets/compaction-test-key";
  fallback = {
    minContext = 1000000;
    window = 400000;
  };
  runtime = aiBase.app.mkRuntime {
    inherit pkgs;
    name = "testapp";
    nativeCompactionModels = ["claude-haiku-5-5"];
    surfaceSupport.settings.fields = ["inference"];
    options.result = lib.mkOption {type = lib.types.raw;};
    config = args: {
      ai.testapp.result = args.resolvedCompaction // {endpoint = args.resolvedSettings.inference;};
    };
  };
  evaluate = backend: ai:
    {
      devenv = evalDevenvModules;
      hm = evalHmModules;
    }.${
      backend
    } [
      (aiBase.app.${backend + "Transform"} runtime)
      {config.ai = lib.recursiveUpdate {testapp.enable = true;} ai;}
    ];
  goRoutes = map (api: {
    credential = "go";
    inherit api;
  }) ["anthropic" "chat"];
  instance = {
    catalog.vendors.opencode-go.models = ["claude-haiku-5-5" "deepseek-v4-pro" "hy3"];
    cliproxyapi.instances.main = {
      clientKeys = {
        main = {
          inherit key;
          routes = goRoutes;
        };
        # The same 1M offer beside a route publishing no total.
        blocked = {
          key = redact.file "/run/secrets/compaction-test-blocked-key";
          routes = goRoutes ++ [{credential = "manual";}];
        };
      };
      credentials = {
        go = {
          apiKey.key = key;
          vendor = "opencode-go";
        };
        manual.apiKey = {
          apis.chat.base-url = "http://127.0.0.1:8318";
          inherit key;
          models = ["deepseek-v4-pro"];
        };
      };
      enable = true;
    };
  };
  selected = client: {
    clientKey = client;
    instance = "main";
  };
  routed =
    instance
    // {
      settings.inference =
        selected "main"
        // {
          compaction.models = {
            deepseek-v4-pro = 180000;
            hy3 = 240000;
          };
        };
    };
  auto = client: instance // {settings.inference = selected client // {compaction.fallback = fallback;};};
  result = evaluated: evaluated.config.ai.testapp.result;
  decide = routes:
    resolveCompaction {
      inherit routes;
      policy.models.hy3 = 210000;
    };
  offer = id: limits: {
    models = [id];
    modelLimits.${id} = limits;
  };
  known = offer "hy3" {context = 200000;};
  tighter = offer "hy3" {input = 190000;};
  unrelated = offer "other" {context = 100000;};
  open = {
    models = [];
    pickerModels = ["other"];
  };
  withFallback = routes: nativeCompactionModels:
    resolveCompaction {
      policy.fallback = fallback;
      inherit routes nativeCompactionModels;
    };
  large = offer "deepseek-v4-pro" {context = 1000000;};
  capped = offer "capped" {
    context = 1000000;
    input = 250000;
  };
  opaque = {
    name = "manual";
    models = ["deepseek-v4-pro"];
  };
  blocked = [
    "Fallback compaction does not cover `deepseek-v4-pro`: an eligible route (`manual`) publishes no total, so a qualifying window cannot be guaranteed."
  ];
in {
  checks.module-ai-inference-compaction = mkTest "ai-inference-compaction" (
    checkRows "pure compaction" {
      "a known total does not cap the window" = (decide [known]).windows == {hy3 = 200000;};
      "an open route is treated as closed by its picker suggestions" = (decide [open]).windows == {hy3 = 210000;};
      "route order or unrelated grants hide the tightest eligible bound" = lib.all (routes: (decide routes).windows == {hy3 = 190000;}) [[known unrelated open tighter] [tighter open unrelated known]];
      "the resolver accepts a selection in place of a policy" = rejectsChange (policy: (resolveCompaction {inherit policy;}).windows) {
        expected = {hy3 = 210000;};
        invalid.compaction.models.hy3 = 210000;
        valid.models.hy3 = 210000;
      };
      "the fallback needs an inclusive qualifying total and keeps the known input cap" =
        (withFallback [large capped known] []).windows
        == {
          capped = 250000;
          deepseek-v4-pro = 400000;
        };
      "an explicit window loses to the fallback, or the fallback overrides native tuning" =
        (resolveCompaction {
          policy.models."deepseek-v4-pro" = 300000;
          policy.fallback = fallback;
          routes = [large];
        }).windows
        == {deepseek-v4-pro = 300000;}
        && withFallback [large] ["deepseek-v4-pro"]
        == {
          warnings = [];
          windows = {};
        };
      "an opaque eligible route is ignored or blocks in one route order only" = lib.all (routes:
        withFallback routes []
        == {
          warnings = blocked;
          windows = {};
        }) [[large opaque] [opaque large]];
      "a small ID, a wholly unknown ID or an endpoint without a route inventory gets a fallback window or a warning" = lib.all (routes:
        withFallback routes []
        == {
          warnings = [];
          windows = {};
        }) [[opaque] [known opaque] [open] null];
    }
    && lib.all (backend: let
      eval = evaluate backend;
      switched = eval (routed
        // {
          testapp.settings.inference = {
            inherit key;
            url = "http://127.0.0.1:8318";
            compaction.models.hy3 = 215000;
          };
        });
      optedOut = result (eval (routed // {testapp.settings.inference.instance = null;}));
      policyOverride = eval {
        settings.inference.instance = "missing";
        testapp.settings.inference.compaction.models.hy3 = 215000;
      };
      inherited = result (eval (auto "main"));
      blockedClient = result (eval (auto "blocked"));
    in
      checkRows "${backend} compaction" {
        "a policy-only override repeats the inherited selection assertion" =
          map (assertion: assertion.message) (lib.filter (assertion: !assertion.assertion) policyOverride.config.assertions)
          == ["ai.settings.inference.instance names `missing`, which no proxy owner registers; registered instances: ."];
        "default policy selects an endpoint or emits a decision" =
          result (eval {})
          == {
            endpoint = null;
            warnings = [];
            windows = {};
          };
        "selected Go grant loses its measured input bound" =
          (result (eval routed)).windows
          == {
            deepseek-v4-pro = 180000;
            hy3 = 192000;
          };
        "opting out loses explicit windows or keeps proxy bounds" = optedOut.endpoint == null && optedOut.windows == routed.settings.inference.compaction.models;
        "switching to an external origin loses a sibling policy or retains old bounds" =
          (result switched).endpoint.url
          == "http://127.0.0.1:8318"
          && (result switched).windows
          == {
            deepseek-v4-pro = 180000;
            hy3 = 215000;
          };
        "the option accepts zero or refuses a positive token window" = rejectsChange (window: (eval {settings.inference.compaction.models.hy3 = window;}).config.ai.settings.inference.compaction.models.hy3) {
          valid = 1;
          invalid = 0;
          expected = 1;
        };
        "the fallback accepts zero, or refuses null" = rejectsChange (value: (eval {settings.inference.compaction.fallback = value;}).config.ai.settings.inference.compaction.fallback) {
          valid = fallback;
          invalid = {
            minContext = 0;
            window = 400000;
          };
          expected = fallback;
        };
        "the inherited fallback covers a small, native or output-subtracted model" =
          inherited.windows == {deepseek-v4-pro = 400000;} && inherited.warnings == [];
        "a runtime null cannot disable the inherited fallback or drops explicit windows" =
          (result (eval ((auto "main")
            // {
              testapp.settings.inference.compaction.fallback = null;
              testapp.settings.inference.compaction.models."deepseek-v4-pro" = 300000;
            }))).windows
          == {deepseek-v4-pro = 300000;};
        "an opaque eligible route is ignored, or its warning does not name it" =
          blockedClient.windows == {} && blockedClient.warnings == blocked;
      }) ["devenv" "hm"]
  );
}
