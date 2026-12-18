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

  rev = "545e1071bf41a1204741a4d0ebff9cf170c82a0d";
  src = pkgs.fetchFromGitHub {
    owner = "oxc-project";
    repo = "tsgolint";
    inherit rev;
    hash = "sha256-/sJz8SNRu+UwetubTJOmc55Ul2OdQIggzbuaTwyZfjE=";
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
    # Upstream moved the module into tsc/ when it switched submodules. Keep
    # both layouts so the updater can evaluate the old pin before bumping it.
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
        elif [[ -f typescript-go/go.mod ]]; then
          compilerCheckout=typescript-go
          compilerModule=typescript-go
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
