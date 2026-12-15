# mcp-grafana — the Grafana MCP server, re-pinned onto this repo's release
# cadence and built with the locked Go toolchain.
#
# Composition: nixpkgs' own `mcp-grafana` recipe, with the Go toolchain
# swapped in through `.override` (a builder argument, so `overrideAttrs`
# cannot reach it) and `version`, `src` and `vendorHash` re-pointed through
# `overrideAttrs` (outputs, which `finalAttrs` re-derives `ldflags` from).
# `sources.json` records the release: `vu.ghArchiveUpdateScript` writes the
# `src` hash (nixpkgs' `src` is a plain fetchFromGitHub, so the archive's
# unpacked hash matches), and the extract restores `vendorHash` and derives
# `goFloor` from the pinned go.mod through `vu.mkGoUpdateExtract`. The first
# `goFloor` was seeded from the tagged go.mod; `checks/packaging/go-floor-drift.nix`
# guards it.
#
# Caller: the flake's directory scan exposes this as `mcp-grafana`, and the
# `mcp-grafana-extracted` drift check builds `passthru.extracted`.
{
  extractedLib,
  packageLib,
  pkgs,
  repoPath,
  ...
}: let
  inherit (pkgs) lib;
  vu = packageLib;
  pname = "mcp-grafana";

  sources = builtins.fromJSON (builtins.readFile ../../../../sources.json);
  inherit (sources) version;
  goFloor = sources.goFloor or vu.goFloorUnknown;
  sourcesFile = repoPath ../../../../sources.json;

  toolchain = vu.mkGoToolchain {
    floor = goFloor;
    inherit pkgs pname;
  };

  goUpdate = vu.mkGoUpdateExtract {
    attr = pname;
    inherit pkgs pname sourcesFile;
  };
  extraction = extractedLib {inherit pkgs;};
  # Named so its own `passthru` can hand the extractor the final package: the
  # `prev` below predates the version, source and vendor hash set there.
  package = (toolchain.overridePackage pkgs.mcp-grafana).overrideAttrs (prev: {
    inherit version;

    src = prev.src.override {
      tag = "v${version}";
      hash = sources.src.hash or lib.fakeHash;
    };

    vendorHash = sources.vendorHash or lib.fakeHash;

    # The marker is the startup line upstream logs to stderr in stdio mode
    # (cmd/mcp-grafana/main.go). The environment keeps the sandboxed run from
    # reporting usage or calling a Grafana instance. buildGoModule's phases
    # are not nounset-clean, so the body runs in a subshell with its own
    # strict-mode header. nixpkgs' versionCheckHook runs inside it through
    # `runHook preInstallCheck` and reads `versionCheckProgramArg` unguarded,
    # so it is set below.
    versionCheckProgramArg = "--version";
    installCheckPhase = ''
      (
      set -euETo pipefail
      shopt -s inherit_errexit 2>/dev/null || :
      export DO_NOT_TRACK=1
      export GRAFANA_SERVICE_ACCOUNT_TOKEN=smoke
      export GRAFANA_URL=http://127.0.0.1:1
      export GRAFANA_USAGE_STATS=disabled
      ${vu.mkMcpSmokeTest {
        bin = pname;
        marker = "Starting Grafana MCP server using stdio transport";
      }}
      )
    '';

    # Merge, never replace: buildGoModule hangs `goModules` here and the
    # vendor-hash fixer builds through it.
    passthru =
      (prev.passthru or {})
      // {
        inherit (goUpdate) fixGoFloor fixVendorHash;
        inherit goFloor;
        extracted = extraction.goTestExtract {
          # The test compares the extraction with the flags this binary lists.
          env.NAT_BINARY = "${package}/bin/${pname}";
          inherit package;
          packagePath = "cmd/mcp-grafana";
          testFile = ../../../../extract/options_test.go;
        };
        goUpdateExtract = goUpdate.extract;
        updateScript = vu.ghArchiveUpdateScript {
          extraExtract = "${goUpdate.extract}";
          inherit pkgs pname sourcesFile;
          repo = "grafana/mcp-grafana";
        };
      };
  });
in
  package
