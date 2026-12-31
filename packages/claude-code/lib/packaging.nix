{
  # The package and fixture check use this build body to capture the CLI's
  # settings schema and, where `models` is declared for the host, its initialize
  # reply. Only the JSON projection can write the owner raw. `withModels` follows
  # the `systems` of the `models` row in facts.json: the Darwin initialize probe
  # crashes in the build sandbox, so Darwin never asks for models.
  mkClaudeExtract = {
    assets,
    bin,
    pkgs,
    version,
    withModels ? builtins.elem pkgs.stdenv.hostPlatform.system ((import ../../../lib/extracted/facts.nix {inherit (pkgs) lib;}).declarations ../extracted)."models".systems,
  }: ''
    set -euETo pipefail
    shopt -s inherit_errexit 2>/dev/null || :

    # Ordinary Nix builds get only loopback on Linux. Darwin's sandbox
    # refuses outbound sockets even to loopback; never send any data.
    node --input-type=module <<'JS' # bare-commands: ok
    import assert from 'node:assert/strict';
    import { connect } from 'node:net';
    import { networkInterfaces } from 'node:os';
    if (process.platform === 'linux') {
      assert.deepEqual(Object.keys(networkInterfaces()), ['lo'], 'expected isolated Linux network');
    } else {
      assert.equal(process.platform, 'darwin');
      const socket = connect(1, '127.0.0.1');
      socket.on('connect', () => assert.fail('expected Darwin network sandbox'));
      socket.on('error', error => assert.equal(error.code, 'EPERM', 'expected Darwin network sandbox'));
    }
    JS

    probe() (
      local purpose=$1 status
      shift
      root=$(mktemp -d "$PWD/probe-XXXXXXXX") # bare-commands: ok
      mkdir "$root"/{home,cache,config,cwd,data,state,tmp} # bare-commands: ok
      cd "$root/cwd"
      ${pkgs.coreutils}/bin/timeout -k 2 30 ${pkgs.coreutils}/bin/env -i \
        HOME="$root/home" PATH=${pkgs.coreutils}/bin TMPDIR="$root/tmp" \
        XDG_CACHE_HOME="$root/cache" XDG_CONFIG_HOME="$root/config" \
        XDG_DATA_HOME="$root/data" XDG_STATE_HOME="$root/state" \
        "${bin}" "$@" || {
          status=$?
          if [[ $status == 124 ]]; then
            echo "claude-extract: $purpose timed out" >&2
          else
            echo "claude-extract: $purpose failed (exit $status)" >&2
          fi
          exit 1
        }
    )
    probe "settings schema" --settings-schema </dev/null > schema.json
    ${pkgs.lib.optionalString withModels ''
      probe "initialize models" -p --input-format stream-json --output-format stream-json --verbose \
        > initialize.jsonl <<'REQUEST'
      {"type":"control_request","request_id":"a","request":{"subtype":"initialize"}}
      REQUEST
    ''}
    node ${assets}/settings-schema.mjs '${version}' ${pkgs.lib.optionalString withModels "initialize.jsonl"} | ${pkgs.jq}/bin/jq -S . > "$out" # bare-commands: ok
  '';
}
