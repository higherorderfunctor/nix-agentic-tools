# The CPA Manager Plus release pin: which upstream release may be pinned.
# `versionCheck` is a mkUpdateScript version command: it reads the tag GitHub's
# latest release redirect names, keeps it only if `stableVersion` and
# `publishedAt` accept it, and prints the bare version; a refusal names the tag
# on stderr and exits non-zero. checks/cpa-manager-plus-release.nix runs the
# two filters over fixtures and `versionCheck` against a stubbed curl.
{
  packageLib,
  pkgs,
}: let
  repo = "cpamp-hq/cpamp";
  tagPrefix = "v";
  # A new major changes the launch and settings contract, so it waits for a
  # reviewed change here instead of arriving in an automatic bump.
  releaseMajor = "2";
  githubApi = ''
    github_api() {
      if [ -n "''${GITHUB_TOKEN:-}" ]; then
        ${pkgs.curl}/bin/curl -fsSL -H @<(printf 'Authorization: Bearer %s\n' "$GITHUB_TOKEN") "https://api.github.com/$1"
      else
        ${pkgs.curl}/bin/curl -fsSL "https://api.github.com/$1"
      fi
    }
  '';
  # Standard input: tag lines. Prints the version of the one stable
  # v<releaseMajor>.x.y tag; anything else prints nothing and exits 4.
  stableVersion = ''${pkgs.jq}/bin/jq --raw-input --null-input --raw-output --exit-status --arg pattern '\A${tagPrefix}${releaseMajor}[.][0-9]+[.][0-9]+\z' '[inputs] | select(length == 1) | first | select(test($pattern)) | ltrimstr("${tagPrefix}")' '';
  # Standard input: one GitHub release object; the shell variable
  # `release_tag` names the tag. Prints published_at only for that tag,
  # published and not a prerelease, with a UTC date-time; otherwise nothing
  # and exits 4.
  publishedAt = ''${pkgs.jq}/bin/jq --raw-output --exit-status --arg tag "$release_tag" --arg pattern '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z' 'select(.tag_name == $tag and .draft == false and .prerelease == false) | .published_at | select(type == "string" and test($pattern))' '';
  # ghLatestVersionCmd strips the prefix (and prints nothing for a tag without
  # it); the prefix is restored so stableVersion judges the whole tag. The
  # release is fetched on its own line so a network failure keeps curl's
  # status instead of reading as a refusal.
  versionCheck = ''
    ${githubApi}
    refuse_release() { printf '%s %s refused: %s\n' ${repo} "$release_tag" "$1" >&2; false; }
    redirected=$(${packageLib.ghLatestVersionCmd {inherit pkgs repo tagPrefix;}})
    release_tag=${tagPrefix}$redirected
    latest=$(printf '%s\n' "$release_tag" | ${stableVersion}) || refuse_release 'not a stable ${tagPrefix}${releaseMajor}.x.y tag'
    release=$(github_api "repos/${repo}/releases/tags/$release_tag")
    printf '%s' "$release" | ${publishedAt} > /dev/null || refuse_release 'not a published stable release'
    printf '%s\n' "$latest"
  '';
in {
  inherit publishedAt repo stableVersion tagPrefix versionCheck;
}
