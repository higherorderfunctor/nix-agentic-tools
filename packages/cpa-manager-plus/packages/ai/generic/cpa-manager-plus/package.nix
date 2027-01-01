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
  repo = "seakee/CPA-Manager-Plus";
  tagPrefix = "v";
  # The patched tree is `src` itself, so the web app, the server, the
  # extractor and the settings check (which copy `package.src`) all read it.
  src = pkgs.applyPatches {
    src = fetchzip {
      name = "${pname}-${version}-source";
      url = "https://github.com/${repo}/archive/${tagPrefix}${version}.tar.gz";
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
  # Since 1.14.11 the guide lives in a docs repository that has no tags.
  docsRepo = "cpamp-hq/docs";
  guidePath = "en/operations/manager-server.md";
  # The pin reads one docs branch, written for one release major; a release
  # on another major stops the update until both are revised together.
  guideBranch = "main";
  guideMajor = "1";
  operationsGuide = pkgs.fetchurl {inherit (sources.extraction.operationsGuide) hash url;};
  # Pins the guide the release $latest shipped with: the last docs commit
  # changing it before the release was published. Runs first in extraExtract,
  # so a failed lookup stops the update before the slower hash fixers build.
  # The API calls send the sweep's exported GITHUB_TOKEN when set: the
  # unauthenticated limit is shared by every job on a hosted runner's IP. The
  # header goes through a file so the token stays out of curl's argv.
  pinOperationsGuide = ''
    github_api() {
      if [ -n "''${GITHUB_TOKEN:-}" ]; then
        ${pkgs.curl}/bin/curl -fsSL -H @<(printf 'Authorization: Bearer %s\n' "$GITHUB_TOKEN") "https://api.github.com/$1"
      else
        ${pkgs.curl}/bin/curl -fsSL "https://api.github.com/$1"
      fi
    }
    case $latest in
      ${guideMajor}.*) ;;
      *)
        echo "${pname} $latest: the guide pin follows docs ${guideBranch}, the ${guideMajor}.x line" >&2
        false
        ;;
    esac
    published_at=$(github_api "repos/${repo}/releases/tags/${tagPrefix}$latest" \
      | ${pkgs.jq}/bin/jq -er '.published_at')
    guide_rev=$(github_api "repos/${docsRepo}/commits?sha=${guideBranch}&path=${guidePath}&until=$published_at&per_page=1" \
      | ${pkgs.jq}/bin/jq -er '.[0].sha')
    guide_url="https://raw.githubusercontent.com/${docsRepo}/$guide_rev/${guidePath}"
    guide_hash=$(${pkgs.nix}/bin/nix store prefetch-file --json "$guide_url" | ${pkgs.jq}/bin/jq -er '.hash')
    guide_tmp=$(${pkgs.coreutils}/bin/mktemp)
    ${pkgs.jq}/bin/jq --arg hash "$guide_hash" --arg url "$guide_url" \
      '.extraction.operationsGuide = {hash: $hash, url: $url}' "${sourcesFile}" > "$guide_tmp"
    ${pkgs.coreutils}/bin/mv "$guide_tmp" "${sourcesFile}"
  '';
  goUpdate = packageLib.mkGoUpdateExtract {
    attr = pname;
    inherit goModPath pkgs pname sourcesFile;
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
  # The private 2.x build, pinned by its own sidecar and updater; this
  # package stays on the 1.x release until the 2.x line is promoted.
  candidate = import ../../../../lib/candidate.nix {inherit lib packageLib pkgs repoPath;};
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
      inherit (candidate) cpamp cpampIngress cpampLauncher;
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
      updateScript = packageLib.mkUpdateScript {
        extraExtract = ''
          ${pinOperationsGuide}
          ${npmDepsFix}
          ${goUpdate.extract}
        '';
        inherit pkgs pname sourcesFile;
        platforms = {};
        versionCheck.cmd = packageLib.ghLatestVersionCmd {
          inherit pkgs repo tagPrefix;
        };
      };
    };
    meta = {
      description = "CPA Manager Plus dashboard and management server";
      homepage = "https://github.com/${repo}";
      license = lib.licenses.mit;
      mainProgram = pname;
    };
  };
in
  package
