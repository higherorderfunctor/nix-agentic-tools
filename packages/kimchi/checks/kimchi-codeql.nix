# The pinned Kimchi release's CodeQL database (lib/codeql.nix), and the
# environment query pack over fixture trees. x86_64-linux only, as the engine
# is. `$out` of each check holds text or JSON only.
{
  lib,
  pkgs,
  self,
  ...
}: let
  inherit (self.ciPackages.${pkgs.stdenv.hostPlatform.system}.kimchi.passthru) codeql;
  environment = import ../extract/environment.nix {
    inherit codeql pkgs;
    # The release's accepted sites must not become stale rows in a fixture.
    annotations = pkgs.writeText "kimchi-environment-fixture-annotations.json" "{}";
  };
in {
  checks = lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
    # extract/bridge-closure.mjs over the fixture trees in
    # ./fixtures/bridge-closure. `reachable` must list exactly the files its
    # export entry imports, leaving `src/cli.ts` out. `worker` must add the
    # closure of the worker entry its packager names, listing the file both
    # closures reach once and leaving out the CLI the packager also builds and
    # the packager's own import.
    # Each `fail-*` tree must fail with the line of its `expected-failures`.
    # So must `fail-worker-entry` with no packager, and with each packager in
    # ./fixtures/bridge-closure/worker-entry-shapes in place of its own.
    kimchi-bridge-closure = let
      fixtures = ./fixtures/bridge-closure;
      typescript = import ../lib/typescript.nix pkgs;
    in
      pkgs.runCommand "kimchi-bridge-closure" {nativeBuildInputs = [pkgs.nodejs];} ''
        set -euETo pipefail
        shopt -s inherit_errexit 2>/dev/null || :
        closure() { node ${../extract/bridge-closure.mjs} ${typescript} "$1" "$TMPDIR/$(basename "$1").files"; }
        # <row name> <tree> <expected-failures file>
        expect_failure() {
          if output=$(closure "$2" 2>&1); then
            echo "kimchi-bridge-closure: $1: the closure accepted the tree" >&2
            exit 1
          fi
          case "$output" in
            *"$(< "$3")"*) ;;
            *) echo "$output" >&2; echo "kimchi-bridge-closure: $1: the failure does not say what the fixture expects" >&2; exit 1 ;;
          esac
        }
        for case in reachable worker; do
          closure ${fixtures}/$case
          cmp ${fixtures}/$case/expected-files "$TMPDIR/$case.files"
        done
        for case in fail-dynamic fail-require fail-unresolved fail-worker-entry; do
          expect_failure "$case" ${fixtures}/$case ${fixtures}/$case/expected-failures
        done
        for shape in missing ${fixtures}/worker-entry-shapes/*.ts; do
          tree=$TMPDIR/worker-entry-shape
          rm -rf "$tree"
          cp -R --no-preserve=mode ${fixtures}/fail-worker-entry "$tree"
          rm "$tree/scripts/package.ts"
          [ "$shape" = missing ] || cp "$shape" "$tree/scripts/package.ts"
          expect_failure "$(basename "$shape")" "$tree" ${fixtures}/fail-worker-entry/expected-failures
        done
        cat "$TMPDIR/reachable.files" "$TMPDIR/worker.files" > "$out"
      '';

    # `runQueries` and the one-query pack under ../ql/smoke. The query counts
    # each file's process.env reads by name. The patched adapter's
    # KIMCHI_MANAGES_MCP_PROJECT_TRUST row proves the source root and patch step.
    kimchi-codeql-database = let
      results = codeql.runQueries {
        name = "smoke";
        queries = pkgs.ai.devTools.codeql.mkQueryPack {
          name = "nix-agentic-tools/kimchi-smoke";
          src = ../ql/smoke;
        };
      };
    in
      pkgs.runCommand "kimchi-codeql-database" {nativeBuildInputs = [pkgs.jq];} ''
        set -euETo pipefail
        shopt -s inherit_errexit 2>/dev/null || :
        fail() {
          echo "kimchi-codeql-database: $*" >&2
          exit 1
        }
        cp -R ${results} "$out"
        # The one-query pack must publish its decoded result and no sidecars.
        outputs=$(find "$out" -mindepth 1 -printf '%P\n')
        [ "$outputs" = EnvReads.json ] || fail "expected only EnvReads.json in \$out, found: $outputs"
        rows="$out/EnvReads.json"
        jq -e 'any(.["#select"].tuples[]; (.[0] | startswith("kimchi/node_modules/pi-mcp-adapter/")) and .[1] == "KIMCHI_MANAGES_MCP_PROJECT_TRUST")' "$rows" > /dev/null \
          || fail "no process.env read of KIMCHI_MANAGES_MCP_PROJECT_TRUST in the patched MCP adapter"
      '';

    # The environment pack and transform over each tree under
    # ./fixtures/codeql-environment, laid out like the real source root and
    # extracted by the same script. A case with `expected.json` must transform
    # to exactly that surface; a case with `expected-failures` must fail the
    # transform with every line of it in the message; a case with
    # `expected-create-failures` must fail database creation itself with every
    # line of it in the message, which is how a file the extractor drops is
    # caught before any query runs. A case with `oversize-file` names the
    # source file, relative to `source`, that the check grows past the
    # extractor's size limit in a copy, so no large file is committed.
    # The shapes are the ones the fact's producer accepted and refused (../docs/kimchi-codeql-environment.md).
    kimchi-codeql-environment-guard = let
      fixtures = ./fixtures/codeql-environment;
      reviewedCases = [
        "fail-large-file" # Letting a file the extractor skips for size vanish from the database.
        "fail-lost-file" # Letting a file the extractor cannot parse vanish from the database.
        "fail-order" # Treating a late or deferred write as an unconditional launch overwrite.
        "fail-shapes" # Guessing computed names or names from escaped environment objects.
        "fail-sources" # Picking an ambiguous constant or ignoring a read in an imported module.
        "overwrites" # Losing the distinction between fixed launch values and consumer-overridable names.
        "reads" # Dropping supported reads, attributing carried dependency reads to Kimchi, or the bridge's reads to pi.
      ];
      # The extractor's default limit is 10 MB (its own message states it).
      oversizeMiB = 11;
      directories = builtins.attrNames (lib.filterAttrs (_: type: type == "directory") (builtins.readDir fixtures));
      cases = assert lib.assertMsg (directories == reviewedCases) "kimchi-codeql-environment-guard: fixture inventory differs from the reviewed cases"; reviewedCases;
    in
      pkgs.runCommand "kimchi-codeql-environment-guard" {
        nativeBuildInputs = [
          codeql.createDatabase
          (codeql.mkQueryRunner {inherit (environment) queries;})
          environment.transform
          pkgs.jq
        ];
      } ''
        set -euETo pipefail
        shopt -s inherit_errexit 2>/dev/null || :
        export HOME="$TMPDIR"
        fail() {
          echo "kimchi-codeql-environment-guard: $*" >&2
          exit 1
        }
        # Every non-blank line of the expectation file $2 must appear in the
        # failure text $3; an empty file would pass any failure, so it fails.
        expect_lines() {
          [ -s "$2" ] || fail "$1: $2 must name the expected failures"
          while IFS= read -r expected || [ -n "$expected" ]; do
            [ -n "$expected" ] || fail "$1: expected failure must not be blank"
            case "$3" in
              *"$expected"*) ;;
              *) echo "$3" >&2; fail "$1: the failure does not say: $expected" ;;
            esac
          done < "$2"
        }
        for case in ${lib.escapeShellArgs cases}; do
          fixture=${fixtures}/"$case"
          tree=$fixture/source
          if [ -f "$fixture/oversize-file" ]; then
            tree=$TMPDIR/$case-source
            cp -R --no-preserve=mode "$fixture/source" "$tree"
            { printf '// '; head -c ${toString (oversizeMiB * 1024 * 1024)} /dev/zero | tr '\0' a; } >> "$tree/$(cat "$fixture/oversize-file")"
          fi
          if [ -f "$fixture/expected-create-failures" ]; then
            # The extractor drops a file it cannot parse or skips for size; the gate in
            # createDatabase turns that into a failed build before any query.
            if kimchi-codeql-create-database "$TMPDIR/$case" "$tree" > "$TMPDIR/$case.log" 2>&1; then
              fail "$case: database creation accepted a tree with a file the extractor drops"
            fi
            expect_lines "$case" "$fixture/expected-create-failures" "$(cat "$TMPDIR/$case.log")"
            echo "$case: refused at database creation, saying: $(head -n 1 "$TMPDIR/$case.log")"
            continue
          fi
          kimchi-codeql-create-database "$TMPDIR/$case" "$tree" > "$TMPDIR/$case.log" 2>&1 || { cat "$TMPDIR/$case.log" >&2; fail "$case: database creation failed"; }
          kimchi-codeql-run-queries "$TMPDIR/$case/db" "$TMPDIR/$case/results"
          if [ -f "$fixture/expected.json" ]; then
            kimchi-codeql-environment "$TMPDIR/$case/results" > "$TMPDIR/$case/environment.json"
            # The repository formatter lays expected.json out its own way.
            jq -S . "$fixture/expected.json" > "$TMPDIR/$case/expected.json"
            if ! cmp -s "$TMPDIR/$case/environment.json" "$TMPDIR/$case/expected.json"; then
              diff -u "$TMPDIR/$case/expected.json" "$TMPDIR/$case/environment.json" >&2 || :
              fail "$case: the surface differs from expected.json"
            fi
            echo "$case: $(jq '.variables | length' "$TMPDIR/$case/environment.json") variables, as expected"
          else
            if output=$(kimchi-codeql-environment "$TMPDIR/$case/results" 2>&1); then
              fail "$case: the transform accepted the tree"
            fi
            expect_lines "$case" "$fixture/expected-failures" "$output"
            echo "$case: refused, saying: $output"
          fi
        done > "$out"
        # The network fact attributes a path to a runtime in ../lib/network.jq,
        # the environment fact in ../ql/environment/EnvReads.qll. jq and QL
        # share no source, so every `reads` read site goes through network.jq
        # as a call site and must get the runtime EnvReads gave it. Its
        # target's value carries the site, so nothing here re-derives a path.
        jq -n --slurpfile reads "$TMPDIR/reads/results/EnvironmentReads.json" '{
          "#select": {tuples: [$reads[0]["#select"].tuples[] | select(.[0] == "read")
            | (.[3] | capture(":(?<line>[0-9]+)$").line | tonumber) as $line
            | (.[3] | sub(":[0-9]+$"; "")) as $file
            | [$file, $line, "fixture", "url", .[3], $file, $line, ""]]},
          unattributed: {tuples: []}
        }' > "$TMPDIR/reads-as-network.json"
        jq -f ${../lib/network.jq} "$TMPDIR/reads-as-network.json" > "$TMPDIR/reads-network.json"
        jq -n --slurpfile reads "$TMPDIR/reads/results/EnvironmentReads.json" --slurpfile network "$TMPDIR/reads-network.json" '
          ([$reads[0]["#select"].tuples[] | select(.[0] == "read") | {(.[3]): .[2]}] | add) as $environment
          | ([$network[0].callSites[] | .readBy as $readBy | .targets[] | {(.value): $readBy}] | add) as $network
          | if ($environment | keys | any(test("/kimchi-bridge/")) | not) then error("reads: no kimchi-bridge read site to compare")
            elif $environment != $network then error("reads: network.jq and EnvReads.qll attribute these sites differently: \([$environment | keys[] | select($environment[.] != $network[.]) | "\(.) (EnvReads \($environment[.]), network.jq \($network[.] // "none"))"] | join("; "))")
            else "reads: network.jq and EnvReads.qll attribute \($environment | length) read sites alike" end
        ' -r >> "$out" || fail "the runtime attribution rules disagree"
      '';

    # Feed decoded query results directly to the release transform. A reviewed
    # key must have a non-blank reason and exactly its reviewed number of sites.
    kimchi-codeql-environment-review-guard = let
      key = "kimchi/src/env.ts#key[VarRef]";
      queryResults = tuples: builtins.toJSON {"#select" = {inherit tuples;};};
      checkReview = name: {
        columns,
        expectedFailure ? null,
        reason ? "One reviewed computed read.",
      }: let
        annotations = pkgs.writeText "kimchi-environment-${name}-annotations.json" (builtins.toJSON {
          environmentUnresolved.${key} = {
            inherit reason;
            sites = 1;
          };
        });
        reviewed = import ../extract/environment.nix {inherit annotations codeql pkgs;};
        reads = queryResults (map (column: ["fail" "unresolved computed environment read: ${key}" "kimchi/src/env.ts:3:${toString column}"]) columns);
        run = ''${lib.getExe reviewed.transform} "$TMPDIR"'';
      in ''
        printf '%s\n' ${lib.escapeShellArg reads} > "$TMPDIR/EnvironmentReads.json"
        ${
          if expectedFailure == null
          then ''${run} | jq -e '. == {variables: {}}' > /dev/null || fail "${name}: expected an empty surface"''
          else ''
            if output=$(${run} 2>&1); then
              fail '${name}: accepted a review that should be refused'
            fi
            case "$output" in
              *${lib.escapeShellArg expectedFailure}*) ;;
              *) fail "${name}: unexpected diagnostic: $output" ;;
            esac
          ''
        }
        echo '${name}: as expected'
      '';
      cases = {
        # An explanation consisting only of whitespace must not waive a read.
        blank-reason = {
          columns = [5];
          expectedFailure = "environmentUnresolved rows need a non-blank reason: ${key}";
          reason = " ";
        };
        # A review for one occurrence cannot waive a second occurrence.
        duplicate-site = {
          columns = [5 23];
          expectedFailure = "unresolved site count changed; review the row: ${key} (expected 1 unresolved sites, got 2)";
        };
        # One exact reviewed site succeeds without publishing a made-up key.
        reviewed-site.columns = [5];
        # An annotation cannot outlive the unresolved read it reviewed.
        stale-row = {
          columns = [];
          expectedFailure = "stale environmentUnresolved rows; delete the stale row: ${key}";
        };
      };
    in
      pkgs.runCommand "kimchi-codeql-environment-review-guard" {nativeBuildInputs = [pkgs.jq];} ''
        set -euETo pipefail
        shopt -s inherit_errexit 2>/dev/null || :
        fail() {
          echo "kimchi-codeql-environment-review-guard: $*" >&2
          exit 1
        }
        printf '%s\n' ${lib.escapeShellArg (queryResults [])} > "$TMPDIR/LaunchOverwrites.json"
        (
          ${lib.concatStrings (lib.mapAttrsToList checkReview cases)}
        ) > "$out"
      '';
  };
}
