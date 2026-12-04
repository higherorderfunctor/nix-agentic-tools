# `ai.airlock.instances.<name>`: Airlock CONNECT proxies, the same on both
# backends apart from the default state root. The final Rust command reads the
# strict JSON document rendered at each start through `ai.services`.
#
# Every instance registers its origin for HTTP and HTTPS on the shared network
# proxy surface. Generic proxy resolution lives in lib/ai/proxy.nix.
backend: {
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (import ../../../lib/ai/types.nix {inherit lib;}) trackedPath;
  trust = import ../lib/trust.nix {inherit lib pkgs;};
  derivedString = lib.mkOption {
    internal = true;
    readOnly = true;
    type = lib.types.str;
  };
  instances = import ../../ai-module/lib/instances.nix {inherit lib;};
  # The launcher exports the rendered file's path under this name; serve reads it.
  configVariable = "AIRLOCK_CONFIG";
in {
  imports = [
    (instances.module {
      arguments = _: ''serve --config "''$${configVariable}"'';
      inherit backend;
      defaultPort = 8318;
      derived = {
        instance,
        name,
        ...
      }: {
        interception = {
          base = instance.stateDir;
          instance = name;
        };
        listen = {
          host = instances.loopbackHost;
          inherit (instance) port;
        };
      };
      owner = "airlock";
      packagePath = "airlock";
      packageText = import ../../../lib/ai/nat-package-text.nix {inherit lib;} "airlock";
      prepareState = {
        instance,
        stateRoot,
      }: let
        inherit (instance.settings) interception;
        # The default home has two children beneath the backend state root.
        # A home outside that root is provisioned beneath its existing parent.
        parent =
          if lib.hasPrefix (lib.strings.normalizePath "${stateRoot}/") (lib.strings.normalizePath instance.stateDir)
          then stateRoot
          else builtins.dirOf instance.stateDir;
      in
        if interception.destinations == null
        then null
        else ''
          export AIRLOCK_HOME=${lib.escapeShellArg interception.base}
          certificate="$(${lib.getExe instance.package} ca init --instance ${lib.escapeShellArg interception.instance} --create-home-under ${lib.escapeShellArg parent})"
          ${(trust instance).publish}
        '';
      render = settings: {
        content =
          builtins.toJSON ({inherit (settings) listen;}
            // lib.optionalAttrs (settings.interception.destinations != null) {interception = lib.filterAttrs (_: v: v != null) settings.interception;});
        schema = ../packages/ai/airlock/config.schema.json;
        secrets = {};
      };
      settingsType = lib.types.submodule {
        options = {
          interception = {
            base = derivedString;
            destinations = lib.mkOption {
              type = lib.types.nullOr (lib.types.nonEmptyListOf lib.types.str);
              default = null;
              description = "Exact DNS name:port destinations to intercept on HTTP/1 and HTTP/2 CONNECT. When set, the service initializes the instance CA before serving. Unselected tunnels stay opaque.";
            };
            instance = derivedString;
            upstream_roots = lib.mkOption {
              type = lib.types.nullOr trackedPath;
              default = null;
              description = "Optional store-backed PEM bundle of additional trusted upstream certificate authorities.";
            };
          };
          listen = lib.mkOption {
            type = lib.types.submodule {
              options = {
                host = lib.mkOption {
                  type = lib.types.str;
                  description = "Instance loopback IP address.";
                };
                port = lib.mkOption {
                  type = lib.types.port;
                  description = "Instance listen port.";
                };
              };
            };
            description = "The instance fixes the listen host and port.";
          };
        };
      };
      tool = "Airlock";
      variable = configVariable;
    })
  ];

  # The claim keeps an instance name unique across proxy owners.
  config.ai = {
    airlock.claims.proxy-instance = builtins.attrNames config.ai.airlock.instances;
    internal.proxyInstances =
      lib.mapAttrs (_: instance: {
        inherit (instance) enable;
        http = instances.origin instance;
        https = instances.origin instance;
        trust =
          if instance.settings.interception.destinations == null
          then null
          else (trust instance).helper;
      })
      config.ai.airlock.instances;
  };
}
