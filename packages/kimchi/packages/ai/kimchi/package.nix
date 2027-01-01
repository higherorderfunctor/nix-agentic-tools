# Build the release source and its proxy helper with pinned Nix toolchains.
# Keep upstream's bin/ + share/ layout: the compiled CLI resolves its assets
# relative to the executable, including when the module wraps that executable.
{
  externalizedExtensions ? import ../../../externalized-extensions.nix,
  extractedLib,
  fd,
  packageLib,
  pkgs,
  repoPath,
  ripgrep,
  ...
}: let
  inherit (pkgs) fetchzip lib;
  pnpm = pkgs.ai.generic.pnpm_10;
  sources = builtins.fromJSON (builtins.readFile ../../../sources.json);
  sourcesFile = repoPath ../../../sources.json;
  extraction = sources.extraction or (throw "kimchi: missing extraction source pins");
  typescriptModule = import ../../../lib/typescript.nix pkgs;
  goFloor = sources.goFloor or packageLib.goFloorUnknown;
  goModPath = "tools/proxy-helper/go.mod";

  # Every extraction pin is a gzip tarball, but a lockfile can resolve one to a
  # codeload URL ending in a bare commit, which unpackFile cannot recognize.
  fetchExtraction = source:
    fetchzip {
      inherit (source) hash url;
      extension = "tar.gz";
    };
  # A fixed-output store path is a function of its name and declared hash
  # only. fetchzip defaults to the unversioned name "source" and
  # fetchPnpmDeps to "<pname>-pnpm-deps", so a bump that leaves a hash
  # untouched resolves to the previous release's cached output and is never
  # re-verified. Putting the version in the name moves the path on every
  # bump, forcing a fetch that checks the hash. The Go vendor FOD needs
  # nothing: buildGoModule already names it <pname>-<version>-go-modules.
  versionedName = "kimchi-${sources.version}";

  # One release pin feeds the patched build/settings tree and the release
  # tree retained by CodeQL, the egress scanner and surface judgments.
  kimchiSource = fetchzip {
    name = "${versionedName}-source";
    inherit (extraction.kimchiSource) hash url;
  };
  # CodeQL and the workflow runtime verify the same dependency patch map.
  patchedDependencies =
    pkgs.runCommand "kimchi-patched-dependencies-${sources.version}.json" {
      nativeBuildInputs = [pkgs.jq pkgs.yq-go];
    } ''
      set -euETo pipefail
      shopt -s inherit_errexit 2>/dev/null || :
      yq -o=json '.patchedDependencies' ${kimchiSource}/pnpm-workspace.yaml \
        | jq -e 'if type == "object" and length > 0 then . else error("pnpm-workspace.yaml: patchedDependencies must be a non-empty mapping") end' > "$out"
    '';
  kimchiBridgePackage = fetchExtraction extraction.kimchiBridgeSource;
  # The build reads package.json's bridge pin into
  # share/kimchi/bridge/lib/worker.build; installCheckPhase holds it to this.
  bridgeCommit = lib.last (lib.splitString "/" extraction.kimchiBridgeSource.url);
  piAgentCorePackage = fetchExtraction extraction.piAgentCorePackage;
  piAiPackage = fetchExtraction extraction.piAiPackage;
  piMcpAdapterPackage = fetchExtraction extraction.piMcpAdapterPackage;
  piPackage = fetchExtraction extraction.piPackage;
  piTuiPackage = fetchExtraction extraction.piTuiPackage;
  typeboxPackage = fetchExtraction extraction.typeboxPackage;
  extractionSources = {
    kimchi = kimchiSource;
    kimchiBridge = kimchiBridgePackage;
    pi = piPackage;
    piAgentCore = piAgentCorePackage;
    piAi = piAiPackage;
    piMcpAdapter = piMcpAdapterPackage;
    piTui = piTuiPackage;
    typebox = typeboxPackage;
  };
  # The kimchi-bridge files Kimchi can load (extract/bridge-closure.mjs):
  # `tree` for the CodeQL database, `files` for scan.mjs.
  bridgeClosure =
    pkgs.runCommand "kimchi-bridge-closure-${sources.version}" {
      nativeBuildInputs = [pkgs.nodejs];
    } ''
      set -euETo pipefail
      shopt -s inherit_errexit 2>/dev/null || :
      mkdir -p "$out/tree"
      node ${../../../extract/bridge-closure.mjs} \
        ${typescriptModule} \
        ${kimchiBridgePackage} "$out/files"
      cd ${kimchiBridgePackage}
      xargs -a "$out/files" cp --parents --no-preserve=mode -t "$out/tree" package.json
    '';
  externalizeExtensions = import ../../../lib/externalizeExtensions.nix {inherit externalizedExtensions lib;};

  # Extend upstream's dependency-owned patch before either pnpm consumer sees
  # the source. Rehash every reference (including peer snapshots) without
  # regenerating unrelated lock resolutions. Registry tarball bytes stay intact.
  piPatchPath = "patches/@earendil-works__pi-coding-agent@${extraction.piPackage.version}.patch";
  patchedSource = pkgs.applyPatches {
    src = kimchiSource;
    # Apply source patches once for both the build and settings extractor.
    inherit (packageLib) patchFlags;
    patches = [
      ./command-shell.patch
      ./disable-self-update.patch
      ./keep-telemetry-opt-out.patch
      ./remote-feature-toggles.patch
      ./session-name-model.patch
      ./store-skills.patch
    ];
    postPatch = ''
      set -euETo pipefail
      shopt -s inherit_errexit 2>/dev/null || :
      old_pi_patch_hash=$(sha256sum ${lib.escapeShellArg piPatchPath} | cut -d ' ' -f 1)
      cat ${./extension-package-warnings.patch} ${./package-identity.patch} >> ${lib.escapeShellArg piPatchPath}
      new_pi_patch_hash=$(sha256sum ${lib.escapeShellArg piPatchPath} | cut -d ' ' -f 1)
      substituteInPlace pnpm-lock.yaml \
        --replace-fail "$old_pi_patch_hash" "$new_pi_patch_hash"
    '';
  };

  # The release's CodeQL database and its query runner: ../../../lib/codeql.nix.
  codeql = import ../../../lib/codeql.nix {
    engine = pkgs.ai.devTools.codeql.codeql-javascript;
    inherit (extractionSources) kimchi;
    # TypeBox 1.3.27 supplies pi declarations to extract.mjs; Kimchi runs 1.3.7.
    dependencies = ["${bridgeClosure}/tree"] ++ builtins.attrValues (builtins.removeAttrs extractionSources ["kimchi" "kimchiBridge" "typebox"]);
    inherit patchedDependencies pkgs;
    inherit (sources) version;
  };
  # The `network` fact: ../../../lib/network.nix.
  network = import ../../../lib/network.nix {inherit codeql pkgs;};
  requestEvidence = import ../../../lib/request-evidence.nix {inherit codeql network pkgs;};
  # The `environment` surface (../../../extract/environment.nix) and the
  # `network` fact come from the database; extract.mjs reads declarations
  # from patchedSource. scan.mjs adds egressScan over the original pinned
  # Kimchi, bridge-closure and pi trees below. The engine runs on
  # x86_64-linux only, which is the one system every facts.json row
  # declares, so the raw exists on that system alone.
  codeqlFacts = {
    environment = (import ../../../extract/environment.nix {inherit codeql pkgs;}).surface;
    network = network.fact;
    regionRegistry = "${requestEvidence.facts}/regionRegistry.json";
    requestCallers = "${requestEvidence.facts}/requestCallers.json";
    requestGuards = "${requestEvidence.facts}/requestGuards.json";
    resourceDefinitions = "${requestEvidence.facts}/resourceDefinitions.json";
  };
  # scan.mjs and the report.mjs it imports, without generate.mjs: a
  # generator-only edit must not rebuild the extraction.
  egressScanner = let
    dir = ../../../extract/egress;
  in
    lib.fileset.toSource {
      root = dir;
      fileset = lib.fileset.unions [(dir + "/report.mjs") (dir + "/scan.mjs")];
    };
  # The pins scan.mjs reads; build-only fields such as vendorHash stay out
  # so editing them does not rebuild the extraction.
  scannerPins = pkgs.writeText "kimchi-scanner-pins.json" (builtins.toJSON {
    inherit extraction;
    inherit (sources) version;
  });
  extracted =
    pkgs.runCommand "kimchi-extracted.json" {
      nativeBuildInputs = [(lib.getBin pkgs.nix) pkgs.nodejs];
    } ''
      set -euETo pipefail
      shopt -s inherit_errexit 2>/dev/null || :
      # scan.mjs verifies the three tree pins with `nix hash path`, which needs
      # no store or daemon but is an experimental command.
      export NIX_CONFIG="experimental-features = nix-command"
      ${pkgs.nodejs}/bin/node ${egressScanner}/scan.mjs \
        --bridge ${kimchiBridgePackage} \
        --bridge-files ${bridgeClosure}/files \
        --tree ${extractionSources.kimchi} \
        --pi ${extractionSources.pi} \
        --sources ${scannerPins} \
        --typescript ${typescriptModule} \
        --out egress-scan.json
      ${pkgs.yq-go}/bin/yq -o=json '.' ${kimchiSource}/pnpm-lock.yaml > kimchi-lock.json
      ${pkgs.nodejs}/bin/node ${../../../extract/extract.mjs} \
        --annotations ${../../../extract/annotations.json} \
        --kimchi-lock kimchi-lock.json \
        --kimchi-source ${patchedSource} \
        --kimchi-source-url ${lib.escapeShellArg extraction.kimchiSource.url} \
        --kimchi-version ${sources.version} \
        --out - \
        --pi-agent-core-package ${piAgentCorePackage} \
        --pi-ai-package ${piAiPackage} \
        --pi-package ${piPackage} \
        --pi-tui-package ${piTuiPackage} \
        --typebox-package ${typeboxPackage} \
        --typescript ${typescriptModule} \
        | ${pkgs.jq}/bin/jq -S ${lib.concatStrings (lib.mapAttrsToList (name: fact: "--slurpfile ${name} ${fact} ") codeqlFacts)}--slurpfile egressScan egress-scan.json '. + ($ARGS.named | map_values(.[0]))' > "$out"
    '';

  # `mkUpdateScript` records the version alone (`platforms = {}`), so this
  # runs first and writes every hash-verified source input: the release
  # source that patchedSource patches for the build and the extractor, then
  # pi's packages and the kimchi-bridge tree.
  # The dependency fixers that follow it build against that source pin.
  refreshExtraction = ''
    kimchi_source_url="https://github.com/getkimchi/kimchi/archive/refs/tags/v$latest.tar.gz"
    kimchi_source_json=$(${pkgs.nix}/bin/nix store prefetch-file --json --unpack "$kimchi_source_url")
    kimchi_source_hash=$(${pkgs.jq}/bin/jq -er '.hash' <<< "$kimchi_source_json")
    kimchi_source_path=$(${pkgs.jq}/bin/jq -er '.storePath' <<< "$kimchi_source_json")

    pi_version=$(${pkgs.jq}/bin/jq -er \
      '.dependencies["@earendil-works/pi-coding-agent"] | strings | select(test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))' \
      "$kimchi_source_path/package.json")
    prefetch_package() {
      local package_name="$1"
      local package_version="$2"
      local variable_prefix="$3"
      local package_url="https://registry.npmjs.org/$package_name/-/''${package_name##*/}-$package_version.tgz"
      local package_json
      local package_hash
      package_json=$(${pkgs.nix}/bin/nix store prefetch-file --json --unpack "$package_url")
      package_hash=$(${pkgs.jq}/bin/jq -er '.hash' <<< "$package_json")
      printf -v "''${variable_prefix}_hash" '%s' "$package_hash"
      printf -v "''${variable_prefix}_url" '%s' "$package_url"
      printf -v "''${variable_prefix}_version" '%s' "$package_version"
    }
    prefetch_package @earendil-works/pi-coding-agent "$pi_version" pi_package
    pi_mcp_adapter_version=$(${pkgs.jq}/bin/jq -er \
      '.dependencies["pi-mcp-adapter"] | strings | select(test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))' \
      "$kimchi_source_path/package.json")
    prefetch_package pi-mcp-adapter "$pi_mcp_adapter_version" pi_mcp_adapter

    # pi's declaration packages at the versions Kimchi's lockfile resolves
    # pi's dependencies to, which is what the source build installs.
    kimchi_lock_json=$(${pkgs.yq-go}/bin/yq -o=json '.' "$kimchi_source_path/pnpm-lock.yaml")
    pi_reference=$(${pkgs.jq}/bin/jq -er \
      '.importers["."].dependencies["@earendil-works/pi-coding-agent"].version | strings' \
      <<< "$kimchi_lock_json")

    prefetch_pi_dependency() {
      local dependency_name="$1"
      local variable_prefix="$2"
      local dependency_version
      dependency_version=$(${pkgs.jq}/bin/jq -er \
        --arg reference "@earendil-works/pi-coding-agent@$pi_reference" \
        --arg name "$dependency_name" \
        '.snapshots[$reference].dependencies[$name] | strings | sub("\\(.*$"; "") | select(test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))' \
        <<< "$kimchi_lock_json")
      prefetch_package "$dependency_name" "$dependency_version" "$variable_prefix"
    }
    prefetch_pi_dependency @earendil-works/pi-agent-core pi_agent_core
    prefetch_pi_dependency @earendil-works/pi-ai pi_ai
    prefetch_pi_dependency @earendil-works/pi-tui pi_tui
    prefetch_pi_dependency typebox typebox

    # Kimchi pins its bridge by git rev; the lock records the codeload tarball
    # of that rev, which is the pin to fetch.
    bridge_reference=$(${pkgs.jq}/bin/jq -er \
      '.importers["."].dependencies["@getkimchi/kimchi-bridge"].version | strings | sub("\\(.*$"; "")' \
      <<< "$kimchi_lock_json")
    kimchi_bridge_url=$(${pkgs.jq}/bin/jq -er \
      --arg reference "@getkimchi/kimchi-bridge@$bridge_reference" \
      '.packages[$reference].resolution.tarball | strings' \
      <<< "$kimchi_lock_json")
    kimchi_bridge_hash=$(${pkgs.nix}/bin/nix store prefetch-file --json --unpack "$kimchi_bridge_url" \
      | ${pkgs.jq}/bin/jq -er '.hash')

    extraction_tmp=$(${pkgs.coreutils}/bin/mktemp)
    ${pkgs.jq}/bin/jq \
      --arg kh "$kimchi_source_hash" \
      --arg ku "$kimchi_source_url" \
      --arg kbh "$kimchi_bridge_hash" \
      --arg kbu "$kimchi_bridge_url" \
      --arg pi_agent_core_hash "$pi_agent_core_hash" \
      --arg pi_agent_core_url "$pi_agent_core_url" \
      --arg pi_agent_core_version "$pi_agent_core_version" \
      --arg pi_ai_hash "$pi_ai_hash" \
      --arg pi_ai_url "$pi_ai_url" \
      --arg pi_ai_version "$pi_ai_version" \
      --arg pi_mcp_adapter_hash "$pi_mcp_adapter_hash" \
      --arg pi_mcp_adapter_url "$pi_mcp_adapter_url" \
      --arg pi_mcp_adapter_version "$pi_mcp_adapter_version" \
      --arg ph "$pi_package_hash" \
      --arg pu "$pi_package_url" \
      --arg pv "$pi_version" \
      --arg pth "$pi_tui_hash" \
      --arg ptu "$pi_tui_url" \
      --arg ptv "$pi_tui_version" \
      --arg th "$typebox_hash" \
      --arg tu "$typebox_url" \
      --arg tv "$typebox_version" \
      '. + {extraction: {
        kimchiBridgeSource: {hash: $kbh, url: $kbu},
        kimchiSource: {hash: $kh, url: $ku},
        piAgentCorePackage: {hash: $pi_agent_core_hash, url: $pi_agent_core_url, version: $pi_agent_core_version},
        piAiPackage: {hash: $pi_ai_hash, url: $pi_ai_url, version: $pi_ai_version},
        piMcpAdapterPackage: {hash: $pi_mcp_adapter_hash, url: $pi_mcp_adapter_url, version: $pi_mcp_adapter_version},
        piPackage: {hash: $ph, url: $pu, version: $pv},
        piTuiPackage: {hash: $pth, url: $ptu, version: $ptv},
        typeboxPackage: {hash: $th, url: $tu, version: $tv}
      }}' \
      ${sourcesFile} > "$extraction_tmp"
    ${pkgs.coreutils}/bin/mv "$extraction_tmp" ${sourcesFile}
    ${pkgs.nix}/bin/nix fmt -- ${sourcesFile}
  '';

  fixPnpmDepsHash = packageLib.mkHashFix {
    attr = "kimchi";
    name = "pnpm-deps";
    inherit pkgs;
    pname = "kimchi";
    inherit sourcesFile;
    targets = [packageLib.hashFixTargets.pnpmDeps];
  };
  goUpdate = packageLib.mkGoUpdateExtract {
    attr = "kimchi.proxyHelper";
    extraAfter = "${fixPnpmDepsHash}";
    inherit goModPath sourcesFile;
    inherit pkgs;
    pname = "kimchi";
  };
in
  pkgs.stdenv.mkDerivation (finalAttrs: let
    proxyHelper =
      (packageLib.mkGoToolchain {
        floor = goFloor;
        inherit pkgs;
        pname = "kimchi-proxy-helper";
      }).buildGoModule {
        pname = "kimchi-proxy-helper";
        inherit (finalAttrs) src version;
        modRoot = "tools/proxy-helper";
        vendorHash = sources.vendorHash or lib.fakeHash;
        env.CGO_ENABLED = "0";
        ldflags = ["-s" "-w"];
        passthru = {inherit goFloor;};
        meta.mainProgram = "proxy-helper";
      };
  in {
    pname = "kimchi";
    inherit (sources) version;
    src = patchedSource;

    preBuild = ''
      cp ${./store-skills.test.ts} src/shared/skill-discovery/store-skills.test.ts
    '';

    pnpmDeps = pkgs.fetchPnpmDeps {
      # fetchPnpmDeps derives its name from pname alone; see versionedName.
      pname = versionedName;
      inherit (finalAttrs) src version;
      inherit pnpm;
      fetcherVersion = 3;
      hash = sources.pnpmDepsHash or lib.fakeHash;
    };
    nativeBuildInputs =
      [
        pkgs.ai.generic.bun
        pkgs.nodejs
        pnpm
        pkgs.pnpmConfigHook
      ]
      ++ lib.optionals pkgs.stdenv.hostPlatform.isDarwin [pkgs.rcodesign];

    # macOS codesign is not available in Nix's build sandbox. Use the same
    # ad-hoc signature repair as nixpkgs' Bun package.
    #
    # Upstream rewrote this block in 1.1.25: the signing commands interpolate a
    # `binaryPath` local instead of `dist/bin/${target.binaryName}` inline, and
    # the ad-hoc path gained a `codesign --verify` step. All three calls invoke
    # Apple's `codesign`, so all three must be replaced. `--replace-fail` turns a
    # pattern that stops matching into a build error instead of a silent skip
    # that would ship an unusable signature.
    postPatch =
      ''
        set -euETo pipefail
        shopt -s inherit_errexit 2>/dev/null || :
      ''
      + externalizeExtensions
      + lib.optionalString pkgs.stdenv.hostPlatform.isDarwin ''
        substituteInPlace scripts/build-binary.js \
          --replace-fail 'run("codesign (strip)", `codesign --remove-signature ''${binaryPath}`)' \
            'run("codesign (rcodesign linker-signed)", `rcodesign sign --code-signature-flags linker-signed ''${binaryPath}`)' \
          --replace-fail 'run("codesign (ad-hoc)", `codesign -s - ''${binaryPath}`)' "" \
          --replace-fail 'run("codesign (verify)", `codesign --verify -v ''${binaryPath}`)' ""
      '';

    # Bun's compiled module graph is part of the executable. Generic ELF
    # rewriting and stripping must not alter it after compilation.
    dontPatchELF = true;
    dontStrip = true;
    env.HUSKY = "0";
    # Node sizes its default heap from host memory. From 1.21.0 the build's
    # `tsc --noEmit` step exceeds that default on the 7 GB macOS runners, so
    # pin the heap Linux hosts already get by default.
    env.NODE_OPTIONS = "--max-old-space-size=4096";

    buildPhase = ''
      runHook preBuild
      node scripts/set-version.js v${finalAttrs.version}
      node scripts/patch-pi-ai-oauth.js
      substituteInPlace node_modules/@earendil-works/pi-coding-agent/dist/utils/tools-manager.js \
        --replace-fail $'export function getToolPath(tool) {\n    const config = TOOLS[tool];\n    if (!config)\n        return null;' \
          $'export function getToolPath(tool) {\n    if (tool === "fd")\n        return "${fd}/bin/fd";\n    if (tool === "rg")\n        return "${ripgrep}/bin/rg";\n    const config = TOOLS[tool];\n    if (!config)\n        return null;'
      mkdir -p tools/proxy-helper/bin
      cp ${proxyHelper}/bin/proxy-helper tools/proxy-helper/bin/proxy-helper
      CI=1 node scripts/build-binary.js
      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall
      mkdir -p "$out"
      cp -r dist/bin dist/share "$out/"
      runHook postInstall
    '';

    doCheck = true;
    # prompt-enrichment.test.ts reads the branch and remotes of repositories it creates.
    nativeCheckInputs = [pkgs.git];
    checkPhase = ''
      runHook preCheck
      pnpm exec vitest run --maxWorkers=2 \
        src/extensions/prompt-construction/prompt-enrichment.test.ts \
        src/extensions/session-name.test.ts \
        src/shared/skill-discovery/resolve-skill-roots.disables-skills.test.ts \
        src/shared/skill-discovery/resolve-skill-roots.requires-resource.test.ts \
        src/shared/skill-discovery/resolve-skill-roots.test.ts \
        src/shared/skill-discovery/store-skills.test.ts
      runHook postCheck
    '';

    doInstallCheck = true;
    installCheckPhase = ''
      runHook preInstallCheck
      export KIMCHI_TELEMETRY_ENABLED=0
      version_output=$(timeout 30 "$out/bin/kimchi" --version)
      printf '%s\n' "$version_output"
      test "$version_output" = '${finalAttrs.version}'
      "$out/share/kimchi/bin/proxy-helper" --help > /dev/null
      test -f "$out/share/kimchi/theme/dark.json"
      test -f "$out/share/kimchi/export-html/template.html"
      test -f "$out/share/kimchi/skills/improve/SKILL.md"
      # A build without the reconciliation worker silently runs it in-process.
      test -f "$out/share/kimchi/bridge/lib/worker.mjs"
      test "$(cat "$out/share/kimchi/bridge/lib/worker.build")" = '${bridgeCommit}'
      # The release's own check: the worker refuses a mismatched build and
      # completes its handshake under the built binary, offline.
      node scripts/verify-bridge-worker.mjs --bin "$out/bin/kimchi" --share "$out/share/kimchi"
      runHook postInstallCheck
    '';

    passthru =
      {
        inherit codeql externalizedExtensions externalizeExtensions fixPnpmDepsHash goFloor goModPath network patchedDependencies proxyHelper requestEvidence;
        inherit (goUpdate) fixGoFloor fixVendorHash;
        extractedRules = import ../../../extract/rules.nix {
          inherit extractedLib pkgs;
          inherit ((extractedLib {inherit pkgs;}).load {dir = ../../../extracted;}) aggregate;
        };
        # Report and judgment inputs select this owner without rebuilding extraction or
        # depending on the committed facts/report that CI writes back.
        extractedSelectionInput = lib.fileset.toSource {
          root = ../../../../..;
          fileset = lib.fileset.unions [
            ../../../../../checks/references/kimchi-egress-report.nix
            ../../../checks/fixtures/surface-judgments
            ../../../checks/kimchi-surface-judgments.nix
            ../../../checks/surface-judgments.test.mjs
            ../../../extract/egress/generate.mjs
            ../../../extract/egress/regenerate.sh
            ../../../extract/egress/report.mjs
            ../../../extract/judgments
            ../../../surface-judgments.json
          ];
        };
        inherit extractionSources patchedSource;
        extractionSourceUrls.kimchi = extraction.kimchiSource.url;
        goUpdateExtract = goUpdate.extract;
        updateScript = packageLib.mkUpdateScript {
          # The source pin lives in the extraction block, so the release
          # version is the only thing mkUpdateScript itself records.
          extraExtract = ''
            ${refreshExtraction}
            ${goUpdate.extract}
          '';
          inherit pkgs;
          platforms = {};
          pname = "kimchi";
          inherit sourcesFile;
          versionCheck.cmd = packageLib.ghLatestVersionCmd {
            inherit pkgs;
            repo = "getkimchi/kimchi";
          };
        };
      }
      // lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
        inherit extracted;
      };
    meta = {
      description = "Kimchi — coding agent CLI powered by Cast AI";
      homepage = "https://github.com/getkimchi/kimchi";
      license = lib.licenses.asl20;
      mainProgram = "kimchi";
      platforms = ["aarch64-darwin" "x86_64-linux"];
    };
  })
