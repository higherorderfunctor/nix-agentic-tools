{pkgs, ...}: let
  inherit (import ../lib/release.nix {inherit pkgs;}) stableVersion publishedAt;
in {
  checks.cpa-manager-plus-update-channel = pkgs.runCommand "cpa-manager-plus-update-channel" {} ''
    set -euETo pipefail
    shopt -s inherit_errexit 2>/dev/null || :

    latest=1.14.15
    index='{"schema_version":1,"channels":{"stable":{"version":"v1.14.15"},"rc":{"version":"v1.14.16-rc.1"}}}'
    test "$(printf '%s\n' "$index" | ${stableVersion})" = "$latest"

    for change in '.schema_version = 2' 'del(.schema_version)' 'del(.channels.stable)' \
      '.channels.stable.version = "v2.0.1"' '.channels.stable.version = "v1.14.16-rc.1"' \
      '.channels.stable.version = 1.14' '.channels.stable.version = "v1.14.15\nv2.0.1"'; do
      if printf '%s\n' "$index" | ${pkgs.jq}/bin/jq "$change" | ${stableVersion}; then
        echo "Accepted invalid stable index: $change" >&2
        exit 1
      fi
    done

    release='{"tag_name":"v1.14.15","draft":false,"prerelease":false,"published_at":"2026-12-30T00:31:31Z"}'
    test "$(printf '%s\n' "$release" | ${publishedAt})" = "2026-12-30T00:31:31Z"

    for change in '.tag_name = "v1.14.16"' '.draft = true' 'del(.draft)' '.prerelease = true' \
      'del(.prerelease)' '.published_at = null' '.published_at = "not a date"'; do
      if printf '%s\n' "$release" | ${pkgs.jq}/bin/jq "$change" | ${publishedAt}; then
        echo "Accepted unpublished or mismatched release: $change" >&2
        exit 1
      fi
    done
    touch "$out"
  '';
}
