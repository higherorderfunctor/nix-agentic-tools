# cspell:ignore Kludex
# mcp-proxy — override nixpkgs to pin a newer version from GitHub.
#
# nixpkgs uses python3Packages.buildPythonApplication with finalAttrs
# and GitHub source. We override src/version to track upstream.
{
  pkgs,
  packageLib,
  repoPath,
  ...
}: let
  inherit (pkgs) fetchFromGitHub;
  vu = packageLib;
  # mcp-proxy 0.16 uses SDK 2. Keep the native SDK 2 recipe and its
  # mcp-types sibling, which takes the SDK source and version from mcp.
  # The proxy's nixpkgs recipe locally aliases mcp to mcp_1, so replace
  # its runtime dependencies below instead of changing the SDK 1 recipe.
  mcpSourcesFile = ../../../../mcp-sources.json;
  mcpSources = builtins.fromJSON (builtins.readFile mcpSourcesFile);
  starletteSourcesFile = ../../../../starlette-sources.json;
  starletteSources = builtins.fromJSON (builtins.readFile starletteSourcesFile);
  python3Packages = pkgs.python3Packages.overrideScope (_: prev: {
    # The proxy's security floor is ahead of the pinned nixpkgs. Keep one
    # Starlette derivation across the proxy, SDK and SSE transport scope.
    # nixpkgs #606722 adds the build backend and telemetry extra for this release.
    starlette = prev.starlette.overridePythonAttrs (old: {
      inherit (starletteSources) version;
      src = fetchFromGitHub {
        owner = "Kludex";
        repo = "starlette";
        tag = starletteSources.version;
        inherit (starletteSources.src) hash;
      };
      build-system = pkgs.lib.unique (old.build-system ++ [prev.uv-dynamic-versioning]);
      optional-dependencies =
        old.optional-dependencies
        // {
          full = pkgs.lib.unique (old.optional-dependencies.full ++ [prev.opentelemetry-api]);
        };
      nativeCheckInputs = pkgs.lib.unique (old.nativeCheckInputs ++ [prev.opentelemetry-api]);
      meta =
        old.meta
        // {
          changelog = "https://github.com/Kludex/starlette/releases/tag/${starletteSources.version}";
        };
    });
    # Backport the upstream ASGI receive fixture fix for the older FastAPI
    # release: Starlette's disconnect listener needs a yielding receive.
    # The assertions and the real file response remain unchanged.
    fastapi =
      if prev.fastapi.version == "0.141.1"
      then
        prev.fastapi.overridePythonAttrs (old: {
          patches = (old.patches or []) ++ [../../../../patches/fastapi-frontend-receive.patch];
          inherit (vu) patchFlags;
        })
      else prev.fastapi;
    mcp = prev.mcp.overridePythonAttrs (old: {
      inherit (mcpSources) version;
      src = fetchFromGitHub {
        owner = "modelcontextprotocol";
        repo = "python-sdk";
        tag = "v${mcpSources.version}";
        inherit (mcpSources.src) hash;
      };
      # The SDK's dev group includes Pillow for the image integration tests.
      nativeCheckInputs = (old.nativeCheckInputs or []) ++ [prev.pillow];
      # The stdio client intentionally does not inherit PYTHONPATH. Unlike
      # upstream's virtualenv, the Nix test interpreter needs it to find its
      # dependencies; pass just that variable to the affected test servers.
      preCheck =
        (old.preCheck or "")
        + ''
          (
          set -euETo pipefail
          shopt -s inherit_errexit 2>/dev/null || :
          substituteInPlace tests/interaction/transports/test_stdio.py \
            --replace-fail 'cwd=_REPO_ROOT)' 'cwd=_REPO_ROOT, env={"PYTHONPATH": os.environ["PYTHONPATH"]})' \
            --replace-fail 'args=["-c", script])' 'args=["-c", script], env={"PYTHONPATH": os.environ["PYTHONPATH"]})'
          substituteInPlace tests/transports/stdio/test_environment.py \
            --replace-fail 'args=["-c", SERVER], env=env)' 'args=["-c", SERVER], env={**(env or {}), "PYTHONPATH": os.environ["PYTHONPATH"]})'
          )
        '';
    });
  });

  rev = "7e488c3ced04b8d5cb36af35cc8ddce48c864d7f";
  src = fetchFromGitHub {
    owner = "sparfenyuk";
    repo = "mcp-proxy";
    inherit rev;
    hash = "sha256-/udk4Lq765is4vtKYX+XevIkpnT8UsHUqdGpzuiJwNY=";
  };
in
  (pkgs.mcp-proxy.override {inherit python3Packages;}).overridePythonAttrs (old: let
    # upstream: readPyprojectVersion @ pyproject.toml
    upstreamVersion = "0.16.0rc1";
  in {
    version = vu.mkVersion {
      upstream = upstreamVersion;
      inherit rev;
    };
    inherit src;
    # SDK 2 and httpx2 replace SDK 1 and httpx-auth. Use the same scoped
    # Python package set for the SDK and proxy to avoid duplicate closures.
    dependencies = pkgs.lib.unique (
      builtins.filter (dep: !(builtins.elem (dep.pname or "") ["mcp" "httpx-auth"])) (old.dependencies or [])
      ++ (with python3Packages; [
        anyio
        certifi
        cryptography
        httpx2
        mcp
        pydantic-settings
        pyjwt
        python-multipart
        starlette
        uvicorn
      ])
    );
    # Upstream 0.13.2 also raised `certifi>=2026.10.19` to refresh its trust
    # bundle. nixpkgs' certifi replaces that bundle with the system cacert,
    # so the floor buys nothing here and only trips the runtime-deps check
    # until nixpkgs ships the newer release.
    pythonRelaxDeps = ["certifi"];
    nativeCheckInputs = with python3Packages; [pytest pytest-asyncio];
    doInstallCheck = true;
    installCheckPhase = vu.mkMcpSmokeTest {bin = "mcp-proxy";};
    # Patch versionCheckHook's $version to drop our +<shortRev> suffix.
    # nixpkgs gave mcp-proxy a versionCheckHook in d6524aa (c043004 had
    # none), and the hook installs no phase of its own — it appends to
    # `preInstallCheckHooks`, so the `runHook preInstallCheck` that OPENS
    # mkMcpSmokeTest is what dispatches it. It matches the derivation's
    # `version` against `mcp-proxy --version`; ours carries the +<shortRev>
    # suffix the binary knows nothing about, so the hook `exit 2`s before
    # the smoke test body ever runs. `preVersionCheck` fires inside the hook
    # ahead of that comparison, so reassigning `version` there keeps the
    # check RUNNING, just against the string the binary actually prints.
    # Preferred over stripping the hook from `nativeInstallCheckInputs`
    # (oxlint's shape) or `dontVersionCheck`, both of which delete the
    # assertion instead of repairing it.
    preVersionCheck = ''
      version="${upstreamVersion}"
    '';
    passthru =
      (old.passthru or {})
      // {
        fixPythonDependencies = vu.mkPythonDependencyFix {
          inherit pkgs;
          pname = "mcp-proxy";
          pyproject = "${src}/pyproject.toml";
          dependencies.mcp = {
            repo = "modelcontextprotocol/python-sdk";
            sourcesFile = repoPath mcpSourcesFile;
          };
          dependencies.starlette = {
            repo = "Kludex/starlette";
            tagPrefix = "";
            sourcesFile = repoPath starletteSourcesFile;
          };
        };
      };
  })
