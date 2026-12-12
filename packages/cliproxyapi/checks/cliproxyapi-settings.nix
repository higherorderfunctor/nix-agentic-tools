# cspell:ignore aicode
# The generated settings type, its render and CLIProxyAPI's own loader agree:
# a sample that sets every leaf, rendered with each secret placeholder
# replaced as a launcher replaces it (the value JSON-encoded), loads through
# internal/config's LoadConfig.
{
  extractedLib,
  lib,
  pkgs,
  self,
  ...
}: let
  inherit (import ../lib/default.nix {inherit lib;}) cliproxyapi;
  inherit (import ../../../lib/extracted/render.nix {inherit lib;}) fill;
  # The sample's one requests.payload.replace rule under the given target
  # overrides; LoadConfig drops a rule whose targets conflict.
  payloadReplaceRule = targetOverrides:
    lib.head (cliproxyapi.sample {overrides = targetOverrides;}).requests.payload.replace;
  # Values LoadConfig validates beyond their node type, each with the file in
  # internal/ that refuses the sample's generic value:
  overrides = {
    # refinements: the values they admit
    "access.key-allowlist[].credentials[].kind" = "oauth";
    "api-keys.claude[].keys[].cloak.entrypoint" = "cli";
    "api-keys.claude[].keys[].cloak.mode" = "uncloak";
    "api-keys.claude[].keys[].cloak.caller-system-as-reminder" = false;
    "upstream.claude.cloak.caller-system-as-reminder" = true;
    "upstream.meta.connection-pool.enabled" = true;
    "upstream.meta.connection-pool.idle-conn-timeout" = "45s";
    "upstream.meta.connection-pool.max-idle-conns-per-host" = 3;
    config-version = 8;
    # config/passthrough.go: HTTP(S) base, upstream path and object-key paths
    "api-keys.passthrough[].base-url" = "https://upstream.example";
    "api-keys.passthrough[].path" = "/inference/v1/decision";
    "api-keys.passthrough[].unwrap" = "result";
    "api-keys.passthrough[].usage-path" = "result.usage";
    # config/sdk_config.go: a Go duration or integer seconds
    "client.codex.web-search-result-cache.ttl" = "1s";
    # config/credential_in_flight.go: stale-after at least three snapshot
    # intervals, part bytes at least 1024, revision bytes at least one part
    "credentials.in-flight.max-part-bytes" = 1024;
    "credentials.in-flight.max-revision-bytes" = 1024;
    "credentials.in-flight.snapshot-interval" = "1s";
    "credentials.in-flight.stale-after" = "3s";
    "credentials.in-flight.staging-retention" = "1s";
    # registry/catalog_config.go: an http(s) URL or an absolute path
    "models.catalog" = "/catalog.json";
    "models.codex-catalog" = "/catalog.json";
    "models.devin-catalog" = "/catalog.json";
    # The Codex override uses the same decoder. Exercise both the group
    # default and an explicit key override with a different mode.
    "api-keys.codex[].disable-image-generation" = "chat";
    "api-keys.codex[].keys[].disable-image-generation" = false;
    # config/disable_image_generation_mode.go: the custom decoder accepts off
    "multimedia.disable-image-generation" = "off";
    # config/config_normalization.go: supported modes, platform and positive durations
    "oauth.providers.antigravity.aicode-endpoint-mode" = "v1internal";
    "oauth.providers.antigravity.connection-pool.idle-conn-timeout" = "1s";
    "oauth.providers.antigravity.refresh-lead" = "5m";
    "oauth.providers.antigravity.refresh-mode" = "proactive";
    "oauth.providers.antigravity.tos-pause-window" = "6h";
    "oauth.providers.antigravity.user-agent-platform" = "host";
    # config/codex_live.go: an IP, two UDP ports per session, STUN/TURN URLs
    "oauth.providers.codex.live-media-relay.ice-servers[].urls[]" = "stun:127.0.0.1";
    "oauth.providers.codex.live-media-relay.public-ip" = "127.0.0.1";
    "oauth.providers.codex.live-media-relay.udp-port-max" = 2;
    # The client ID and attribution version are public configuration. The
    # owner annotation makes the client secret a redact reference.
    "oauth.providers.google-ultra.client-id" = "sample-client-id";
    "oauth.providers.google-ultra.client-version" = "sample-client/1.0";
    # config/payload_replace.go: target.paths excludes the role selectors, so
    # one rule sets each kind of target
    "requests.payload.replace" = map payloadReplaceRule [
      {
        "requests.payload.replace[].target.all" = null;
        "requests.payload.replace[].target.positions" = null;
        "requests.payload.replace[].target.role" = null;
      }
      {
        "requests.payload.replace[].target.all" = false;
        "requests.payload.replace[].target.paths" = null;
        "requests.payload.replace[].target.positions[]" = 1;
        "requests.payload.replace[].target.role" = "user";
      }
    ];
    # config/config_validation.go: raw params must contain valid JSON text
    "requests.payload.default-raw[].params.<name>" = "{}";
    "requests.payload.override-raw[].params.<name>" = "{}";
    # config/config_types.go: supported sync mode, sync interval of at least
    # 100ms, positive whole-second signature TTL, and refresh threshold in [0, 1)
    "server.kv-store.sync-interval" = "5s";
    "server.kv-store.sync-mode" = "sync";
    "server.kv-store.thought-signature-ttl" = "24h";
    "server.kv-store.ttl-refresh-threshold" = 0.5;
    # config/server_id.go: a supplied identity is a nonzero hyphenated UUID
    "server.server-id" = "69ec4306-978f-4dae-8365-5409c17985fc";
    # config/trusted_proxies.go: an IP or CIDR
    "server.trusted-proxies[]" = "127.0.0.1";
    # config/claude_cloak.go: supported entrypoint
    "upstream.claude.cloak.entrypoint" = "cli";
    # config/config_normalization.go: supported client-request-id mode
    "upstream.claude.header-defaults.client-request-id" = "on";
  };
  typed =
    (lib.evalModules {
      modules = [
        {
          options.settings = lib.mkOption {type = cliproxyapi.settingsType;};
          config.settings = cliproxyapi.sample {inherit overrides;};
        }
      ];
    })
    .config
    .settings;
  rendered = cliproxyapi.render typed;
  ultraSecret = "CLIPROXYAPI_OAUTH_PROVIDERS_GOOGLE_ULTRA_CLIENT_SECRET";
  # YAML-significant characters and a literal placeholder survive substitution
  # and the native loader's writable-file rewrite.
  dummy = name:
    if name == "CLIPROXYAPI_REQUESTS_PROXY_URL"
    then "{$CLIPROXYAPI_LITERAL}: # ' \" \\ !tag [x] {y}\nnext"
    else "dummy\"'\\-${name}";
in {
  checks.cliproxyapi-settings = (extractedLib {inherit pkgs;}).goTest {
    env.NAT_PROXY_URL = dummy "CLIPROXYAPI_REQUESTS_PROXY_URL";
    env.NAT_GOOGLE_ULTRA_CLIENT_SECRET = assert builtins.hasAttr ultraSecret rendered.secrets; dummy ultraSecret;
    sources = {
      "nat_config.yaml" = pkgs.writeText "cliproxyapi-settings-sample.yaml" (fill (lib.mapAttrs (name: _: dummy name) rendered.secrets) rendered.content);
      "nat_load_test.go" = ./settings_test.go;
    };
    name = "cliproxyapi-settings";
    package = self.ciPackages.${pkgs.stdenv.hostPlatform.system}.cliproxyapi;
    packagePath = "internal/config";
    postTest = ''echo "ok — CLIProxyAPI loads the rendered settings sample" >"$out"'';
    run = "TestNatLoad";
  };
}
