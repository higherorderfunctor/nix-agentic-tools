{
  harness,
  lib,
  pkgs,
  ...
}: let
  inherit (pkgs.ai.generic) python-stack;
  pacingPython = python-stack.withPackages (ps: [ps.hypothesis ps.pydantic]);
  inherit (import ./lib/usage-python.nix {inherit pkgs;}) routingTestPython usagePython;
  cases = import ./eval/cases.nix {inherit harness lib pkgs;};
  fixtures = pkgs.writeText "delegate-routing-cases.json" (builtins.toJSON cases);
in {
  checks = rec {
    # Handwritten saved captures and properties reject clipped pace and unreadable evidence.
    delegate-routing-allowance-ranking =
      pkgs.runCommand "delegate-routing-allowance-ranking" {
        nativeBuildInputs = [pacingPython];
      } ''
        set -euETo pipefail
        shopt -s inherit_errexit 2>/dev/null || :
        export HYPOTHESIS_STORAGE_DIRECTORY="$TMPDIR/hypothesis"
        python3 -I -B ${./checks/pacing}/test_allowance.py ${./scripts} ${./checks/pacing/ranking-cases}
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
        python3 -I -B ${./checks/usage/config}/test_config.py ${./scripts} ${lib.escapeShellArgs skills}
        touch "$out"
      '';
    # Validates every case and renders its fixture and launch plan with no
    # harness on PATH and no login: the suite's --dry-run, nothing launched.
    delegate-routing-eval-structure =
      pkgs.runCommand "delegate-routing-eval-structure" {
        nativeBuildInputs = [pkgs.git pkgs.python3];
        passthru = {inherit cases;};
      } ''
        set -euETo pipefail
        shopt -s inherit_errexit 2>/dev/null || :
        export HOME="$TMPDIR/home"
        python ${./eval}/test_suite.py
        python ${./eval}/suite.py --dry-run --fixtures ${fixtures} --out "$TMPDIR/suite" > "$TMPDIR/dry-run.log"
        touch "$out"
      '';
    delegate-routing-kiro-acpctl = let
      probe = ./probes/delegates/kiro;
      source = lib.fileset.toSource {
        root = probe;
        fileset = lib.fileset.unions [
          (probe + "/acpctl.py")
          (probe + "/codex-side/driver.py")
          (probe + "/test_acpctl.py")
          (probe + "/test_codex_driver.py")
        ];
      };
    in
      pkgs.runCommand "delegate-routing-kiro-acpctl" {
        nativeBuildInputs = [pkgs.python3];
      } ''
        set -euETo pipefail
        shopt -s inherit_errexit 2>/dev/null || :
        python3 -I -B ${source}/test_acpctl.py
        python3 -I -B ${source}/test_codex_driver.py
        touch "$out"
      '';
    # Saved captures retain routes and measured allowance when another component fails.
    delegate-routing-observation-normalize =
      pkgs.runCommand "delegate-routing-observation-normalize" {
        nativeBuildInputs = [pacingPython];
      } ''
        set -euETo pipefail
        shopt -s inherit_errexit 2>/dev/null || :
        export HYPOTHESIS_STORAGE_DIRECTORY="$TMPDIR/hypothesis"
        python3 -I -B ${./checks/pacing}/run_cases.py ${./scripts} ${./checks/pacing/cases}
        touch "$out"
      '';
    # Extracted-data property: rejects missing or duplicate fit ownership,
    # routed models without a maker, including models previously hidden by
    # fixed prefix exclusions, and presets that match no pinned catalog model.
    delegate-routing-opencode-go-presets = let
      inherit (import ./lib/opencode-go.nix {inherit lib;}) drift unmatchedPresets;
      failures = drift ++ unmatchedPresets;
    in
      harness.mkTest "delegate-routing-opencode-go-presets" (
        failures == [] || throw "delegate-routing opencode-go presets drift from the pinned catalog: ${lib.concatStringsSep "; " failures}"
      );
    # Synthetic properties: ignored scope, case-insensitive matching, and
    # ambiguous, incomplete or maker-less routing are distinct failures. A
    # case's `refusals` names the result list it reads; it defaults to drift.
    delegate-routing-opencode-go-scope = let
      fit = {
        avoidFor = "unverified output";
        defaultEffort = null;
        effort = "no effort pin";
        match = "fixture-*";
        useFor = "bounded fixture tasks";
      };
      check = args: import ./lib/opencode-go.nix ({inherit lib;} // args);
      fixture = {
        guidance.example.test = fit;
        modelIdentities.fixture-model.maker = "fixture-maker";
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
        preset-matching-an-excluded-model-is-not-reported = {
          input = {
            activeExclusionPrefixes = ["fixture-"];
            guidance.opencode-go.go-live = fit;
            modelIds = ["fixture-model"];
          };
          expected = [];
          refusals = "unmatchedPresets";
        };
        preset-matching-no-model-is-reported = {
          input = {
            guidance.opencode-go = {
              go-gone = fit // {match = "gone-*";};
              go-live = fit;
            };
            modelIds = ["fixture-model"];
          };
          expected = ["preset `opencode-go.go-gone` matches no catalog model"];
          refusals = "unmatchedPresets";
        };
        routed-model-without-maker-is-reported = {
          input = fixture // {modelIdentities.fixture-model.maker = null;};
          expected = ["catalog model `fixture-model` is routed by a preset but has no maker"];
        };
        routed-model-without-identity-is-reported = {
          input = fixture // {modelIdentities = {};};
          expected = ["catalog model `fixture-model` is routed by a preset but has no maker"];
        };
        guidance-exclusion-keeps-the-maker-refusal = {
          input =
            fixture
            // {
              activeExclusionPrefixes = ["fixture-"];
              modelIdentities.fixture-model.maker = null;
            };
          expected = ["catalog model `fixture-model` is routed by a preset but has no maker"];
        };
      };
    in
      harness.mkTest "delegate-routing-opencode-go-scope" (
        lib.all (name:
          (check cases.${name}.input).${cases.${name}.refusals or "drift"}
          == cases.${name}.expected
          || throw "delegate-routing opencode-go scope case `${name}` failed") (builtins.attrNames cases)
      );
    delegate-routing-plan-runtime =
      pkgs.runCommand "delegate-routing-plan-runtime" {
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
