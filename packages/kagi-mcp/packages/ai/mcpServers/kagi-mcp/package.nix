# kagi-mcp — builds the Kagi MCP server from GitHub source
# via buildPythonApplication.
{
  pkgs,
  packageLib,
  ...
}: let
  inherit (pkgs) fetchFromGitHub lib;
  # FastMCP 3 uses the MCP 1 API. Keep its whole Python scope on that major;
  # nixpkgs' default MCP now exposes the incompatible SDK 2 API.
  python313Packages = pkgs.python313Packages.overrideScope (final: prev: {
    mcp = prev.mcp_1;
    # mcp 1.30 adds an `issuer` field that fastmcp 3.4.7's
    # test_storage_data_structure does not expect. nixpkgs disables the test
    # with fastmcp 3.4.18 (NixOS/nixpkgs 99615a609c); until the pinned channel
    # carries that, skip it for exactly this pairing so the gate lifts itself.
    fastmcp = prev.fastmcp.overridePythonAttrs (old: {
      disabledTests =
        (old.disabledTests or [])
        ++ lib.optional (lib.versionAtLeast final.mcp.version "1.30" && lib.versionOlder old.version "3.4.18")
        "test_storage_data_structure";
    });
    # This scope rebuilds the OTLP exporter from source. On macOS CI runners
    # its tests that assert wall-clock retry backoff times fail under load
    # (PR #4682). Skip those timing tests there.
    opentelemetry-exporter-otlp-proto-http =
      if pkgs.stdenv.hostPlatform.isDarwin
      then
        prev.opentelemetry-exporter-otlp-proto-http.overridePythonAttrs (old: {
          disabledTests =
            (old.disabledTests or [])
            ++ [
              "test_retry_timeout"
              "test_shutdown_interrupts_retry_backoff"
            ];
        })
      else prev.opentelemetry-exporter-otlp-proto-http;
  });
  vu = packageLib;

  rev = "750069686db0e2d8506305805f39e2c59309c9d0";
  src = fetchFromGitHub {
    owner = "kagisearch";
    repo = "kagimcp";
    inherit rev;
    hash = "sha256-PKgdsaztRgqNy01888JtZt/d8BKw27ysDEuzvBK/ACw=";
  };
in
  python313Packages.buildPythonApplication {
    pname = "kagi-mcp";
    version = vu.mkVersion {
      upstream = vu.readPyprojectVersion "${src}/pyproject.toml";
      inherit rev;
    };
    inherit src;
    pyproject = true;
    # Upstream publishes the distribution as `kagimcp` and the version carries
    # our `+<rev>` suffix, so nixpkgs' pythonMetadataCheckPhase, which looks
    # the distribution up by `pname` and compares `version`, cannot match it.
    # The attribute and store name stay `kagi-mcp`.
    dontCheckPythonMetadata = true;
    build-system = with python313Packages; [hatchling];
    dependencies = with python313Packages; [fastmcp pydantic python-dateutil typing-extensions urllib3];
    # Upstream pins `pydantic~=2.12.5`; the new nixpkgs ships pydantic 2.13.4,
    # which trips pythonRuntimeDepsCheckHook. Relax the pydantic bound — the
    # MCP-initialize smoke test in installCheckPhase still gates real runtime
    # compatibility with the newer point release.
    pythonRelaxDeps = ["pydantic"];
    doInstallCheck = true;
    installCheckPhase = vu.mkMcpSmokeTest {bin = "kagimcp";};
    meta.mainProgram = "kagimcp";
    doCheck = false;
  }
