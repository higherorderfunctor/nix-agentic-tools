# The Go tests patches/key-allowlist.patch carries, run against the patched
# source: the package build runs none (its subPackages is cmd/server alone).
# The auth package proves the predicate on every selection path; the access
# package proves query-parameter keys through the real middleware and that every
# config load refuses entries sharing a client key; the watcher package proves a
# hot reload that meets them keeps the running config. HTTP handler tests cover
# routed catalogs and pagination, with fake registry credentials only. The auth
# package also gets key_allowlist_loops_test.go, which fails when a range over
# Manager.auths has no predicate call in its own body outside the verified
# non-selection cases; the loop scan does not prove credential flow.
{
  extractedLib,
  lib,
  pkgs,
  self,
  ...
}: let
  package = self.ciPackages.${pkgs.stdenv.hostPlatform.system}.cliproxyapi;
  test = packagePath: sources:
    (extractedLib {inherit pkgs;}).goTest {
      name = "cliproxyapi-key-allowlist-${baseNameOf packagePath}";
      inherit package packagePath sources;
      postTest = ''echo "ok — ${packagePath}: access.key-allowlist tests" >"$out"'';
      run = "TestKeyAllowlist.*";
    };
in {
  checks.cliproxyapi-key-allowlist = pkgs.linkFarm "cliproxyapi-key-allowlist" (lib.mapAttrsToList (packagePath: sources: {
      name = baseNameOf packagePath;
      path = test packagePath sources;
    }) {
      "internal/access/config_access" = {};
      "internal/watcher" = {};
      "sdk/api/handlers" = {};
      "sdk/cliproxy/auth"."key_allowlist_loops_test.go" = ./key_allowlist_loops_test.go;
    });
}
