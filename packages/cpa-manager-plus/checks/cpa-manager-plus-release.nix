# Offline check of the release pin in ../lib/release.nix. Each row runs the
# real code on one input and expects its exact output and exit status: the two
# filters on their own, then `versionCheck` in mkUpdateScript's
# `latest=$(...)` shape against a curl stub that answers only the redirect and
# that tag's release URL. Each row is named by its input and the loosened rule
# it catches. Imported by ../checks.nix.
{
  lib,
  packageLib,
  pkgs,
  ...
}: let
  # Answers the latest-release redirect with $STUB_TAG and that tag's release
  # lookup with $STUB_RELEASE; every other URL, or an empty release, fails as
  # `curl -f` does on an HTTP error.
  stubCurl = pkgs.writeShellScriptBin "curl" ''
    set -euETo pipefail
    shopt -s inherit_errexit 2>/dev/null || :
    case ''${!#} in
      https://github.com/${repo}/releases/latest) printf 'https://github.com/${repo}/releases/tag/%s' "$STUB_TAG" ;;
      "https://api.github.com/repos/${repo}/releases/tags/$STUB_TAG") [ -n "$STUB_RELEASE" ] && printf '%s' "$STUB_RELEASE" || exit 22 ;;
      *) exit 22 ;;
    esac
  '';
  inherit
    (import ../lib/release.nix {
      inherit packageLib;
      pkgs = pkgs // {curl = stubCurl;};
    })
    publishedAt
    repo
    stableVersion
    tagPrefix
    versionCheck
    ;
  versionCheckScript = pkgs.writeShellScript "cpa-manager-plus-version-check" ''
    set -euETo pipefail
    shopt -s inherit_errexit 2>/dev/null || :
    latest=$(${versionCheck})
    printf '%s\n' "$latest"
  '';
  tag = "${tagPrefix}2.0.3";
  # Upstream v2.0.3's GitHub release object, cut to the fields the filter reads.
  release = {
    draft = false;
    prerelease = false;
    published_at = "2027-01-01T00:08:32Z";
    tag_name = tag;
  };
  # jq's --exit-status gives 4 when a filter selects nothing: a clean refusal.
  filterRow = filter: name: input: expected: {
    inherit expected name;
    command = "printf '%s' ${lib.escapeShellArg input} | ${filter}";
    status =
      if expected == ""
      then 4
      else 0;
  };
  tagRow = filterRow stableVersion;
  releaseRow = name: object: filterRow publishedAt name (builtins.toJSON object);
  versionCheckRow = name: latestTag: object: expected: status: {
    inherit expected name status;
    command = "STUB_TAG=${lib.escapeShellArg latestTag} STUB_RELEASE=${lib.escapeShellArg (lib.optionalString (object != null) (builtins.toJSON object))} ${versionCheckScript}";
  };
  rows = [
    (tagRow "stable v2 tag is pinned" "${tag}\n" "2.0.3")
    (tagRow "release candidate: unanchored version end" "${tagPrefix}2.0.0-rc.1\n" "")
    (tagRow "v1 tag: selector open to older majors" "${tagPrefix}1.14.15\n" "")
    (tagRow "v3 tag: selector open to newer majors" "${tagPrefix}3.0.0\n" "")
    (tagRow "tag without prefix: prefix made optional" "2.0.3\n" "")
    (tagRow "two tags: selector keeps one line of several" "${tag}\n${tagPrefix}2.0.4\n" "")
    (tagRow "redirect names no v tag: the restored prefix alone" "${tagPrefix}\n" "")
    (releaseRow "published release gives its timestamp" release release.published_at)
    (releaseRow "other tag: tag_name not compared" (release // {tag_name = "${tagPrefix}2.0.4";}) "")
    (releaseRow "draft: draft flag only checked for presence" (release // {draft = true;}) "")
    (releaseRow "prerelease: prerelease flag only checked for presence" (release // {prerelease = true;}) "")
    (releaseRow "no draft flag: absent read as not a draft" (removeAttrs release ["draft"]) "")
    (releaseRow "no prerelease flag: absent read as stable" (removeAttrs release ["prerelease"]) "")
    (releaseRow "null timestamp (GitHub draft shape): type guard dropped, jq errors" (release // {published_at = null;}) "")
    (releaseRow "non-date timestamp: format not checked" (release // {published_at = "not a date";}) "")
    (versionCheckRow "versionCheck pins published v2.0.3 as its bare version" tag release "2.0.3" 0)
    (versionCheckRow "versionCheck on latest v3.0.0: stableVersion not applied" "${tagPrefix}3.0.0" (release // {tag_name = "${tagPrefix}3.0.0";}) "" 1)
    (versionCheckRow "versionCheck on a draft: published gate or its status ignored" tag (release // {draft = true;}) "" 1)
    (versionCheckRow "versionCheck lookup fails: network error read as a refusal" tag null "" 22)
  ];
  runRow = row: ''
    actual=$(${row.command}) && status=0 || status=$?
    check_row ${lib.escapeShellArg row.name} ${lib.escapeShellArg row.expected} ${toString row.status} "$actual" "$status"
  '';
in {
  checks.cpa-manager-plus-release = pkgs.runCommand "cpa-manager-plus-release" {} ''
    set -euETo pipefail
    shopt -s inherit_errexit 2>/dev/null || :

    # publishedAt reads the tag it accepts from this variable.
    release_tag=${lib.escapeShellArg tag}
    # Failures are collected so one run names every broken row.
    failures=0
    check_row() {
      local name=$1 expected=$2 expected_status=$3 actual=$4 status=$5
      if [ "$actual" = "$expected" ] && [ "$status" = "$expected_status" ]; then return; fi
      printf 'FAIL %s: expected exit %s with output %q, got exit %s with output %q\n' "$name" "$expected_status" "$expected" "$status" "$actual" >&2
      failures=$((failures + 1))
    }
    ${lib.concatMapStrings runRow rows}
    [ "$failures" = 0 ]
    touch "$out"
  '';
}
