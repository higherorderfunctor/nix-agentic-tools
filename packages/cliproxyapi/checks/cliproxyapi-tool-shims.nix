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
          # Relax only the upstream timing limits; the allocation and count
          # assertions beside them stay as upstream wrote them.
          ./ci-timing.patch
          # Upstream's expected User-Agent disagrees with its embedded catalog.
          ./codex-model-ua.patch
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
