# git-revise — override nixpkgs to pin a newer version.
#
# nixpkgs uses buildPythonPackage with format = "setuptools" for
# an older unstable commit. v0.8.0+ switched to pyproject.toml with
# hatchling, so we override src/version AND the build system via
# overridePythonAttrs (which re-evaluates format handling).
#
# `passthru.extracted` is the config-key census of the source this recipe
# builds (packages/git-revise/extract/, lib/git-tool-settings). passthru is
# not a derivation input, so it does not move this package's store path.
{
  gitToolExtraction,
  packageLib,
  pkgs,
  ...
}: let
  inherit (pkgs) fetchFromGitHub;
  vu = packageLib;

  rev = "accaee404333cab88029f81e4c5f5d72d72318f5";
  src = fetchFromGitHub {
    owner = "mystor";
    repo = "git-revise";
    inherit rev;
    hash = "sha256-c0C+q4BH9o26K86DUREDh5kod+d8o8Pw0ccG16WB93c=";
  };

  extraction = gitToolExtraction {inherit pkgs;};
  patchedSource = extraction.patchedSource {
    name = "git-revise";
    inherit package;
  };

  # pyproject.toml uses dynamic version (hatch); read from __init__.py
  # upstream: readPythonDunderVersion @ gitrevise/__init__.py
  upstreamVersion = "0.8.0";
  version = vu.mkVersion {
    upstream = upstreamVersion;
    inherit rev;
  };

  package = pkgs.git-revise.overridePythonAttrs (old: {
    inherit src version;
    # The pinned rev is past the release, so the derivation version carries
    # the rev as a local version. Write it into the dunder hatch reads, so the
    # wheel metadata matches the derivation and nixpkgs' metadata check holds.
    # preBuild, not postPatch: patchedSource reuses postPatch, and the
    # extractor must still read the upstream version from that tree.
    preBuild =
      (old.preBuild or "")
      + ''
        substituteInPlace gitrevise/__init__.py \
          --replace-fail '__version__ = "${upstreamVersion}"' '__version__ = "${version}"'
      '';
    pyproject = true;
    format = null;
    build-system = [pkgs.python3Packages.hatchling];
    # v0.8.0 added test_sshsign which needs openssh (not in nixpkgs' v0.7.0 check deps)
    nativeCheckInputs =
      (old.nativeCheckInputs or [])
      ++ [pkgs.openssh];
    # nixpkgs builds meta.changelog from `finalAttrs.src.tag`. We pin `src`
    # to a bare rev (no tag), so src.tag is null and the base expression
    # throws `cannot coerce null to a string` the moment anything reads
    # meta.changelog (nix-update does). Repoint it at the pinned rev so the
    # changelog link stays valid instead of dropping the metadata.
    meta =
      (old.meta or {})
      // {
        changelog = "https://github.com/mystor/git-revise/blob/${rev}/CHANGELOG.md";
      };
    passthru =
      (old.passthru or {})
      // {
        inherit patchedSource;
        extracted = extraction.extracted {
          name = "git-revise";
          source = patchedSource;
          extractDir = ../../../../extract;
        };
      };
  });
in
  package
