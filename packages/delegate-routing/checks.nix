{
  harness,
  lib,
  pkgs,
  ...
}: let
  inherit (import ./lib/usage-python.nix {inherit pkgs;}) routingTestPython usagePython;
  cases = import ./eval/cases.nix {inherit harness lib pkgs;};
  fixtures = pkgs.writeText "delegate-routing-cases.json" (builtins.toJSON cases);
  gptEnvelope = ../chatgpt-codex/checks/usage/expected-envelope.json;
  savedWindows = ./checks/pacing/ranking-cases/window-models;
  # Synthetic window Readers and a picker that record any live execution.
  replaySkill = let
    content = pkgs.delegate-routing-content;
    usage = {
      runtime = "codex";
      technique = "replay-reader";
    };
    meter = layer: window: {inherit layer window;};
    main = meter "main";
    weekly = main "7d" // {baseline = true;};
    mainReader = readerPool: models: meters: {
      inherit meters models readerPool;
      layers = ["main"];
    };
    supplement = {
      layers = ["supplement"];
      meters."7d" = meter "supplement" "7d";
      models.fable-fast = ["fable"];
      readerPool = "claude";
    };
    readers = {
      # Parent and nested limits bind differently per model.
      claude = {
        layers = ["held-resets" "subscription"];
        meters = {
          "7d" = meter "subscription" "7d" // {baseline = true;};
          "7d:fable" = meter "subscription" "7d:fable" // {models = ["fable-fast" "fable-limited"];};
        };
        models = {
          fable-fast = ["fable"];
          fable-limited = ["claude-fable"];
          zz-standard = ["standard"];
        };
        readerPool = "claude";
      };
      # The December baseline is monthly, not weekly.
      go = mainReader "opencode-go" {go = ["go-z" "go-december"];} {
        "5h" = main "5h";
        monthly = main "monthly" // {baseline = true;};
      };
      # A full but expired window is unknown; no capture is a separate case.
      idle = mainReader "idle" {
        idle = ["idle"];
        zz-idle = ["idle-alias"];
      } {"7d" = weekly;};
      missing = mainReader "missing" {
        aa-missing = ["missing-alias"];
        missing = ["missing"];
      } {"7d" = weekly;};
      # Two credentials offer one layer; add it only once.
      top-up = supplement;
      top-up-copy = supplement;
      # The slower meter wins and an unread layer stays visible.
      zai =
        (mainReader "zhipuai" {
            aa-glm = ["a-glm-alias" "aa-glm"];
            glm = ["glm"];
          } {
            "5h" = main "5h";
            "7d" = weekly;
            daily = meter "unread" "daily";
          })
        // {layers = ["main" "unread"];};
      # A proven zero settles the minimum even without the 5-hour meter.
      zero = mainReader "zero" {tripwire = ["tripwire"];} {
        "5h" = main "5h";
        "7d" = weekly;
      };
    };
  in
    content.mkSkill {
      inherit (usage) runtime;
      catalog.models.tripwire = {
        maker = "zero";
        source = ["synthetic replay picker"];
      };
      cpaRoutes.codex = lib.concatLists (lib.mapAttrsToList (credential: reader:
        lib.concatLists (lib.mapAttrsToList (id:
          map (model: {
            inherit credential id model;
            instance = "test";
            maker = reader.readerPool;
          }))
        reader.models))
      readers);
      credentialUsage = lib.mapAttrs' (name: reader:
        lib.nameValuePair "test/${name}" ((removeAttrs reader ["models"]) // {inherit usage;}))
      readers;
      families =
        content.families
        // {
          fixture.tripwire = {
            example.codex = "tripwire";
            match = "tripwire";
            tier = "strong";
            useFor = "replay tripwire";
          };
        };
      models = content.models // {codex = [{families = ["tripwire"];}];};
      picker.entries = [
        {
          effort = "medium";
          model = "tripwire";
          technique = "codex exec";
        }
      ];
      pools.trap = {inherit usage;};
      techniques = lib.recursiveUpdate content.techniques {
        codex = {
          "codex exec".pickerCommand = {
            command = ''
              printf 'picker\n' >> "$REPLAY_TRIPWIRE"
              printf '%s' '${builtins.toJSON {
                schemaVersion = 1;
                decisions = [
                  {
                    decision = "keep";
                    family = "tripwire";
                    reason = "fixture";
                    role = "writer";
                  }
                ];
              }}' > <output-file>
            '';
            resumeCommand = null;
            sessionIdSource = null;
          };
          replay-reader = {
            command = ''
              printf 'reader\n' >> "$REPLAY_TRIPWIRE"
              printf '%s' '{"account":{"auth_index":null,"name":null,"plan":null},"balances":[],"bonuses":[],"pool":"trap","windows":{}}'
            '';
            kind = "usage";
          };
        };
      };
    };
in {
  checks = rec {
    # Replay must rank the saved windows without executing the live Reader or picker.
    delegate-routing-allowance-ranking = let
      helper = pkgs.delegate-routing-content.mkPlanHelper replaySkill.manifest;
    in
      pkgs.runCommand "delegate-routing-allowance-ranking" {
        nativeBuildInputs = [usagePython];
      } ''
        set -euETo pipefail
        shopt -s inherit_errexit 2>/dev/null || :
        python3 -I -B ${./checks/pacing}/test_allowance.py ${lib.getExe helper} ${savedWindows} ${./scripts} ${replaySkill.manifest}
        touch "$out"
      '';
    delegate-routing-cpa-routes = let
      skills = import ./checks/catalog-routes.nix {inherit harness lib;};
    in
      pkgs.runCommand "delegate-routing-cpa-routes" {
        nativeBuildInputs = [usagePython];
      } ''
        set -euETo pipefail
        shopt -s inherit_errexit 2>/dev/null || :
        python3 -I -B ${./checks/usage/config}/test_config.py ${./scripts} ${gptEnvelope} ${lib.escapeShellArgs skills}
        touch "$out"
      '';
    # Validates every case and renders its fixture and launch plan with no
    # harness on PATH and no login: the suite's --dry-run, nothing launched.
    delegate-routing-eval-structure =
      pkgs.runCommand "delegate-routing-eval-structure" {
        nativeBuildInputs = [pkgs.diffutils pkgs.git pkgs.python3];
        passthru = {inherit cases;};
      } ''
        set -euETo pipefail
        shopt -s inherit_errexit 2>/dev/null || :
        export HOME="$TMPDIR/home"
        python ${./eval}/test_suite.py
        # Templated Kiro probe configs must stay byte-identical to their committed paths.
        python ${./probes/delegates/kiro}/rules.py --check > "$TMPDIR/kiro-rules.log"
        python ${./eval}/suite.py --dry-run --fixtures ${fixtures} --out "$TMPDIR/suite" > "$TMPDIR/dry-run.log"
        touch "$out"
      '';
    # Reject mislabeled captures, false observation times and invalid meter bindings.
    delegate-routing-observation-normalize =
      pkgs.runCommand "delegate-routing-observation-normalize" {
        nativeBuildInputs = [usagePython];
      } ''
        set -euETo pipefail
        shopt -s inherit_errexit 2>/dev/null || :
        python3 -I -B ${./checks/pacing}/run_cases.py ${./scripts} ${gptEnvelope} ${../cliproxyapi/checks/usage/expected-output.json} ${replaySkill.manifest}
        touch "$out"
      '';
    # Extracted-data property: rejects missing or duplicate fit ownership,
    # including models previously hidden by fixed prefix exclusions.
    delegate-routing-opencode-go-presets = let
      inherit (import ./lib/opencode-go.nix {inherit lib;}) drift;
    in
      harness.mkTest "delegate-routing-opencode-go-presets" (
        drift == [] || throw "delegate-routing opencode-go presets drift from the pinned catalog: ${lib.concatStringsSep "; " drift}"
      );
    # Synthetic properties: ignored scope, case-insensitive matching, and
    # ambiguous or incomplete guidance are distinct failures.
    delegate-routing-opencode-go-scope = let
      fit = {
        avoidFor = "unverified output";
        defaultEffort = null;
        effort = "no effort pin";
        match = "fixture-*";
        useFor = "bounded fixture tasks";
      };
      check = args: (import ./lib/opencode-go.nix ({inherit lib;} // args)).drift;
      fixture = {
        guidance.example.test = fit;
        modelIds = ["fixture-model"];
      };
      cases = {
        default-scope-keeps-all-models = {
          input.modelIds = ["claude-future" "glm-future" "gpt-future"];
          expected = [
            "catalog model `claude-future` matches no preset"
            "catalog model `glm-future` matches no preset"
            "catalog model `gpt-future` matches no preset"
          ];
        };
        exclusions-match-case-insensitively = {
          input =
            fixture
            // {
              activeExclusionPrefixes = ["OTHER-"];
              modelIds = ["fixture-model" "other-model"];
            };
          expected = [];
        };
        exclusions-preserve-unmatched-coverage = {
          input =
            fixture
            // {
              activeExclusionPrefixes = ["other-"];
              modelIds = ["fixture-model" "new-model" "other-model"];
            };
          expected = ["catalog model `new-model` matches no preset"];
        };
        incomplete-guidance-is-reported = {
          input = fixture // {guidance.example.test = fit // {useFor = "";};};
          expected = ["catalog model `fixture-model` lacks fit guidance"];
        };
        overlapping-presets-are-reported = {
          input =
            fixture
            // {
              guidance.example = {
                duplicate = fit;
                test = fit;
              };
            };
          expected = ["catalog model `fixture-model` matches several presets: example.duplicate, example.test"];
        };
      };
    in
      harness.mkTest "delegate-routing-opencode-go-scope" (
        lib.all (name:
          check cases.${name}.input
          == cases.${name}.expected
          || throw "delegate-routing opencode-go scope case `${name}` failed") (builtins.attrNames cases)
      );
    delegate-routing-plan-runtime = let
      content = pkgs.delegate-routing-content;
      labels = {
        custom = "codex";
        explicit = "gpt";
        legacy = "codex";
        unrelated = "another-reader";
      };
      skill = content.mkSkill {
        runtime = "codex";
        picker.entries = [];
        techniques = lib.recursiveUpdate content.techniques {
          codex.custom = {
            kind = "usage";
            command = "custom-reader";
          };
        };
        cpaRoutes.codex = map (credential: {
          inherit credential;
          instance = "fixture";
          id = "gpt-6.1-sol";
          maker = "openai";
          model = "gpt-6.1-sol";
        }) (lib.attrNames labels);
        credentialUsage = lib.mapAttrs' (name: readerPool:
          lib.nameValuePair "fixture/${name}" {
            inherit readerPool;
            layers = ["subscription"];
            meters.weekly = {
              baseline = name == "explicit";
              layer = "subscription";
              window = "7d";
            };
            usage = {
              runtime = "codex";
              technique =
                if name == "custom"
                then "custom"
                else "usage";
            };
          })
        labels;
      };
    in
      pkgs.runCommand "delegate-routing-plan-runtime" {
        GPT_READER_ENVELOPE = gptEnvelope;
        GPT_READER_MANIFEST = skill.manifest;
        nativeBuildInputs = [pkgs.bash routingTestPython];
      } ''
        set -euETo pipefail
        shopt -s inherit_errexit 2>/dev/null || :
        python3 ${./checks/routing-plan-runtime.py} ${./scripts}/delegate-routing-plan.py ${./checks/fixtures/routing-readers.json} ${./checks/fixtures/codex-models-cache.json}
        touch "$out"
      '';
    delegate-routing-usage-runtime =
      pkgs.runCommand "delegate-routing-usage-runtime" {
        nativeBuildInputs = [pkgs.bash pkgs.coreutils pkgs.curl pkgs.jq pkgs.python3];
      } ''
        set -euETo pipefail
        shopt -s inherit_errexit 2>/dev/null || :
        python ${./checks/usage-runtime.py} ${./scripts}
        touch "$out"
      '';
    delegate-routing-usage-types =
      pkgs.runCommand "delegate-routing-usage-types" {
        nativeBuildInputs = [pkgs.pyright usagePython];
        inherit delegate-routing-allowance-ranking delegate-routing-observation-normalize;
      } ''
        set -euETo pipefail
        shopt -s inherit_errexit 2>/dev/null || :
        pyright --project ${./scripts} --pythonpath "$(command -v python3)"
        touch "$out"
      '';
  };
  imports = [./checks/module-eval.nix ./checks/reminder-runtime.nix ./checks/workflow-resume-runtime.nix];
  testing.moduleProbes = [
    {
      ai = {
        # The provenance helpers enable every runtime, and delegate-routing
        # asserts each enabled one selects a family. These selections only
        # keep the probe config valid.
        programs.delegate-routing = {
          enable = true;
          runtimes = {
            kimchi.models = [{vendors = ["anthropic"];}];
            kiro.models = [{vendors = ["anthropic"];}];
          };
        };
      };
    }
  ];
}
