# Exercise the carried tool shims against the same source used by the
# package and extractor, including upstream OAuth regressions in the executor.
{
  extractedLib,
  packageLib,
  pkgs,
  self,
  ...
}: let
  shipped = self.ciPackages.${pkgs.stdenv.hostPlatform.system}.cliproxyapi;
  # Only this check's copy of the source carries these test-only patches.
  package =
    shipped
    // {
      src = pkgs.applyPatches {
        name = "cliproxyapi-tool-shims-source";
        inherit (shipped) src;
        inherit (packageLib) patchFlags;
        patches = [
          # Preserve the downstream 64 KiB and 200 ms limits across
          # the upstream race-aware timing and allocation-budget changes.
          ./ci-timing.patch
          ./executor-regressions.patch
        ];
      };
    };
in {
  checks.cliproxyapi-tool-shims = pkgs.linkFarm "cliproxyapi-tool-shims" (map (packagePath: {
      name = baseNameOf packagePath;
      path = (extractedLib {inherit pkgs;}).goTest {
        name = "cliproxyapi-tool-shims-${baseNameOf packagePath}";
        inherit package packagePath;
        sources = {};
        run = ".*";
        postTest = ''echo "ok — ${packagePath}: tool shim regressions" >"$out"'';
      };
    }) [
      "internal/config"
      "internal/runtime/executor"
      "internal/translator/openai/openai/responses"
      "internal/watcher/synthesizer"
    ]);
}
