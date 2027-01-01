# tsgolint — HEAD-tracked type-aware linting backend for oxlint.
# Override nixpkgs' tsgolint for oxlint and the standalone package. Use the
# pinned tsgolint source for the TypeScript compiler submodule and patch series.
{
  pkgs,
  packageLib,
  repoPath,
  ...
}: let
  vu = packageLib;

  goFloor = "1.27.5";
  toolchain = vu.mkGoToolchain {
    floor = goFloor;
    inherit pkgs;
    pname = "tsgolint";
    recipeFile = repoPath ./package.nix;
  };

  rev = "7d0513b152920461e90a0769007c20acba329acd";
  src = pkgs.fetchFromGitHub {
    owner = "oxc-project";
    repo = "tsgolint";
    inherit rev;
    hash = "sha256-qHu9gKqHnvnTTstp5tb452QatF8QRIdjl9rH5A9r6Iw=";
    fetchSubmodules = true;
  };
in
  (toolchain.overridePackage pkgs.tsgolint).overrideAttrs (finalAttrs: prev: {
    version = vu.mkVersion {
      upstream = "0.25.0-unstable"; # newest tag base from Step 1
      inherit rev;
    };
    inherit src;
    inherit (packageLib) patchFlags;
    patches = [];
    # Apply the selected source's patches from the compiler checkout root.
    # Upstream moved the Go module into typescript/tsc when it switched
    # submodules.
    prePatch = "";
    postPatch = ''
      (
        set -euETo pipefail
        shopt -s inherit_errexit 2>/dev/null || :
        shopt -s failglob
        export LC_ALL=C

        if [[ -f typescript/tsc/go.mod ]]; then
          compilerCheckout=typescript
          compilerModule=typescript/tsc
        else
          echo "tsgolint: TypeScript compiler submodule is missing or has an unknown layout" >&2
          exit 1
        fi

        for patchFile in patches/*.patch; do
          echo "applying patch $patchFile"
          patch -d "$compilerCheckout" ${pkgs.lib.escapeShellArgs finalAttrs.patchFlags} < "$patchFile"
        done

        mkdir -p internal/collections
        find "$compilerModule/internal/collections" -type f ! -name '*_test.go' -exec cp {} internal/collections/ \;
      )
    '';
    passthru = (prev.passthru or {}) // toolchain.passthru;
    vendorHash = "sha256-I/qTntgO6I2wCHEwwmjwtlBm7c7ylybX6HXglJ1uD6w=";
  })
