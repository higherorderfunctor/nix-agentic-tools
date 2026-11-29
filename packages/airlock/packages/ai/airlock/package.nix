# Airlock is built from the in-tree Rust workspace, so it has no upstream
# release for the update pipeline to track.
{
  pkgs,
  packageLib,
  repoPath,
  ...
}: let
  inherit (pkgs) lib;
  rustToolchainChannel = "";
  rustPlatform = packageLib.mkRustPlatform {
    channel = rustToolchainChannel;
    inherit pkgs;
    override = "latest";
    pname = "airlock";
    recipeFile = repoPath ./package.nix;
  };
  cargoRoot = ../../..;
  version = (lib.importTOML (cargoRoot + "/Cargo.toml")).workspace.package.version;
  src = lib.fileset.toSource {
    root = cargoRoot;
    fileset = lib.fileset.unions [
      (cargoRoot + "/Cargo.lock")
      (cargoRoot + "/Cargo.toml")
      (lib.fileset.maybeMissing (cargoRoot + "/rust-toolchain"))
      (lib.fileset.maybeMissing (cargoRoot + "/rust-toolchain.toml"))
      ./Cargo.toml
      ./src
      ./tests
    ];
  };
in
  rustPlatform.buildRustPackage {
    pname = "airlock";
    inherit src version;
    cargoLock.lockFile = cargoRoot + "/Cargo.lock";
    # Filesystem tests skip without a trusted fixture root; in the build they must run.
    env.AIRLOCK_TEST_REQUIRE_TRUSTED_ROOT = "1";
    # Probe (temporary): show why the sandbox has no trusted fixture root.
    preCheck = ''
      (
        set -euETo pipefail
        shopt -s inherit_errexit 2>/dev/null || :
        id
        echo "TMPDIR=''${TMPDIR:-} HOME=''${HOME:-} XDG_RUNTIME_DIR=''${XDG_RUNTIME_DIR:-}"
        dir=''${TMPDIR:-/build}
        while :; do
          stat -c '%u:%g %a %n' "$dir"
          [ "$dir" = / ] && break
          dir=$(dirname "$dir")
        done
      )
    '';

    meta = {
      description = "Local egress proxy for coding harnesses";
      license = lib.licenses.unlicense;
      mainProgram = "airlock";
    };
    passthru =
      rustPlatform.passthru
      // {
        updateTargetExempt = "built from the in-repo workspace; no upstream release";
      };
  }
