# Exercise the explicit-window resolver directly and through both runtime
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
  runtime = aiBase.app.mkRuntime {
    inherit pkgs;
    name = "testapp";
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
  routed = {
    catalog.vendors.opencode-go.models = ["deepseek-v4-pro" "hy3"];
    cliproxyapi.instances.main = {
      clientKeys.main.key = key;
      clientKeys.main.routes = [{credential = "go";}];
      credentials.go.apiKey.key = key;
      credentials.go.vendor = "opencode-go";
      enable = true;
    };
    settings.inference = {
      clientKey = "main";
      instance = "main";
      compaction.models = {
        deepseek-v4-pro = 180000;
        hy3 = 240000;
      };
    };
  };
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
      }) ["devenv" "hm"]
  );
}
