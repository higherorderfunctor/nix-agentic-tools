# The CPA Manager Plus 2.x candidate: `cpamp`, `cpamp-ingress` and
# `cpamp-launcher` from one source archive of the release ./release.nix
# selects. The published recipe exposes them as passthru; a leaf under
# `packages/` would publish them. ../sources-v2.json pins them, and only
# `cpamp.passthru.updateScript` writes it. The binaries stay regular files,
# never wrapped or symlinked: the user-mode launcher executes nothing else.
# cspell:ignore buildid buildinfo seakee trimpath
{
  lib,
  packageLib,
  pkgs,
  repoPath,
}: let
  release = import ./release.nix {inherit packageLib pkgs;};
  sources = builtins.fromJSON (builtins.readFile ../sources-v2.json);
  sourcesFile = repoPath ../sources-v2.json;
  inherit (sources) version;
  goFloor = sources.goFloor or packageLib.goFloorUnknown;
  src = pkgs.fetchzip {
    name = "cpamp-${version}-source";
    url = "https://github.com/${release.repo}/archive/${release.tagPrefix}${version}.tar.gz";
    hash = sources.srcHash or lib.fakeHash;
  };
  inherit
    (packageLib.mkGoToolchain {
      floor = goFloor;
      inherit pkgs;
      pname = "cpamp";
    })
    buildGoModule
    ;
  # Restores srcHash, then goFloor, then the Manager's vendorHash.
  managerUpdate = packageLib.mkGoUpdateExtract {
    attr = "cpa-manager-plus.passthru.cpamp";
    goModPath = "apps/manager-server/go.mod";
    inherit pkgs sourcesFile;
    pname = "cpamp";
    srcFromSidecar = true;
  };
  fixLauncherVendorHash = packageLib.mkHashFix {
    attr = "cpa-manager-plus.passthru.cpampLauncher";
    name = "launcher-vendor";
    inherit pkgs sourcesFile;
    pname = "cpamp-launcher";
    targets = [(packageLib.hashFixTargets.goVendor // {key = "launcherVendorHash";})];
  };
  # apps/<module>/cmd/<command>; `-s -w` and the version stamp follow
  # upstream's release builds, while buildGoModule adds `-trimpath` and
  # `-buildid=`. `stamp` is the variable that receives the version. No
  # upstream `go test` runs: the user-mode proof runs these binaries, and the
  # promotion picks a test set. Every one carries goFloor, the key
  # toolchain-provenance audits it by.
  buildCpampBinary = {
    command ? pname,
    module,
    pname,
    stamp ? null,
    ...
  } @ args:
    buildGoModule (builtins.removeAttrs args ["command" "module" "stamp"]
      // {
        inherit src version;
        modRoot = "apps/${module}";
        subPackages = ["cmd/${command}"];
        env.CGO_ENABLED = "0";
        ldflags = ["-s" "-w"] ++ lib.optional (stamp != null) "-X ${stamp}=${version}";
        doCheck = false;
        passthru = {inherit goFloor;} // args.passthru or {};
        meta = {
          homepage = "https://github.com/${release.repo}";
          license = lib.licenses.mit;
          mainProgram = pname;
        };
      });
in {
  cpamp = buildCpampBinary {
    command = "cpa-manager-plus";
    module = "manager-server";
    pname = "cpamp";
    stamp = "github.com/seakee/cpa-manager-plus/apps/manager-server/internal/buildinfo.Version";
    vendorHash = sources.vendorHash or lib.fakeHash;
    # Scoped: buildGoModule's own phases read unset variables, so a leaked
    # `set -u` fails the build. Renamed, not linked, to upstream's name.
    postInstall = ''
      (
      set -euETo pipefail
      shopt -s inherit_errexit 2>/dev/null || :
      mv "$out/bin/cpa-manager-plus" "$out/bin/cpamp"
      )
    '';
    doInstallCheck = true;
    installCheckPhase = ''
      set -euETo pipefail
      shopt -s inherit_errexit 2>/dev/null || :
      runHook preInstallCheck
      test "$("$out/bin/cpamp" --version)" = "${version}"
      runHook postInstallCheck
    '';
    passthru = {
      inherit fixLauncherVendorHash;
      inherit (managerUpdate) fixGoFloor fixVendorHash;
      goUpdateExtract = managerUpdate.extract;
      updateScript = packageLib.mkUpdateScript {
        extraExtract = ''
          ${managerUpdate.extract}
          ${fixLauncherVendorHash}
        '';
        inherit pkgs sourcesFile;
        platforms = {};
        pname = "cpamp";
        versionCheck.cmd = release.versionCheck;
      };
    };
  };
  cpampIngress = buildCpampBinary {
    module = "ingress";
    pname = "cpamp-ingress";
    # The module requires nothing, so it has no vendor tree.
    vendorHash = null;
  };
  cpampLauncher = buildCpampBinary {
    module = "runtime-supervisor";
    pname = "cpamp-launcher";
    stamp = "main.Version";
    vendorHash = sources.launcherVendorHash or lib.fakeHash;
  };
}
