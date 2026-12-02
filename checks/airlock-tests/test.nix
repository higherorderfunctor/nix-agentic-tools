# cspell:words nocapture
# Build Cargo's test executables with the package recipe, then run them in a
# guest: unlike the build sandbox, the guest has a root-owned filesystem root.
{
  airlock,
  interceptingTest,
  pkgs,
}: let
  testBinaries = airlock.overrideAttrs {
    doCheck = false;
    dontBuild = true;
    installPhase = ''
      set -euETo pipefail
      shopt -s inherit_errexit 2>/dev/null || :
      cargo test --locked --offline --release -j "$NIX_BUILD_CORES" --no-run \
        --target-dir "$out/cargo" --message-format=json-render-diagnostics > artifacts.jsonl
      mkdir "$out/tests"
      ${pkgs.jq}/bin/jq -er 'select(.reason == "compiler-artifact" and .profile.test and .executable).executable' \
        artifacts.jsonl | xargs -r cp -t "$out/tests"

      # CLI tests embed Cargo's absolute CARGO_BIN_EXE_airlock. Keep that one
      # executable at its build path without shipping the dependency artifacts.
      cli="$(${pkgs.jq}/bin/jq -er 'select(.reason == "compiler-artifact" and (.profile.test | not) and .target.name == "airlock" and .executable).executable' artifacts.jsonl)"
      mv "$cli" airlock-cli
      rm -r "$out/cargo"
      install -D airlock-cli "$cli"
    '';
  };
in
  pkgs.testers.runNixOSTest {
    name = "airlock-tests";
    nodes.machine = {
      users.users.tester.isNormalUser = true;
      virtualisation.additionalPaths = [interceptingTest testBinaries];
    };
    testScript = ''
      machine.start()
      machine.wait_for_unit("multi-user.target")
      with subtest("intercepting instance launchers"):
          machine.succeed("su - tester -c ${interceptingTest}")
      tests = machine.succeed("ls ${testBinaries}/tests").splitlines()
      assert tests, "Cargo produced no Airlock test executables"
      for test in tests:
          with subtest(test):
              output = machine.succeed(
                  f"su - tester -c 'AIRLOCK_TEST_REQUIRE_TRUSTED_ROOT=1 ${testBinaries}/tests/{test} --nocapture' 2>&1"
              )
              assert "SKIPPED " not in output, output
    '';
  }
