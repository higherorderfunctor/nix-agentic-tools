# scan.mjs's pin refusals (../docs/kimchi-egress-report.md), run over a small
# Kimchi, kimchi-bridge and pi tree built here. The `valid` row must scan.
# Each other row breaks one pin and must be refused with that pin's message,
# so a loosened or dropped pin check fails this check.
{
  lib,
  pkgs,
  ...
}: let
  scanner = ../extract/egress;
  typescript = import ../lib/typescript.nix pkgs;
in {
  checks.kimchi-egress-scan-pins =
    pkgs.runCommand "kimchi-egress-scan-pins" {
      nativeBuildInputs = [(lib.getBin pkgs.nix) pkgs.jq pkgs.nodejs];
    } ''
      set -euETo pipefail
      shopt -s inherit_errexit 2>/dev/null || :
      # scan.mjs hashes each tree with `nix hash path`, an experimental command.
      export NIX_CONFIG="experimental-features = nix-command"
      pinned=1111111111111111111111111111111111111111
      other=2222222222222222222222222222222222222222
      mkdir -p kimchi/src/commands kimchi/src/resources bridge pi/dist/core
      echo 'export const commands = [{ name: "login" }];' > kimchi/src/commands/registry.ts
      echo 'export const resources = [{ id: "extensions.memory" }];' > kimchi/src/resources/definitions.ts
      echo '{}' > bridge/package.json
      echo '{"version": "1.0.0"}' > pi/package.json
      echo 'export const BUILTIN_SLASH_COMMANDS = [{ name: "help" }];' > pi/dist/core/slash-commands.js
      : > bridge-files

      # <row> <bridge rev Kimchi depends on> <bridge url> <bridge tarball in
      # Kimchi's lock> <bridge hash or "real">
      # <expected failure, or "" for a scan that must succeed>
      row() {
        jq -n --arg rev "$2" '{dependencies: {
          "@earendil-works/pi-coding-agent": "1.0.0",
          "@getkimchi/kimchi-bridge": "github:getkimchi/kimchi-bridge#\($rev)"}}' > kimchi/package.json
        # pnpm's shape: the importer's version carries a peer suffix, the
        # package key does not.
        jq -n --arg tarball "$4" '{
          importers: {".": {dependencies: {"@getkimchi/kimchi-bridge": {version: "\($tarball)(ws@8.22.0)"}}}},
          packages: {"@getkimchi/kimchi-bridge@\($tarball)": {resolution: {tarball: $tarball}}}}' > kimchi-lock.json
        bridge_hash=$5
        [ "$bridge_hash" != real ] || bridge_hash=$(nix hash path --type sha256 --sri bridge)
        jq -n --arg url "$3" --arg bh "$bridge_hash" \
          --arg kh "$(nix hash path --type sha256 --sri kimchi)" \
          --arg ph "$(nix hash path --type sha256 --sri pi)" '{version: "1.0.0", extraction: {
            kimchiBridgeSource: {hash: $bh, url: $url},
            kimchiSource: {hash: $kh},
            piAgentCorePackage: {version: "1.0.0"},
            piAiPackage: {version: "1.0.0"},
            piPackage: {hash: $ph, version: "1.0.0"},
            piTuiPackage: {version: "1.0.0"}}}' > sources.json
        if output=$(node ${scanner}/scan.mjs --bridge bridge --bridge-files bridge-files \
          --kimchi-lock kimchi-lock.json --tree kimchi --pi pi --sources sources.json --typescript ${typescript} \
          --out "$1.json" 2>&1); then
          [ -z "$6" ] || { echo "$1: scan.mjs accepted the pins: $output" >&2; exit 1; }
        else
          case "$output" in
            *"$6"*) [ -n "$6" ] || { echo "$1: $output" >&2; exit 1; } ;;
            *) echo "$1: expected '$6', got: $output" >&2; exit 1 ;;
          esac
        fi
        echo "$1: ''${6:-scanned}"
      }
      url=https://codeload.github.com/getkimchi/kimchi-bridge/tar.gz
      {
        row valid "$pinned" "$url/$pinned" "$url/$pinned" real ""
        row bridge-url-without-rev "$pinned" "$url/main" "$url/main" real \
          "kimchiBridgeSource.url in packages/kimchi/sources.json names no rev"
        row bridge-url-not-lock-tarball "$pinned" "https://mirror.invalid/tar.gz/$pinned" "$url/$pinned" real \
          "kimchiBridgeSource.url in packages/kimchi/sources.json is not the kimchi-bridge tarball Kimchi's pnpm-lock.yaml resolves"
        row bridge-hash-mismatch "$pinned" "$url/$pinned" "$url/$pinned" \
          "$(nix hash path --type sha256 --sri pi)" \
          "kimchi-bridge tree hash does not match packages/kimchi/sources.json"
        row bridge-rev-mismatch "$other" "$url/$pinned" "$url/$pinned" real \
          "Kimchi's kimchi-bridge dependency does not name the rev in packages/kimchi/sources.json"
      } > "$out"
    '';
}
