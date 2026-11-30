# `ai.airlock.instances` on both backends: service contract, claims, proxy
# registration, and what selecting an instance gives Claude
# through the shared network surface.
{
  harness,
  lib,
  pkgs,
  ...
}: let
  inherit (harness) checkRows claudeSettings evalDevenv evalHm launchdAgentRunsLauncher mkTest rejectsChange;
  evaluate = backend:
    if backend == "hm"
    then evalHm
    else evalDevenv;
  redact = import ../../../lib/redact {inherit lib;};
  empty = backend: (evaluate backend {}).config;
  enabled = backend:
    (
      evaluate backend {
        ai.airlock.instances.main = {};
      }
    )
    .config;
  # A distinct store object: the daemon's own closure already contains cacert.
  extraRoot = pkgs.runCommand "airlock-test-upstream.pem" {} ''
    set -euETo pipefail
    shopt -s inherit_errexit 2>/dev/null || :
    ${lib.getExe pkgs.openssl} x509 -in ${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt -out "$out"
  '';
  parent = intercepting:
    (
      if intercepting
      then "/home/tester"
      else "/build"
    )
    + "/airlock-service-parent";
  runtimeOptions = intercepting: {
    ai.airlock.instances.main = {
      port = 18439;
      stateDir = "${parent intercepting}/state";
      settings.interception = lib.optionalAttrs intercepting {
        destinations = ["example.test:443"];
        upstream_roots = "${extraRoot}";
      };
    };
  };
  runtime = backend: intercepting: (evaluate backend (runtimeOptions intercepting)).config;
  # Inspect the exact text handed to the script writer without building it at eval.
  script = backend: options: let
    eval =
      if backend == "hm"
      then harness.evalHmWithSpecialArgs
      else harness.evalDevenvWithSpecialArgs;
    capture = args:
      if args.name != "airlock-main"
      then pkgs.writeShellApplication args
      else {
        type = "derivation";
        outPath = args.text;
        meta.mainProgram = args.name;
      };
    result = eval {pkgs = pkgs // {writeShellApplication = capture;};} options;
  in
    builtins.head result.config.ai.services.airlock-main.command;
  # Compare all CA init and serve commands, including their order and arguments.
  commands = text:
    map (line: lib.last (lib.splitString "/bin/airlock " line))
    (lib.filter (line: lib.hasInfix " ca init" line || lib.hasInfix " serve" line || lib.hasPrefix "export AIRLOCK_HOME=" line) (lib.splitString "\n" text));
  serve = ''serve --config "$AIRLOCK_CONFIG"'';
  interceptingCommands = home: parentDir: [
    "export AIRLOCK_HOME=${home}"
    "ca init --instance main --create-home-under ${parentDir})\""
    serve
  ];
  trailingRoot = backend: let
    root = "/home/tester/state/";
    home = "/home/tester/state/airlock/main";
    rootOption =
      if backend == "hm"
      then ["xdg" "stateHome"]
      else ["devenv" "state"];
    options = lib.recursiveUpdate (runtimeOptions true) (lib.setAttrByPath rootOption root // {ai.airlock.instances.main.stateDir = home;});
  in
    commands (script backend options) == interceptingCommands home root;
  # Claude's own environment, which a selection must leave in place.
  nativeEnv = {
    ANTHROPIC_BASE_URL = "https://native.example.invalid";
  };
  # Airlock and Claude with its own native environment.
  claudeWith = backend: instance: extra:
    evaluate backend (lib.recursiveUpdate {
        ai = {
          airlock.instances.main = instance;
          claude = {
            enable = true;
            native.settings.env = nativeEnv;
          };
        };
      }
      extra);
  configuredClaude = backend: claudeWith backend {port = 8400;};
  failedAssertions = result:
    map (item: item.message)
    (builtins.filter (item: !item.assertion) result.config.assertions);
  noAirlockActivation = config:
    config.ai.airlock.activation
    == {}
    && !(builtins.any (name: lib.hasPrefix "airlock" name)
      (builtins.attrNames (config.home.activation or config.tasks)));
  serviceContract = backend: let
    config = enabled backend;
    entry = config.ai.services.airlock-main;
    native =
      if backend != "hm"
      then config.processes ? "airlock-main"
      else if pkgs.stdenv.hostPlatform.isLinux
      then config.systemd.user.services ? "airlock-main"
      else
        # Darwin: fails when airlock-main is missing from launchd or runs
        # something other than its launcher.
        launchdAgentRunsLauncher config "airlock-main";
  in
    config.ai.claims.service.airlock-main
    == ["airlock"]
    && config.ai.claims.port."8318" == ["airlock:airlock-main.ports.main"]
    && entry.environment == {}
    && entry.files
    == {
      config = {
        content = ''{"listen":{"host":"127.0.0.1","port":8318}}'';
        schema = ../packages/ai/airlock/config.schema.json;
        secrets = {};
        variable = "AIRLOCK_CONFIG";
      };
    }
    && native
    && noAirlockActivation config;
  portDerived = backend: let
    inherit (configuredClaude backend {}) config;
  in
    config.ai.services.airlock-main.files.config.content
    == ''{"listen":{"host":"127.0.0.1","port":8400}}''
    && config.ai.claims.port."8400" == ["airlock:airlock-main.ports.main"];
  # Read the launchers the native managers actually run, not the inner service command.
  launcher = backend: intercepting:
    if backend == "hm"
    then (runtime backend intercepting).systemd.user.services.airlock-main.Service.ExecStart
    else (runtime backend intercepting).processes.airlock-main.exec;
  registered = backend: let
    config = enabled backend;
  in
    config.ai.internal.proxyInstances.main
    == {
      enable = true;
      trust = null;
      http = "http://127.0.0.1:8318";
      https = "http://127.0.0.1:8318";
    }
    && config.ai.claims.proxy-instance.main == ["airlock"];
  # Declaring the default instance must not inject any proxy variables.
  unselectedUntouched = backend: let
    evaluated = claudeWith backend {} {};
    inherit (claudeSettings evaluated) env;
  in
    lib.intersectAttrs nativeEnv env
    == nativeEnv
    && !(env ? HTTP_PROXY || env ? HTTPS_PROXY || env ? NO_PROXY);
  external = "http://external.invalid:8080";
  origin = "http://127.0.0.1:8400";
  # Fixed proxy defaults from the configured instance, not from the registry.
  proxyDefaults = {
    http = origin;
    https = origin;
  };
  defaultEnv = {
    HTTP_PROXY = origin;
    HTTPS_PROXY = origin;
    NO_PROXY = "127.0.0.1,localhost,::1";
  };
  selectionCases = {
    "native HTTPS and bypass override generated defaults without dropping HTTP" = {
      env =
        defaultEnv
        // {
          HTTPS_PROXY = external;
          NO_PROXY = "native.example.invalid";
        };
      extra.ai = {
        claude.native.settings.env = {
          HTTPS_PROXY = external;
          NO_PROXY = "native.example.invalid";
        };
        proxy.instance = "main";
      };
      # Native HTTPS would hide an incorrect normalized origin in settings.
      proxy = proxyDefaults;
    };
    "root explicit HTTP does not replace the instance HTTPS default" = {
      env = defaultEnv // {HTTP_PROXY = external;};
      extra.ai.proxy = {
        http = external;
        instance = "main";
      };
    };
    "runtime selector works without a root selector" = {
      env = defaultEnv;
      extra.ai.claude.proxy.instance = "main";
    };
  };
  selectedCorrectly = backend: row: let
    evaluated = configuredClaude backend row.extra;
    settings = claudeSettings evaluated;
  in
    failedAssertions evaluated
    == []
    && (!(row ? proxy) || evaluated.config.ai.claude.normalized.proxy == row.proxy)
    && settings == lib.recursiveUpdate (claudeSettings (configuredClaude backend {})) {inherit (row) env;};
  # Exact assertion messages distinguish disabled registered instances from
  # unknown names. A root failure must not be repeated by an inheriting
  # runtime; a runtime's own selector must be checked even while disabled.
  rejectionCases = {
    "root disabled rejected with Claude enabled" = {
      enableClaude = true;
      extra.ai = {
        airlock.instances.main.enable = false;
        proxy.instance = "main";
      };
      message = "ai.proxy.instance names `main`, which is disabled; registered instances: main.";
    };
    "root unknown rejected with Claude disabled" = {
      extra.ai.proxy.instance = "missing";
      message = "ai.proxy.instance names `missing`, which is not registered; registered instances: main.";
    };
    "runtime disabled rejected with Claude disabled" = {
      extra.ai = {
        airlock.instances.main.enable = false;
        claude.proxy.instance = "main";
      };
      message = "ai.claude.proxy.instance names `main`, which is disabled; registered instances: main.";
    };
    "runtime unknown rejected with Claude disabled" = {
      extra.ai.claude.proxy.instance = "missing";
      message = "ai.claude.proxy.instance names `missing`, which is not registered; registered instances: main.";
    };
  };
  inferenceIndependent = backend: let
    evaluated = configuredClaude backend {
      ai = {
        cliproxyapi.instances.main = {
          clientKeys.main = {
            key = redact.file "/run/secrets/inference-key";
            routes = [{credential = "login";}];
          };
          credentials.login.oauth = {
            account = redact.file "/run/secrets/inference-account";
            vendor = "claude";
          };
        };
        proxy.instance = "main";
        settings.inference = {
          clientKey = "main";
          instance = "main";
        };
      };
    };
    inherit (evaluated) config;
  in
    failedAssertions evaluated
    == []
    && config.ai.claims.inference-instance.main == ["cliproxyapi"]
    && config.ai.claims.proxy-instance.main == ["airlock"]
    && config.ai.internal.inferenceInstances.main.url == "http://127.0.0.1:8317"
    && config.ai.internal.proxyInstances.main.https == origin
    && (claudeSettings evaluated).env.NO_PROXY == "127.0.0.1,localhost,::1";
  probe = pkgs.writeShellScriptBin "claude" ''
    set -euETo pipefail
    shopt -s inherit_errexit 2>/dev/null || :
    if [[ $1 == env ]]; then printf '%s\n' "''${NODE_EXTRA_CA_CERTS-unset}"; exit 0; fi
    if [[ $1 == jail ]]; then
      [[ ! -e "$2" && -s "$NODE_EXTRA_CA_CERTS" ]]
      exit 0
    fi
    printf '%s\n' "$$" "$NODE_EXTRA_CA_CERTS" "$1" >&9
    if [[ $1 == signal ]]; then kill -TERM "$$"; fi
    exit 42
  '';
  client = backend: extra:
    evaluate backend (lib.recursiveUpdate (runtimeOptions true) (lib.recursiveUpdate {
        ai.claude = {
          enable = true;
          package = probe;
        };
        ai.proxy.instance = "main";
      }
      extra));
  installed = evaluated: builtins.head (evaluated.config.home.packages or evaluated.config.packages);
  nativeCa = pkgs.writeText "native-ca.pem" "native-root";
  overrides = [
    {
      ai.claude.native.settings.env = {
        HTTP_PROXY = external;
        HTTPS_PROXY = external;
      };
    }
    {
      ai.claude.proxy = {
        http = external;
        https = null;
      };
    }
  ];
  trustRows = backend: let
    delivers = extra: !((claudeSettings (client backend (lib.recursiveUpdate extra {ai.claude.native.settings.env.NODE_EXTRA_CA_CERTS = "native";}))).env ? NODE_EXTRA_CA_CERTS);
  in
    {
      "a config-only client warns and retains native trust settings" = let
        evaluated = client backend {
          ai.claude = {
            package = null;
            native.settings.env.NODE_EXTRA_CA_CERTS = "native";
          };
        };
      in
        builtins.any (lib.hasInfix "no managed launcher can deliver") evaluated.config.warnings && (claudeSettings evaluated).env.NODE_EXTRA_CA_CERTS == "native";
      "native CA delivered at startup cannot overwrite the bundle later" = !((claudeSettings (client backend {ai.claude.native.settings.env.NODE_EXTRA_CA_CERTS = "native";})).env ? NODE_EXTRA_CA_CERTS);
      "unsupported consumers warn about trust separately from routing" = builtins.any (lib.hasInfix "codex does not deliver") (client backend {ai.codex.enable = true;}).config.warnings;
    }
    // lib.listToAttrs (lib.concatMap (field:
      map (value:
        lib.nameValuePair "trust survives ${field} = ${
          if value == null
          then "null"
          else value
        }" (delivers {ai.claude.proxy.${field} = value;})) [null external]) ["http" "https"]);
  conditions = backend:
    {
      "configured port produces the expected claim" = portDerived backend;
      "default instance produces the native service and claims, not activation" = serviceContract backend;
      "explicit state below a trailing-slash root initializes beneath that root" = trailingRoot backend;
      "inference and network instances with the same name remain independent" = inferenceIndependent backend;
      "instance is registered with both proxy origins and an Airlock claim" = registered backend;
      "interception initializes the configured home exactly once before serve" = commands (script backend (runtimeOptions true)) == interceptingCommands "${parent true}/state" (parent true);
      "interception renders the named CA, destinations and upstream roots" = let
        inherit ((runtime backend true).ai.services.airlock-main.files.config) content;
      in
        builtins.fromJSON (builtins.unsafeDiscardStringContext content)
        == {
          interception = {
            base = "${parent true}/state";
            destinations = ["example.test:443"];
            instance = "main";
            upstream_roots = toString extraRoot;
          };
          listen = {
            host = "127.0.0.1";
            port = 18439;
          };
        };
      "listen cannot disagree with the claimed port" = rejectsChange (listen: (evaluate backend {ai.airlock.instances.main.settings = {inherit listen;};}).config.ai.services.airlock-main.files.config.content) {
        valid = {
          host = "127.0.0.1";
          port = 8318;
        };
        invalid = {
          host = "127.0.0.1";
          port = 9999;
        };
        expected = ''{"listen":{"host":"127.0.0.1","port":8318}}'';
      };
      "no declaration creates no service or activation" = let
        config = empty backend;
      in
        !(builtins.any (name: lib.hasPrefix "airlock" name)
          (builtins.attrNames (config.ai.services or {})))
        && noAirlockActivation config;
      "plain launcher serves once without initializing a CA" = commands (script backend (runtimeOptions false)) == [serve];
      "unselected Claude stays free of proxy settings" = unselectedUntouched backend;
      "upstream roots accept a Nix path but not an untracked store string" = let
        read = roots: (evaluate backend {ai.airlock.instances.main.settings.interception.upstream_roots = roots;}).config.ai.airlock.instances.main.settings.interception.upstream_roots;
      in
        rejectsChange read {
          valid = ./airlock-instance-runtime.py;
          invalid = builtins.unsafeDiscardStringContext (toString extraRoot);
          expected = ./airlock-instance-runtime.py;
        };
      "upstream roots reject a host path that only borrows store context" = let
        read = roots: (evaluate backend {ai.airlock.instances.main.settings.interception.upstream_roots = roots;}).config.ai.airlock.instances.main.settings.interception.upstream_roots;
      in
        rejectsChange read {
          valid = ./airlock-instance-runtime.py;
          invalid = builtins.appendContext "/etc/ssl/certs/ca-certificates.crt" (builtins.getContext (toString extraRoot));
          expected = ./airlock-instance-runtime.py;
        };
    }
    // trustRows backend
    // lib.mapAttrs (_: selectedCorrectly backend) selectionCases
    // lib.mapAttrs (_: row: let
      evaluated = configuredClaude backend (lib.recursiveUpdate row.extra {ai.claude.enable = row.enableClaude or false;});
    in
      failedAssertions evaluated == [row.message])
    rejectionCases;
in {
  checks =
    {
      airlock-instances = mkTest "airlock-instances" (
        lib.all (backend: checkRows "airlock-instances/${backend}" (conditions backend)) ["devenv" "hm"]
      );
    }
    // lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
      airlock-instance-runtime = let
        backends = ["devenv" "hm"];
        run = intercepting: backend: let
          mode =
            if intercepting
            then "intercepting"
            else "plain";
          config = (runtime backend intercepting).ai.services.airlock-main.files.config.content;
        in
          "${pkgs.python3}/bin/python3 ${./airlock-instance-runtime.py} "
          + lib.escapeShellArgs ([mode backend (parent intercepting) "127.0.0.1:18439" config (launcher backend intercepting)]
            ++ lib.optionals intercepting ([
                (lib.getExe' (installed (client backend {})) "claude")
                (lib.getExe' (installed (client backend {ai.claude.native.settings.env.NODE_EXTRA_CA_CERTS = toString nativeCa;})) "claude")
                (lib.getExe' (installed (client backend {ai.jail.enable = true;})) "claude")
                (lib.getExe pkgs.bubblewrap)
                pkgs.runtimeShell
              ]
              ++ map (extra: lib.getExe' (installed (client backend extra)) "claude") overrides));
      in
        pkgs.runCommandLocal "airlock-instance-runtime" {
          passthru.interceptingTest = pkgs.writeShellScript "airlock-intercepting-test" ''
            set -euETo pipefail
            shopt -s inherit_errexit 2>/dev/null || :
            ${lib.concatMapStringsSep "\n" (run true) backends}
          '';
        } ''
          set -euETo pipefail
          shopt -s inherit_errexit 2>/dev/null || :

          ${lib.concatMapStringsSep "\n" (backend: let
              native = launcher backend true;
              closure = pkgs.closureInfo {rootPaths = [(pkgs.writeText "airlock-launch-command" native)];};
            in ''
              ${pkgs.gnugrep}/bin/grep -Fx ${builtins.unsafeDiscardStringContext (toString extraRoot)} ${closure}/store-paths
            '')
            backends}
          # CA init rejects the sandbox's overflow-owned /; the VM runs the intercepting cases.
          ${lib.concatMapStringsSep "\n" (run false) backends}
          echo "ok — both plain backends serve health without a CA" >"$out"
        '';
    };
}
