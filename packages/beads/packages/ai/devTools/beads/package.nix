# beads — stable `bd` releases and their paired Dolt runtime on one repository
# update cadence. The bases are nixpkgs' beads and Dolt recipes, so their build
# inputs and package mechanics remain upstream-owned. This overlay changes both
# pins atomically and extends Beads' ONE inherited wrapper with telemetry
# controls; it never wraps the already-wrapped result again.
# cspell:ignore dolthub envfile gastownhall
{
  pkgs,
  packageLib,
  repoPath,
  ...
}: let
  inherit (pkgs) fetchzip lib;
  vu = packageLib;

  beadsSources = builtins.fromJSON (builtins.readFile ../../../../sources.json);
  beadsSourcesFile = repoPath ../../../../sources.json;
  doltSources = builtins.fromJSON (builtins.readFile ../../../../dolt-sources.json);
  doltSourcesFile = repoPath ../../../../dolt-sources.json;

  beadsGoUpdate = vu.mkGoUpdateExtract {
    attr = "beads";
    inherit pkgs;
    pname = "beads";
    sourcesFile = beadsSourcesFile;
  };
  beadsFixGoFloor = beadsGoUpdate.fixGoFloor;
  beadsFixVendorHash = beadsGoUpdate.fixVendorHash;

  beadsGoFloor = beadsSources.goFloor or vu.goFloorUnknown;

  doltGoUpdate = vu.mkGoUpdateExtract {
    attr = "beads.dolt";
    goModPath = "go/go.mod";
    inherit pkgs;
    pname = "beads-dolt";
    sourcesFile = doltSourcesFile;
  };
  doltFixGoFloor = doltGoUpdate.fixGoFloor;
  doltFixVendorHash = doltGoUpdate.fixVendorHash;

  doltGoFloor = doltSources.goFloor or vu.goFloorUnknown;

  doltUpdateScript = vu.ghArchiveUpdateScript {
    # ORDER is owned by `vu.mkGoUpdateExtract`, not restated here. It was
    # restated here, and it was wrong: the vendor fixer compiles Go and
    # so must follow the floor fixer.
    extraExtract = "${doltGoUpdate.extract}";
    inherit pkgs;
    pname = "beads-dolt";
    repo = "dolthub/dolt";
    sourcesFile = doltSourcesFile;
  };

  dolt = ((vu.mkGoToolchain {
      floor = doltGoFloor;
      inherit pkgs;
      pname = "beads-dolt";
    }).overridePackage
    pkgs.dolt)
    .overrideAttrs (prev: {
    inherit (doltSources) version;
    src = fetchzip {inherit (doltSources.src) url hash;};
    vendorHash = doltSources.vendorHash or lib.fakeHash;
    passthru =
      (prev.passthru or {})
      // {
        fixGoFloor = doltFixGoFloor;
        fixVendorHash = doltFixVendorHash;
        goUpdateExtract = doltGoUpdate.extract;
        goFloor = doltGoFloor;
        updateScript = doltUpdateScript;
      };
  });

  beadsUpdateScript = vu.ghArchiveUpdateScript {
    # ORDER is owned by `vu.mkGoUpdateExtract`, not restated here. It was
    # restated here, and it was wrong: the vendor fixer compiles Go and
    # so must follow the floor fixer.
    extraExtract = "${beadsGoUpdate.extract}";
    inherit pkgs;
    pname = "beads";
    repo = "gastownhall/beads";
    sourcesFile = beadsSourcesFile;
  };

  fixVendorHash = pkgs.writeShellScript "fix-vendor-beads-pair" ''
    set -euETo pipefail
    shopt -s inherit_errexit 2>/dev/null || :

    ${beadsFixVendorHash}
    ${doltFixVendorHash}
  '';

  updateScript = pkgs.writeShellScript "update-beads-pair" ''
    set -euETo pipefail
    shopt -s inherit_errexit 2>/dev/null || :

    ${beadsUpdateScript}
    ${doltUpdateScript}
  '';
in
  (((vu.mkGoToolchain {
      floor = beadsGoFloor;
      inherit pkgs;
      pname = "beads";
    }).overridePackage
    pkgs.beads).override {inherit dolt;})
  .overrideAttrs (prev: let
    # The Linux Nix sandbox root can have the kernel's overflow UID. Beads
    # correctly refuses CA files below an ancestor not owned by root or the
    # running user. Give the checks a fresh, user-owned root inside the Nix
    # sandbox, without changing the binary under test or its trust checks.
    checkRoot = pkgs.buildPackages.writeShellScript "beads-check-root" ''
      set -eu
      owner="$("${pkgs.buildPackages.coreutils}/bin/stat" -c %u /)"
      uid="$("${pkgs.buildPackages.coreutils}/bin/id" -u)"
      if [ "$owner" = 0 ] || [ "$owner" = "$uid" ]; then
        exec "$@"
      fi
      read -r overflow < /proc/sys/kernel/overflowuid
      if [ "$owner" != "$overflow" ]; then
        exec "$@"
      fi
      test -n "$NIX_BUILD_TOP"
      test "$NIX_BUILD_TOP" != /
      # Reuse only paths already visible to the build. A failed namespace
      # launch fails the test; there is no less isolated fallback.
      exec ${pkgs.buildPackages.bubblewrap}/bin/bwrap \
        --unshare-user \
        --ro-bind /nix/store /nix/store \
        --ro-bind-try /bin /bin \
        --ro-bind /etc /etc \
        --dev-bind /dev /dev \
        --ro-bind /proc /proc \
        --bind "$NIX_BUILD_TOP" "$NIX_BUILD_TOP" \
        --bind-try /tmp /tmp \
        --chdir "$PWD" \
        -- "$@"
    '';
    wrapperAnchor = "wrapProgram $out/bin/bd";
    wrapperWithTelemetry = ''
      wrapProgram $out/bin/bd \
        --set BD_DISABLE_EVENT_FLUSH 1 \
        --set BD_DISABLE_METRICS 1 \
        --set DOLT_DISABLE_EVENT_FLUSH 1'';
  in {
    inherit (beadsSources) version;
    src = fetchzip {inherit (beadsSources.src) url hash;};
    vendorHash = beadsSources.vendorHash or lib.fakeHash;

    # The server-ownership checks inspect a real child process. Supply the
    # platform's ps rather than relying on the build sandbox's PATH.
    nativeCheckInputs =
      (prev.nativeCheckInputs or [])
      ++ lib.optionals pkgs.stdenv.hostPlatform.isLinux [pkgs.procps]
      ++ lib.optionals pkgs.stdenv.hostPlatform.isDarwin [
        pkgs.darwin.ps
        pkgs.lsof
      ];

    # Git executes these fixture hooks directly. Their shebangs are emitted
    # during the tests, so patchShebangs cannot find them in the source tree.
    # Use the build shell without changing the hooks installed by bd.
    preCheck =
      (prev.preCheck or "")
      + ''
        (
        set -euETo pipefail
        shopt -s inherit_errexit 2>/dev/null || :
        # Each test simulates a fresh process; keep the warning cache in
        # production, but isolate these assertions from earlier fixtures.
        for name in \
          TestLoadBeadsEnvFileRejectsCommands \
          TestLoadBeadsEnvFileRefusesVariableExpansion \
          TestPlantedEnvFileCannotRunCredentialCommand \
          TestPlantedEnvFileCannotChooseDiagnosticsOutputFiles; do
          declaration="func $name(t *testing.T) {"
          substituteInPlace cmd/bd/envfile_test.go \
            --replace-fail "$declaration" "$declaration"$'\n\tbeadsEnvIgnoredWarned.Clear()\n\tt.Cleanup(beadsEnvIgnoredWarned.Clear)'
        done
        substituteInPlace cmd/bd/hook_index_env_test.go \
          --replace-fail '#!/usr/bin/env sh' '#!${pkgs.runtimeShell}' \
          --replace-fail '#!/bin/sh' '#!${pkgs.runtimeShell}'
        )
      '';

    # This test installs `#!/usr/bin/env sh` hooks and then asks git to execute
    # them while creating a worktree. The Nix build sandbox intentionally has
    # no `/usr/bin/env`, so the hook fails before exercising Beads' worktree
    # path assertion. Preserve nixpkgs' existing skip regex and extend it at
    # the one anchored seam; fail evaluation if that upstream shape moves.
    # Newer nixpkgs also skips this test, so do not add it twice.
    checkFlags = let
      inherited = prev.checkFlags or [];
      skippedTest = "TestInstallHooksBeads_WorktreeAccess";
      # Count every Go spelling, including a flag whose regex is the next arg.
      isSkipFlag = flag:
        lib.elem flag ["-skip" "--skip" "-test.skip" "--test.skip"]
        || lib.any (prefix: lib.hasPrefix prefix flag) ["-skip=" "--skip=" "-test.skip=" "--test.skip="];
      skipFlags = builtins.filter isSkipFlag inherited;
      extendSkip = flag:
        if lib.hasPrefix "-skip=^(" flag
        then
          if lib.elem skippedTest (lib.splitString "|" (lib.removeSuffix ")$" (lib.removePrefix "-skip=^(" flag)))
          then flag
          else "${lib.removeSuffix ")$" flag}|${skippedTest})$"
        else flag;
    in
      if
        builtins.length skipFlags
        == 1
        && lib.hasPrefix "-skip=^(" (builtins.head skipFlags)
        && lib.hasSuffix ")$" (builtins.head skipFlags)
      then
        map extendSkip inherited
        ++ lib.optional pkgs.stdenv.hostPlatform.isLinux "-exec=${checkRoot}"
      else throw "beads: nixpkgs checkFlags no longer has the expected single anchored skip regex";

    postInstall =
      if lib.hasInfix wrapperAnchor prev.postInstall
      then lib.replaceString wrapperAnchor wrapperWithTelemetry prev.postInstall
      else throw "beads: nixpkgs no longer provides the expected single bd wrapper";

    installCheckPhase = ''
      runHook preInstallCheck

      test -x "$out/bin/bd"
      test -x "$out/bin/.bd-wrapped"
      test "$(${pkgs.findutils}/bin/find "$out/bin" -maxdepth 1 -name '.bd-wrapped*' -print | ${pkgs.coreutils}/bin/wc -l)" -eq 1
      ${pkgs.gnugrep}/bin/grep -aF 'BD_DISABLE_EVENT_FLUSH=1' "$out/bin/bd"
      ${pkgs.gnugrep}/bin/grep -aF 'BD_DISABLE_METRICS=1' "$out/bin/bd"
      ${pkgs.gnugrep}/bin/grep -aF 'DOLT_DISABLE_EVENT_FLUSH=1' "$out/bin/bd"
      ${pkgs.gnugrep}/bin/grep -aF '${lib.makeBinPath [dolt]}' "$out/bin/bd"
      ${pkgs.coreutils}/bin/env -i HOME="$TMPDIR" "$out/bin/bd" --version | ${pkgs.gnugrep}/bin/grep -F "${beadsSources.version}"
      ${pkgs.coreutils}/bin/env -i HOME="$TMPDIR" "$out/bin/bd" metrics | ${pkgs.gnugrep}/bin/grep -F 'Anonymous usage metrics: OFF'
      ${pkgs.coreutils}/bin/env -i HOME="$TMPDIR" "$out/bin/bd" dolt --help > /dev/null

      runHook postInstallCheck
    '';

    passthru =
      (prev.passthru or {})
      // {
        fixGoFloor = beadsFixGoFloor;
        goFloor = beadsGoFloor;
        # BEADS' OWN chain, not the pair wrapper. `fixVendorHash` below
        # is deliberately the pair script (it repairs both sidecars in
        # one run), but `checks/packaging/go-floor-extract-order.nix` has to read a
        # FLAT chain — a pair wrapper only contains the sub-script paths
        # and would hide the ordering it exists to gate.
        goUpdateExtract = beadsGoUpdate.extract;
        inherit fixVendorHash updateScript;
        # The lifecycle module must launch the exact Dolt paired with this
        # Beads build. Exposing that already-used dependency as metadata avoids
        # a second, independently drifting package choice in the module.
        inherit dolt;
      };
  })
