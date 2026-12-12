# ms-365-mcp — builds Softeria's Microsoft 365 MCP server from its release tag.
#
# Read by the owner facet scan (packages, ciPackages, the overlay), by the
# update sweep through passthru.updateScript and by the owner's drift check
# through passthru.extracted. Data flow: sources.json pins the release and
# three fixed-output hashes -> the source, the Graph OpenAPI specs and the npm
# dependencies are fetched -> postPatch stamps the sidecar's version into
# package.json -> preBuild generates the Graph clients offline -> `npm run
# build` (tsup) transpiles -> installPhase wraps node -> the install check runs
# `--help` and expects the usage line -> passthru.extracted parses the option
# table of the same `--help`.
#
# The version comes from the sidecar because the release tag's package.json
# says `0.0.0-development`; semantic-release stamps the real one only when it
# publishes to npm.
{
  packageLib,
  pkgs,
  repoPath,
  ...
}: let
  inherit (pkgs) lib;
  vu = packageLib;
  pname = "ms-365-mcp";
  bin = "ms-365-mcp-server";
  owner = "Softeria";
  repo = "ms-365-mcp-server";
  # One prefix for the tag `src` fetches and for the one the version check
  # strips, so the update sweep cannot record a version that `src` then
  # fetches under a different tag.
  tagPrefix = "v";
  nodejs = pkgs.nodejs_22;
  sources = builtins.fromJSON (builtins.readFile ../../../../sources.json);
  sourcesFile = repoPath ../../../../sources.json;
  inherit (sources) version;
  # The `or lib.fakeHash` on every hash read below is load-bearing: when the
  # version moves, mkUpdateScript's buildCandidate rewrites the sidecar to
  # {version} alone before fixNpmDepsHash runs, so each fixer step has to
  # evaluate this recipe while the keys it has not restored are still missing.

  src = pkgs.fetchFromGitHub {
    inherit owner repo;
    tag = "${tagPrefix}${version}";
    hash = sources.srcHash or lib.fakeHash;
  };

  graphOpenApiTarget = {
    attrPath = "graphOpenApi";
    drvPattern = "-graph-openapi";
    key = "graphOpenApiHash";
  };

  # Upstream gitignores the generated Graph clients (src/generated/client*.ts);
  # bin/generate-graph-client.mjs builds them from two Microsoft Graph OpenAPI
  # specs it downloads. This fixed-output derivation runs upstream's own
  # download module, which pins each spec by revision and SHA-256, and lays the
  # files out as the generator's cache so the build needs no network. The two
  # file names mirror the generator's target table, which it does not export;
  # if they drift, the generator tries to download and the build fails loudly.
  graphOpenApi =
    pkgs.runCommand "${pname}-${version}${graphOpenApiTarget.drvPattern}" {
      nativeBuildInputs = [nodejs];
      NODE_EXTRA_CA_CERTS = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
      outputHash = sources.${graphOpenApiTarget.key} or lib.fakeHash;
      outputHashMode = "recursive";
    } ''
      set -euETo pipefail
      shopt -s inherit_errexit 2>/dev/null || :
      node --input-type=module -e '
        import path from "path";
        import {downloadGraphOpenAPI, GRAPH_METADATA_REVISION, GRAPH_OPENAPI} from "${src}/bin/modules/download-openapi.mjs";
        const dir = path.join(process.env.out, GRAPH_METADATA_REVISION);
        await downloadGraphOpenAPI(path.join(dir, "openapi.yaml"), GRAPH_OPENAPI["v1.0"]);
        await downloadGraphOpenAPI(path.join(dir, "openapi-beta.yaml"), GRAPH_OPENAPI.beta);
      '
    '';

  # Published as fixNpmDepsHash, the name the input-update repair discovers.
  # Order matters: both other fixed-output derivations are built from `src`.
  fixNpmDepsHash = vu.mkHashFix {
    attr = pname;
    name = "hashes";
    inherit pkgs pname sourcesFile;
    targets = [vu.hashFixTargets.src graphOpenApiTarget vu.hashFixTargets.npmDeps];
  };
  package = pkgs.buildNpmPackage {
    inherit nodejs pname src version;
    npmDepsHash = sources.npmDepsHash or lib.fakeHash;
    # `npm ci` runs with --ignore-scripts; the `npm rebuild` that follows it
    # in npmConfigHook does not. It runs the install script of every installed
    # package that has one, and there a failed optional dependency is a real
    # failure. keytar's script downloads a prebuilt binding or falls back to
    # node-gyp, and the server never loads keytar (see the wrapper below).
    # --omit=optional is no alternative: esbuild's platform binary is an
    # optional package, and tsup needs esbuild.
    npmRebuildFlags = ["--ignore-scripts"];
    nativeBuildInputs = [pkgs.makeWrapper];
    # The server reports the version in the package.json beside dist/, so
    # package.json takes the sidecar's version in place of the tag's
    # placeholder. A subshell because npmConfigHook runs in this same shell,
    # as a postPatch hook, and is not checked against nounset. The dependency
    # cache comes from the untouched lockfile, so npmDepsHash does not move.
    postPatch = ''
      (
      set -euETo pipefail
      shopt -s inherit_errexit 2>/dev/null || :
      substituteInPlace package.json --replace-fail \
        '"version": "0.0.0-development"' '"version": "${version}"'
      )
    '';
    # A subshell, because the npm build hooks that run after it are not
    # checked against nounset.
    preBuild = ''
      (
      set -euETo pipefail
      shopt -s inherit_errexit 2>/dev/null || :
      cp -r --no-preserve=mode ${graphOpenApi} openapi
      node bin/generate-graph-client.mjs
      )
    '';
    installPhase = ''
      set -euETo pipefail
      shopt -s inherit_errexit 2>/dev/null || :
      runHook preInstall
      mkdir -p $out/lib/${pname} $out/bin
      cp -r dist node_modules package.json $out/lib/${pname}/
      # keytar ships without its native binding (npmRebuildFlags skips its
      # install script), so the wrapper turns it off and the default token
      # cache never tries to load it.
      makeWrapper ${lib.getExe nodejs} $out/bin/${bin} \
        --add-flags "$out/lib/${pname}/dist/index.js" \
        --set MS365_MCP_USE_KEYTAR 0
      runHook postInstall
    '';
    doInstallCheck = true;
    # `--help` is written by the argument parser, which runs only after every
    # static import of the entry point has loaded, the generated Graph clients
    # included. The marker is the first line of that help rather than the
    # version `--version` prints: a stack trace carries the store path, and
    # the store path carries the version. The logger creates its log
    # directory under HOME at load; npmConfigHook already pointed HOME at
    # $TMPDIR in this shell.
    installCheckPhase = vu.mkMcpSmokeTest {
      inherit bin;
      args = ["--help"];
      marker = "Usage: ${bin}";
    };
    passthru = {
      inherit fixNpmDepsHash graphOpenApi;
      updateScript = vu.mkUpdateScript {
        extraExtract = "${fixNpmDepsHash}";
        inherit pkgs pname sourcesFile;
        platforms = {};
        versionCheck.cmd = vu.ghLatestVersionCmd {
          inherit pkgs tagPrefix;
          repo = "${owner}/${repo}";
        };
      };
    };
    meta = {
      description = "Microsoft 365 MCP server for mail, calendar and files through Microsoft Graph";
      homepage = "https://github.com/${owner}/${repo}";
      license = lib.licenses.mit;
      mainProgram = bin;
    };
  };
in
  package
  // {
    passthru =
      package.passthru
      // {
        # What the built server says about itself: the option table it prints
        # with `--help`, and the Graph permissions each preset it lists with
        # `--list-presets` needs, as `--list-permissions --preset` reports them.
        # The owner's drift check compares it with the committed sidecar, and CI
        # regenerates the sidecar from it. The logger creates its log directory
        # under HOME at load, and the sandbox's HOME is not writable. A failed
        # command, an empty preset list or a permissions field that is not a
        # list of strings stops the build instead of leaving a hole.
        extracted = pkgs.runCommand "ms-365-mcp-extracted.json" {nativeBuildInputs = [pkgs.jq];} ''
          set -euETo pipefail
          shopt -s inherit_errexit 2>/dev/null || :
          export HOME=$TMPDIR
          server=${package}/bin/${bin}
          "$server" --help | ${pkgs.python3}/bin/python3 -I ${../../../../extract/cli.py} > cli.json
          "$server" --list-presets | jq -er '.presets | map(.name) | if length > 0 then .[] else error("no preset listed") end' > presets.txt
          while read -r preset; do
            "$server" --list-permissions --preset "$preset" \
              | jq -e --arg preset "$preset" '{($preset): (.effectivePermissions | if type == "array" and all(type == "string") then . else error("effectivePermissions is not a list of strings") end)}'
          done < presets.txt | jq -s 'add' > permissions.json
          jq -S -s '.[0] + {permissions: .[1]}' cli.json permissions.json > "$out"
        '';
      };
  }
