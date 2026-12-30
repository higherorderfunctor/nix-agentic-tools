# cspell:ignore cpamp
{pkgs}: let
  repo = "cpamp-hq/cpamp";
  tagPrefix = "v";
  guideMajor = "1";
  guideBranch = "v1";
  indexUrl = "https://raw.githubusercontent.com/${repo}/update-channel/update-index.json";
  # The sweep shares the hosted runner's unauthenticated API limit. Pass a
  # token via a file when available so it stays out of curl's argv.
  githubApi = ''
    github_api() {
      if [ -n "''${GITHUB_TOKEN:-}" ]; then
        ${pkgs.curl}/bin/curl -fsSL -H @<(printf 'Authorization: Bearer %s\n' "$GITHUB_TOKEN") "https://api.github.com/$1"
      else
        ${pkgs.curl}/bin/curl -fsSL "https://api.github.com/$1"
      fi
    }
  '';
  stableVersion = pkgs.lib.removeSuffix "\n" ''
    ${pkgs.jq}/bin/jq -er '
      select(.schema_version == 1)
      | .channels.stable.version
      | select(type == "string" and test("\\A${tagPrefix}${guideMajor}[.][0-9]+[.][0-9]+\\z"))
      | ltrimstr("${tagPrefix}")'
  '';
  publishedAt = pkgs.lib.removeSuffix "\n" ''
    ${pkgs.jq}/bin/jq -er --arg tag "${tagPrefix}$latest" '
      select(.tag_name == $tag and .draft == false and .prerelease == false)
      | .published_at
      | select(type == "string" and test("\\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\\z"))'
  '';
  versionCheck = ''
    ${githubApi}
    latest=$(${pkgs.curl}/bin/curl -fsSL "${indexUrl}" | ${stableVersion})
    github_api "repos/${repo}/releases/tags/${tagPrefix}$latest" | ${publishedAt} > /dev/null
    printf '%s\n' "$latest"
  '';
in {
  inherit repo tagPrefix guideMajor guideBranch githubApi stableVersion publishedAt versionCheck;
}
