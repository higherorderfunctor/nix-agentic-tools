# cspell:ignore manylinux maturin RUSTONIG LIBONIG
{
  fetchFromGitHub,
  lib,
  makeWrapper,
  packageLib,
  pkgs,
  python3,
  repoPath,
  versionCheckHook,
}: let
  inherit (pkgs.ai.generic) mcp;
  # One package set keeps a single httpx2 and httpcore2 in the closure: mcp pins
  # its own, and nixpkgs' huggingface-hub (via model2vec) would add another.
  python = python3.override {
    self = python;
    packageOverrides = _: _: {inherit (mcp) httpcore2 httpx2;};
  };
  ps = python.pkgs;
  inherit (ps) buildPythonPackage;
  customization = import ../../../lib/customization.nix {inherit lib;};
  defaultConfig = pkgs.writeText "semble-config.json" (builtins.toJSON customization.defaultConfig);
  buildSystem = with ps; [setuptools setuptools-scm];
  sourcesFiles = {
    model2vec = ../../../model2vec-sources.json;
    model2vec-rs = ../../../model2vec-rs-sources.json;
    semble = ../../../sources.json;
    semble-grammars = ../../../semble-grammars-sources.json;
    vicinity = ../../../vicinity-sources.json;
  };
  sources = name: builtins.fromJSON (builtins.readFile sourcesFiles.${name});
  grammarSources = sources "semble-grammars";
  model2vecSources = sources "model2vec";
  model2vecRsSources = sources "model2vec-rs";
  sembleSources = sources "semble";
  vicinitySources = sources "vicinity";
  sdistUrl = pname: version: "https://files.pythonhosted.org/packages/source/${builtins.substring 0 1 pname}/${pname}/${pname}-${version}.tar.gz";
  grammarPlatforms = {
    aarch64-darwin = "macosx_11_0_arm64";
    aarch64-linux = "manylinux2014_aarch64";
    x86_64-darwin = "macosx_10_13_x86_64";
    x86_64-linux = "manylinux2014_x86_64";
  };
  dependencyVersionCmd = project: dependency:
    packageLib.pythonDependencyVersionCmd {
      inherit dependency pkgs;
      parents = [
        {
          inherit project;
          sourcesFile = repoPath sourcesFiles.${project};
        }
      ];
    };
  updateRows = {
    model2vec = {
      platforms.src = sdistUrl "model2vec";
      versionCheck.cmd = dependencyVersionCmd "semble" "model2vec";
    };
    model2vec-rs = {
      extraExtract = packageLib.mkHashFix {
        inherit pkgs;
        attr = "semble";
        name = "cargo-hash";
        pname = "model2vec-rs";
        sourcesFile = repoPath sourcesFiles.model2vec-rs;
        targets = [(packageLib.hashFixTargets.cargoVendor // {attrPath = "passthru.model2vecRsCargoDeps";})];
      };
      platforms.src = version: "https://files.pythonhosted.org/packages/source/m/model2vec-rs/model2vec_rs-${version}.tar.gz";
      versionCheck.cmd = dependencyVersionCmd "model2vec" "model2vec-rs";
    };
    semble = {
      platforms.src = version: "https://github.com/MinishLab/semble/archive/v${version}.tar.gz";
      unpack = true;
      versionCheck.cmd = "${pkgs.curl}/bin/curl -fsSL https://pypi.org/pypi/semble/json | ${pkgs.jq}/bin/jq -r '.info.version'";
    };
    semble-grammars = {
      platforms = lib.mapAttrs (_: platform: version: "https://files.pythonhosted.org/packages/py3/s/semble_grammars/semble_grammars-${version}-py3-none-${platform}.whl") grammarPlatforms;
      versionCheck.cmd = dependencyVersionCmd "semble" "semble-grammars";
    };
    vicinity = {
      platforms.src = sdistUrl "vicinity";
      versionCheck.cmd = dependencyVersionCmd "semble" "vicinity";
    };
  };
  updateScript = pkgs.writeShellScript "update-semble-group" ''
    set -euETo pipefail
    shopt -s inherit_errexit 2>/dev/null || :
    ${lib.concatMapStringsSep "\n" (pname: "${packageLib.mkUpdateScript (updateRows.${pname}
        // {
          inherit pkgs pname;
          sourcesFile = repoPath sourcesFiles.${pname};
        })}")
      # Resolve each dependency after the update to the release that constrains it.
      ["semble" "model2vec" "model2vec-rs" "semble-grammars" "vicinity"]}
  '';

  # Some of semble's direct runtime dependencies are not in nixpkgs.
  # Vendor them inline, since
  # they have no consumer in this flake other than semble itself.

  # The binding declares an MSRV but ships no rust-toolchain channel.
  rustPlatform = packageLib.mkRustPlatform {
    inherit pkgs;
    pname = "model2vec-rs";
    sources = model2vecRsSources;
    sourcesFile = repoPath sourcesFiles.model2vec-rs;
    override = "latest";
  };
  maturin = pkgs.buildPackages.maturin.override {inherit rustPlatform;};
  maturinBuildHook = rustPlatform.maturinBuildHook.overrideAttrs {
    propagatedBuildInputs = lib.unique [maturin rustPlatform.rust.cargo rustPlatform.rust.rustc];
  };

  model2vec-rs = buildPythonPackage (finalAttrs: {
    pname = "model2vec-rs";
    inherit (model2vecRsSources) version;
    pyproject = true;

    src = pkgs.fetchurl {inherit (model2vecRsSources.src) url hash;};
    # The Python bindings lock their own crate graph, with a path dependency on the Rust crate.
    cargoRoot = "python";
    cargoDeps = rustPlatform.fetchCargoVendor {
      inherit (finalAttrs) pname version src cargoRoot;
      hash = model2vecRsSources.cargoHash or lib.fakeHash;
    };

    nativeBuildInputs = [pkgs.pkg-config rustPlatform.cargoSetupHook maturinBuildHook];
    buildInputs = [pkgs.oniguruma];
    env.RUSTONIG_SYSTEM_LIBONIG = true;
    maturinBuildFlags = ["--locked"];
    dependencies = [ps.numpy];
    pythonImportsCheck = ["model2vec_rs"];

    meta = with lib; {
      description = "Python bindings for the Rust implementation of Model2Vec";
      homepage = "https://github.com/MinishLab/model2vec-rs";
      license = licenses.mit;
      platforms = platforms.all;
      sourceProvenance = with sourceTypes; [fromSource];
    };
  });

  model2vec = buildPythonPackage rec {
    pname = "model2vec";
    inherit (model2vecSources) version;
    pyproject = true;

    src = pkgs.fetchurl {inherit (model2vecSources.src) url hash;};

    build-system = buildSystem;

    env.SETUPTOOLS_SCM_PRETEND_VERSION = version;

    dependencies = with ps; [
      huggingface-hub
      jinja2
      model2vec-rs
      numpy
      safetensors
      tokenizers
      tqdm
    ];

    optional-dependencies.sparse = [ps.scipy];

    # Tests require torch + the [distill] / [train] extras, which we do not ship.
    doCheck = false;

    pythonImportsCheck = ["model2vec"];

    meta = with lib; {
      description = "Distill a small fast model from any sentence transformer";
      homepage = "https://github.com/MinishLab/model2vec";
      license = licenses.mit;
      platforms = platforms.all;
      sourceProvenance = with sourceTypes; [fromSource];
    };
  };

  vicinity = buildPythonPackage rec {
    pname = "vicinity";
    inherit (vicinitySources) version;
    pyproject = true;

    src = pkgs.fetchurl {inherit (vicinitySources.src) url hash;};

    build-system = buildSystem;

    env.SETUPTOOLS_SCM_PRETEND_VERSION = version;

    dependencies = with ps; [
      numpy
      orjson
      tqdm
    ];

    # Tests require optional backends that we don't ship.
    doCheck = false;

    pythonImportsCheck = ["vicinity"];

    meta = with lib; {
      description = "Lightweight nearest neighbors library with flexible backends";
      homepage = "https://github.com/MinishLab/vicinity";
      license = licenses.mit;
      platforms = platforms.all;
      sourceProvenance = with sourceTypes; [fromSource];
    };
  };

  # The grammar project publishes wheels only; building its 77 grammars
  # from source is a separate packaging change.
  semble-grammars = buildPythonPackage {
    pname = "semble-grammars";
    inherit (grammarSources) version;
    format = "wheel";

    src = pkgs.fetchurl {inherit (grammarSources.${pkgs.stdenv.hostPlatform.system}) url hash;};

    dependencies = with ps; [
      tree-sitter
    ];

    pythonImportsCheck = ["semble_grammars"];

    meta = with lib; {
      description = "Prebuilt tree-sitter grammars for Semble";
      homepage = "https://github.com/MinishLab/semble-grammars";
      license = licenses.mit;
      platforms = builtins.attrNames grammarPlatforms;
      sourceProvenance = with sourceTypes; [binaryNativeCode];
    };
  };
in
  ps.buildPythonApplication (finalAttrs: {
    pname = "semble";
    inherit (sembleSources) version;
    pyproject = true;

    src = fetchFromGitHub {
      owner = "MinishLab";
      repo = "semble";
      tag = "v${sembleSources.version}";
      inherit (sembleSources.src) hash;
    };

    build-system = buildSystem;

    # One Semble build reads all variants' configuration at runtime.
    patches = [
      ../../../patches/extra-grammars.patch
      ../../../patches/models.patch
    ];
    inherit (packageLib) patchFlags;
    # Scope strict mode: Python's later wrapping hook reads unset array keys.
    postPatch = ''
      (
        set -euETo pipefail
        shopt -s inherit_errexit 2>/dev/null || :
        cp ${../../../runtime}/*.py src/semble/
      )
    '';

    # setuptools_scm normally derives the version from git metadata, but the
    # fetched source tarball has none. Inject the version explicitly so the
    # build doesn't fall back to 0.0.0+unknown (which would also break the
    # static `attr = semble.version.__version__` resolver in pyproject.toml).
    env = {
      # Import checks bypass the entry-point wrappers and still need the config.
      SEMBLE_NIX_CONFIG = defaultConfig;
      SETUPTOOLS_SCM_PRETEND_VERSION = finalAttrs.version;
    };

    # Semble requires Model2Vec's [sparse] extra for Shimmer.
    # Ship the [mcp] extra unconditionally — Nix users get one closure either
    # way, and exposing both binaries (`semble` and `semble-mcp`) is cleaner
    # than gating MCP behind a separate derivation.
    dependencies =
      (with ps; [
        mcp
        model2vec
        numpy
        orjson
        pathspec
        questionary
        semble-grammars
        tqdm
        tree-sitter
        vicinity
      ])
      ++ model2vec.optional-dependencies.sparse;

    makeWrapperArgs = [
      "--unset"
      "PYTHONPATH"
      "--set-default"
      "SEMBLE_NIX_CONFIG"
      "${defaultConfig}"
    ];
    nativeBuildInputs = [makeWrapper];

    # `semble-mcp` is a stable entry-point name for the MCP role; with no
    # subcommand upstream dispatches to the MCP server.
    # Scope nounset: nixpkgs' later Python wrapping hook reads unset array keys.
    postInstall = ''
      (
        set -euETo pipefail
        shopt -s inherit_errexit 2>/dev/null || :
        makeWrapper "$out/bin/semble" "$out/bin/semble-mcp"
      )
    '';

    pythonImportsCheck = [
      "model2vec.sparse"
      "scipy.sparse"
      "semble"
      "semble.cli"
      "semble.mcp"
    ];

    doInstallCheck = true;
    nativeInstallCheckInputs = [versionCheckHook];

    passthru =
      {
        inherit updateScript;
        model2vecRsCargoDeps = model2vec-rs.cargoDeps;
        # Direct interpreter scripts and extractors bypass the bin wrappers.
        sembleConfig = defaultConfig;
        sembleConfigSchema = 1;
      }
      // (import ../../../extract {inherit pkgs;}) finalAttrs.finalPackage;

    meta = with lib; {
      changelog = "https://github.com/MinishLab/semble/releases/tag/v${finalAttrs.version}";
      description = "Fast and accurate local code search for AI agents — CLI and MCP server";
      homepage = "https://github.com/MinishLab/semble";
      license = licenses.mit;
      mainProgram = "semble";
      platforms = builtins.attrNames grammarPlatforms;
      sourceProvenance = with sourceTypes; [fromSource];
    };
  })
