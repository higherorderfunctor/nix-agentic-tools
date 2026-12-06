# cspell:ignore buildinfo httpapi seakee
{
  extractedLib,
  packageLib,
  pkgs,
  repoPath,
  ...
}: let
  inherit (pkgs) fetchzip lib;
  pname = "cpa-manager-plus";
  sources = builtins.fromJSON (builtins.readFile ../../../../sources.json);
  sourcesFile = repoPath ../../../../sources.json;
  inherit (sources) version;
  # The patched tree is `src` itself, so the web app, the server, the
  # extractor and the settings check (which copy `package.src`) all read it.
  src = pkgs.applyPatches {
    src = fetchzip {
      name = "${pname}-${version}-source";
      url = "https://github.com/seakee/CPA-Manager-Plus/archive/v${version}.tar.gz";
      hash = sources.srcHash or lib.fakeHash;
      postFetch = ''
        set -euETo pipefail
        shopt -s inherit_errexit 2>/dev/null || :
        ${lib.getExe pkgs.npm-lockfile-fix} "$out/package-lock.json"
      '';
    };
    patches = [
      ../../../../patches/default-theme.patch
      ../../../../patches/passthrough-view.patch
    ];
    # A release that moves the patched context fails here, loudly.
    inherit (packageLib) patchFlags;
  };
  modRoot = "apps/manager-server";
  goModPath = "${modRoot}/go.mod";
  npmDepsFix = packageLib.mkNpmDepsFix {
    attr = "${pname}.frontend";
    inherit pkgs pname sourcesFile;
  };
  extraction = extractedLib {inherit pkgs;};
  # The operations guide moved out of the release archive in 1.14.11.
  # This docs commit matches the guide previously bundled with 1.14.10.
  operationsGuideRev = "c90e1d9116641b0e07ccc8d5433546d917740a8e";
  operationsGuideSourcesFile = ../../../../operations-guide-sources.json;
  operationsGuideSources = builtins.fromJSON (builtins.readFile operationsGuideSourcesFile);
  operationsGuide = pkgs.fetchurl {inherit (operationsGuideSources.src) url hash;};
  operationsGuideUpdate = packageLib.mkUpdateScript {
    inherit pkgs;
    pname = "${pname}-operations-guide";
    sourcesFile = repoPath operationsGuideSourcesFile;
    # Rebuild a missing or stale guide pin even when the release is unchanged.
    alwaysPrefetch = true;
    platforms.src = rev: "https://raw.githubusercontent.com/cpamp-hq/docs/${rev}/en/operations/manager-server.md";
    versionCheck.cmd = "printf '%s\\n' ${operationsGuideRev}";
  };
  goUpdate = packageLib.mkGoUpdateExtract {
    attr = pname;
    inherit goModPath pkgs pname sourcesFile;
  };
  releaseUpdate = packageLib.mkUpdateScript {
    extraExtract = ''
      ${npmDepsFix}
      ${goUpdate.extract}
    '';
    inherit pkgs pname sourcesFile;
    platforms = {};
    versionCheck.cmd = packageLib.ghLatestVersionCmd {
      inherit pkgs;
      repo = "seakee/CPA-Manager-Plus";
    };
  };
  frontend = pkgs.buildNpmPackage {
    pname = "${pname}-web";
    inherit src version;
    npmDepsFetcherVersion = 2;
    npmDepsHash = sources.npmDepsHash or lib.fakeHash;
    env.VERSION = version;
    # The patches' own tests and the upstream test they extend; upstream's full
    # suite has a date-dependent failure (DemoPage.test.tsx) on 1.14.7.
    doCheck = true;
    checkPhase = ''
      set -euETo pipefail
      shopt -s inherit_errexit 2>/dev/null || :
      runHook preCheck
      npm --workspace apps/web exec -- vitest run \
        src/components/providers/PassthroughTable/PassthroughTable.test.tsx \
        src/features/aiProviders/AiProvidersPage.test.tsx \
        src/features/monitoring/services/monitoringMetaService.test.ts \
        src/services/api/passthrough.test.ts \
        src/stores/useThemeStore.test.ts
      runHook postCheck
    '';
    installPhase = ''
      set -euETo pipefail
      shopt -s inherit_errexit 2>/dev/null || :
      runHook preInstall
      install -Dm644 -t "$out" apps/web/dist/{apple-touch-icon.png,favicon.ico,index.html}
      mv "$out/index.html" "$out/management.html"
      runHook postInstall
    '';
  };
  goFloor = sources.goFloor or packageLib.goFloorUnknown;
  inherit
    (packageLib.mkGoToolchain {
      floor = goFloor;
      inherit pkgs pname;
    })
    buildGoModule
    ;
  package = buildGoModule {
    inherit modRoot pname src version;
    vendorHash = sources.vendorHash or lib.fakeHash;
    subPackages = ["cmd/cpa-manager-plus"];
    env.CGO_ENABLED = "0";
    ldflags = [
      "-X github.com/seakee/cpa-manager-plus/apps/manager-server/internal/buildinfo.Version=${version}"
    ];
    # Scoped: buildGoModule's own buildPhase reads the unset
    # $excludedPackages, so a leaked `set -u` fails the build.
    preBuild = ''
      (
      set -euETo pipefail
      shopt -s inherit_errexit 2>/dev/null || :
      cp ${frontend}/* internal/httpapi/web/
      )
    '';
    doInstallCheck = true;
    installCheckPhase = ''
      set -euETo pipefail
      shopt -s inherit_errexit 2>/dev/null || :
      runHook preInstallCheck
      test "$("$out/bin/cpa-manager-plus" --version)" = "${version}"
      runHook postInstallCheck
    '';
    passthru = {
      inherit frontend goFloor goModPath;
      inherit (goUpdate) fixGoFloor fixVendorHash;
      extracted = extraction.goTestExtract {
        env.NAT_OPERATIONS_GUIDE = toString operationsGuide;
        inherit package;
        packagePath = "internal/config";
        testFile = ../../../../extract/config_test.go;
      };
      goUpdateExtract = goUpdate.extract;
      fixNpmDepsHash = npmDepsFix;
      updateScript = pkgs.writeShellScript "update-${pname}-sources" ''
        set -euETo pipefail
        shopt -s inherit_errexit 2>/dev/null || :

        ${releaseUpdate}
        ${operationsGuideUpdate}
      '';
    };
    meta = {
      description = "CPA Manager Plus dashboard and management server";
      homepage = "https://github.com/seakee/CPA-Manager-Plus";
      license = lib.licenses.mit;
      mainProgram = pname;
    };
  };
in
  package
