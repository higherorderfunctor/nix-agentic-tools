# Exercise the production shell with a failing executable, then check the
# projection separately so neither fixture needs the native package.
{pkgs, ...}: let
  inherit (import ../lib/packaging.nix) mkClaudeExtract;
  initializeTimeout = pkgs.writeShellScript "initialize-timeout" ''
    set -euETo pipefail
    shopt -s inherit_errexit 2>/dev/null || :
    if [[ $1 == --settings-schema ]]; then exit 0; fi
    exit 124
  '';
  # Run both failures through the package body without a real 30-second wait.
  extractor = bin: withModels:
    pkgs.writeShellScript "failed-probe" (mkClaudeExtract {
      assets = ../extract;
      inherit bin pkgs withModels;
      version = "fixture";
    });
  expectFailure = bin: message: let
    probe = extractor bin true;
  in ''
    if ${probe} 2>error; then
      echo 'expected ${message}' >&2
      exit 1
    fi
    grep -Fx 'claude-extract: ${message}' error || { cat error >&2; exit 1; }
  '';
  # A host the models row omits must never run the initialize probe. The
  # recorder succeeds on the schema probe and logs every probe's first argument.
  recorder = pkgs.writeShellScript "recorder" ''
    set -euETo pipefail
    shopt -s inherit_errexit 2>/dev/null || :
    echo "$1" >> "$PWD/../../calls"
  '';
  expectSettingsOnly = ''
    if ${extractor recorder false} 2>error; then
      echo 'expected the empty schema to be refused' >&2
      exit 1
    fi
    grep -F 'invalid JSON' error || { cat error >&2; exit 1; }
    [[ $(cat calls) == --settings-schema ]] || { cat calls >&2; exit 1; }
  '';
in {
  checks.claude-settings-projection =
    pkgs.runCommandLocal "claude-settings-projection" {
      nativeBuildInputs = [pkgs.nodejs_24];
    } ''
      set -euETo pipefail
      shopt -s inherit_errexit 2>/dev/null || :
      ${expectFailure initializeTimeout "initialize models timed out"}
      ${expectFailure "${pkgs.coreutils}/bin/false" "settings schema failed (exit 1)"}
      ${expectSettingsOnly}
      node ${./settings-schema.mjs} ${../extract} > "$out"
    '';
}
