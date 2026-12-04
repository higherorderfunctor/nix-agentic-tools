# `ai.settings.inference` for Codex: both backends use the shared redact reader through
# command-backed provider auth, preserve provider precedence, and warn on compaction.
{
  harness,
  lib,
  pkgs,
  ...
}: let
  inherit (harness) checkRows evalDevenv evalHm mkTest;
  redact = import ../../../lib/redact {inherit lib;};
  keyFile = "/tmp/codex-proxy $(touch injected) ' key";
  command = lib.getExe (import ../../../lib/strict-shell-application.nix pkgs {
    name = "codex-proxy-test-command";
    text = ''
      printf '%s' "$CODEX_PROXY_TEST_VALUE"
      exit "$CODEX_PROXY_TEST_STATUS"
    '';
  });
  keys = {
    command = redact.command command;
    concat = redact.concat ["prefix-\"'$HOME$(touch injected)`" (redact.file keyFile) "-suffix"];
    file = redact.file keyFile;
  };
  backends = {
    devenv = evalDevenv;
    hm = evalHm;
  };
  hmOrigin = "http://127.0.0.1:8317";
  devenvOrigin = "http://127.0.0.1:8318";
  failedMessages = result: map (a: a.message) (builtins.filter (a: !a.assertion) result.config.assertions);
  renderedSettings = result: result.config.ai.codex.files.".codex/config.toml".content.value;
  hmWith = proxy:
    evalHm {
      ai = {
        codex.enable = true;
        settings.inference = proxy;
      };
    };
  hmEndpoint = key:
    hmWith {
      url = hmOrigin;
      inherit key;
    };
  deliveredHmConfig = result: result.config.home.file.".codex/config.toml".source;
  hmOverride = evalHm {
    ai = {
      codex = {
        enable = true;
        settings.inference = {
          url = devenvOrigin;
          key = keys.command;
        };
      };
      settings.inference = {
        url = hmOrigin;
        key = keys.file;
      };
    };
  };
  devenvWith = ai:
    evalDevenv {
      ai = lib.recursiveUpdate {codex.enable = true;} ai;
    };
  launcher = key: "${lib.head
    (devenvWith {
      settings.inference = {
        url = devenvOrigin;
        inherit key;
      };
    }).config.packages}/bin/codex";
in {
  checks =
    {
      module-codex-inference-availability-nux = mkTest "codex-inference-availability-nux" (
        lib.all (
          backend: let
            eval = backends.${backend};
            evaluate = settings: proxy:
              eval {
                ai = {
                  codex = {
                    enable = true;
                    native.settings = settings;
                  };
                  settings.inference = proxy;
                };
              };
            proxy = {
              url = hmOrigin;
              key = keys.file;
            };
            selected = evaluate {} proxy;
            unselected = evaluate {} {};
            overridden = evaluate {tui.model_availability_nux."gpt-6.1-sol" = 0;} proxy;
          in
            checkRows "Codex availability tooltip (${backend})" {
              "consumer count does not override the proxy default" = overridden.config.ai.codex.native.settings.tui.model_availability_nux."gpt-6.1-sol" == 0;
              "proxy count leaks into an unselected runtime" = !(unselected.config.ai.codex.native.settings.tui or {} ? model_availability_nux);
              "selected proxy leaves the availability tooltip enabled" = selected.config.ai.codex.native.settings.tui.model_availability_nux."gpt-6.1-sol" == 4;
            }
        ) (builtins.attrNames backends)
      );

      module-codex-inference-compaction = mkTest "codex-inference-compaction" (
        lib.all (backend: let
          launcherDrv = {config, ...}:
            (lib.findFirst (pkg: lib.getName pkg == "chatgpt-codex-wrapped") (throw "Codex launcher missing")
              (config.home.packages or config.packages)).drvPath;
          evaluate = endpointConfig: compaction:
            backends.${backend} (lib.recursiveUpdate endpointConfig {
              ai = {
                codex.enable = true;
                codex.native.settings.model = "model-a";
                settings.inference.compaction = compaction;
              };
            });
          selectedEndpoint.ai = {
            cliproxyapi.instances.main = {
              clientKeys.main.key = keys.file;
              clientKeys.main.routes = lib.singleton {credential = "upstream";};
              credentials.upstream.apiKey = {
                apis.responses.base-url = devenvOrigin;
                key = keys.file;
                models = ["model-a"];
              };
            };
            settings.inference.clientKey = "main";
            settings.inference.instance = "main";
          };
          parity = scope: endpointConfig: policy: let
            control = evaluate endpointConfig {};
            requested = evaluate endpointConfig policy;
            warnings = lib.filter (lib.hasPrefix "Codex cannot apply per-model compaction") requested.config.warnings;
          in
            checkRows "Codex ${backend} ${scope} compaction" {
              "compaction changes settings or launcher flags" = renderedSettings requested == renderedSettings control && launcherDrv requested == launcherDrv control;
              "the scope warning is missing, repeated, or omits an ID" = builtins.length warnings == 1 && lib.all (id: lib.hasInfix "`${id}`" (lib.head warnings)) (builtins.attrNames policy.models);
            };
          # gpt-6-luna is bundled, so Codex tunes it and the fallback leaves it alone.
          goEndpoint.ai = {
            catalog.vendors.opencode-go.models = ["deepseek-v4-pro" "gpt-6-luna"];
            cliproxyapi.instances.main = {
              clientKeys.main.key = keys.file;
              clientKeys.main.routes = map (api: {
                credential = "go";
                inherit api;
              }) ["chat" "responses"];
              credentials.go.apiKey.key = keys.file;
              credentials.go.vendor = "opencode-go";
            };
            settings.inference.clientKey = "main";
            settings.inference.instance = "main";
          };
          fallbackOnly = evaluate goEndpoint {
            fallback = {
              minContext = 1000000;
              window = 400000;
            };
          };
          quiet = evaluate goEndpoint {};
          rejected = evaluate (lib.recursiveUpdate selectedEndpoint {ai.claude.enable = true;}) {models."model-not-granted" = 400000;};
        in
          parity "single grant" selectedEndpoint {models."model-a" = 400000;}
          && parity "no endpoint" {} {models = lib.genAttrs ["model-a" "model-b"] (_: 400000);}
          && checkRows "${backend} fallback compaction" {
            "a bundled model is reported, the untuned route is silent, or settings change" =
              lib.filter (lib.hasPrefix "Codex cannot apply per-model compaction") fallbackOnly.config.warnings
              == ["Codex cannot apply per-model compaction for `deepseek-v4-pro`: Home Manager and devenv configure switchable sessions. For Claude Code, move this policy from ai.settings.inference.compaction to ai.claude.settings.inference.compaction."]
              && renderedSettings fallbackOnly == renderedSettings quiet
              && launcherDrv fallbackOnly == launcherDrv quiet;
          }
          && checkRows "${backend} resolver diagnostics" {
            "Claude or Codex drops the warning for an ID outside the grant" =
              lib.filter (lib.hasPrefix "Compaction for") rejected.config.warnings
              == lib.replicate 2
              "Compaction for `model-not-granted` was not applied: no selected route grants this model.";
          }) (builtins.attrNames backends)
      );

      # Project config cannot carry providers. The launcher supplies them as
      # session flags; only the availability tooltip default reaches project config.
      module-codex-inference-devenv-project-config = mkTest "codex-inference-devenv-project-config" (
        let
          url = devenvWith {
            settings.inference = {
              url = devenvOrigin;
              key = keys.file;
            };
          };
          unmanaged = devenvWith {
            codex.package = null;
            settings.inference = {
              url = devenvOrigin;
              key = keys.file;
            };
          };
        in
          checkRows "devenv Codex inference" {
            "a no-package launcher silently drops the selected provider" =
              builtins.any (lib.hasPrefix "ai.codex.settings.inference is selected but ai.codex.package is null") unmanaged.config.warnings;
            "a selected provider causes a module assertion" = failedMessages url == [];
          }
      );

      module-codex-inference-hm-provider = mkTest "codex-inference-hm-provider" (
        let
          file = hmEndpoint keys.file;
          settings = renderedSettings file;
          provider = settings.model_providers.ai-inference;
          userBase = evalHm {
            ai = {
              codex = {
                enable = true;
                native.settings.model_providers.ai-inference.base_url = "http://127.0.0.1:9999/v1";
              };
              settings.inference = {
                url = hmOrigin;
                key = keys.file;
              };
            };
          };
        in
          checkRows "Home Manager Codex inference" ({
              "a selected provider causes a module assertion" = failedMessages file == [];
              "file uses inline auth or a PATH-dependent helper" =
                builtins.attrNames provider.auth == ["command"] && lib.hasPrefix "/" provider.auth.command;
              "the generated provider uses the wrong protocol, endpoint, or built-in auth" =
                builtins.removeAttrs provider ["auth"]
                == {
                  base_url = "http://127.0.0.1:8317/v1";
                  name = "ai-inference";
                  requires_openai_auth = false;
                  wire_api = "responses";
                };
              "the proxy provider is not selected or another provider is generated" =
                settings.model_provider
                == "ai-inference"
                && builtins.attrNames settings.model_providers == ["ai-inference"];
              "unselected inference sets a provider" = !((renderedSettings (hmWith {})) ? model_provider);
              "user base URL is ignored or overriding it erases the rest of the provider" =
                (renderedSettings userBase).model_providers.ai-inference.base_url
                == "http://127.0.0.1:9999/v1"
                && (renderedSettings userBase).model_providers.ai-inference.wire_api == "responses";
            }
            # Linux checks this selection through real Codex requests below.
            // lib.optionalAttrs (!pkgs.stdenv.hostPlatform.isLinux) {
              "shared inference overrides the Home Manager runtime selection" =
                (renderedSettings hmOverride).model_providers.ai-inference.base_url == "http://127.0.0.1:8318/v1";
            })
      );
    }
    // lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
      chatgpt-codex-inference =
        pkgs.runCommand "chatgpt-codex-inference" {
          nativeBuildInputs = [pkgs.coreutils pkgs.python3];
          cases = pkgs.writeText "codex-proxy-cases.json" (builtins.toJSON {
            configs = lib.mapAttrs (_: key: deliveredHmConfig (hmEndpoint key)) keys;
            hmOverride = deliveredHmConfig hmOverride;
            launchers = lib.mapAttrs (_: launcher) keys;
          });
        } ''
          set -euETo pipefail
          shopt -s inherit_errexit 2>/dev/null || :
          python3 ${./inference-test.py} ${lib.escapeShellArgs [
            "${harness.aiStubs.chatgpt-codex}/bin/codex"
            keyFile
          ]} "$cases"
          echo PASS >"$out"
        '';
    };
}
