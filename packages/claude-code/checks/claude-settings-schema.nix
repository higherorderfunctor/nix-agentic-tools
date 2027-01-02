# Exception-table rot guard for the generated `ai.claude.native.settings`
# option surface.
#
# Most of that surface is DERIVED: `generateSettingsOptions.nix` walks the
# settings schema the packaged binary emits about itself and declares one typed
# option per path. The parts that are NOT derived are two small hand tables —
# `overrideTable` and the hand-authored declarations in `nativeOptions.nix`
# — and a hand table's failure mode is silence. An override aimed at a key
# upstream renamed simply stops applying; a hand declaration for a key upstream
# dropped keeps offering an option that writes a setting Claude now ignores.
# Neither breaks an eval, so neither is visible without asking.
#
# So ask, on every claude-code bump, in the PR that caused it:
#
#   * `staleOverrides` / `staleExternalPaths` — a table row pointed at a path
#     the binary no longer emits. Delete the row (or fix the spelling).
#   * `shadowedOverrides` — a row in BOTH tables. `externalPaths` wins, so the
#     override row is dead code. Delete one side.
#
# Eval-only: readFile plus a module-system walk. No IFD, no derivation built,
# and no ~390 MB claude-code binary.
{
  harness,
  lib,
  pkgs,
  ...
}: {
  checks = let
    inherit (harness) checkRows rejectsChange;
    claudeFact = let
      extracted = import ../../../lib/extracted/facts.nix {inherit lib;};
    in
      extracted.get (extracted.load {dir = ../extracted;}).aggregate;
    # The sidecar carries no version of its own; the sources file is what the
    # extraction was run against.
    claudeVersion =
      (builtins.fromJSON (builtins.readFile ../sources.json)).version;
    surface = import ../lib/nativeOptions.nix {
      inherit claudeFact lib pkgs;
    };
    inherit (surface) report;

    # ── Composed-surface behavior ────────────────────────────────
    # The rules above interrogate the REPORT. These run real values through the
    # option surface a user actually gets — generated options and hand-authored
    # ones merged — because the two can disagree and the report cannot see it.
    #
    # This exists because a dev harness that exercised the generator in ISOLATION
    # reported a bad `tui` value as accepted. It was a harness artifact: it listed
    # `tui` among the paths the generator stands down for, without supplying the
    # hand declaration that was supposed to take over, so the value fell through
    # to the freeform type. The real surface rejects it. A test that can pass for
    # a reason unrelated to the thing it names is worse than no test, so the
    # assertion lives here against the composed surface instead.
    evalSurface = def:
      (lib.evalModules {
        modules = [
          {
            options.native.settings = lib.mkOption {
              type = lib.types.submodule {
                freeformType = (pkgs.formats.json {}).type;
                inherit (surface) options;
              };
              default = {};
            };
          }
          {native.settings = def;}
        ];
      })
    .config
    .native.settings;

    behaviorRows = {
      "generated cleanupPeriodDays must reject a string rather than degrade to freeform" = rejectsChange (def: (evalSurface def).cleanupPeriodDays) {
        valid.cleanupPeriodDays = 30;
        invalid.cleanupPeriodDays = "thirty";
        expected = 30;
      };
      "generated footerLinksRegexes must reject a scalar" = rejectsChange (def: (evalSurface def).footerLinksRegexes) {
        valid.footerLinksRegexes = [];
        invalid.footerLinksRegexes = "not a list";
        expected = [];
      };
      # The public input schema includes manual even though Claude rewrites it.
      "generated permissions.defaultMode must accept manual but reject an unknown enum value" = rejectsChange (def: (evalSurface def).permissions.defaultMode) {
        valid.permissions.defaultMode = "manual";
        invalid.permissions.defaultMode = "bogus";
        expected = "manual";
      };
      "generated policyHelper.timeoutMs must reject fractional numbers" = rejectsChange (def: (evalSurface def).policyHelper.timeoutMs) {
        valid.policyHelper.timeoutMs = 1000;
        invalid.policyHelper.timeoutMs = 1000.5;
        expected = 1000;
      };
    };

    # Each entry: a field that must be empty, and what a non-empty one means.
    emptinessRules = [
      {
        field = "shadowedOverrides";
        remedy = ''
          A path is in BOTH hand tables: `overrideTable` and the hand-authored
          declarations. The hand declaration wins, so the override row is dead
          code that looks live. Delete one side — keeping both is how a future
          edit lands in the half that is not used.
        '';
      }
      {
        field = "staleExternalPaths";
        remedy = ''
          A hand-authored declaration in
          packages/claude-code/lib/nativeOptions.nix names a key the
          packaged binary no longer declares. The option still exists and still
          writes into settings.json, where Claude now ignores it silently.
          Delete the declaration, or re-point it.
        '';
      }
      {
        field = "staleOverrides";
        remedy = ''
          A row in `overrideTable` (packages/claude-code/lib/generateSettingsOptions.nix)
          names a path the packaged binary no longer emits, so it applies to
          nothing. Delete the row, or re-point it at the key upstream renamed to.
        '';
      }
    ];

    reportRows = builtins.listToAttrs (map (rule: {
        name = ''
          report.${rule.field} is not empty: ${lib.concatStringsSep ", " report.${rule.field}}
          ${rule.remedy}'';
        value = report.${rule.field} == [];
      })
      emptinessRules);
  in {
    claude-settings-schema =
      assert checkRows "Claude ${claudeVersion} settings schema report" reportRows;
      assert checkRows "Claude ${claudeVersion} composed settings" behaviorRows;
        pkgs.runCommandLocal "claude-settings-schema-check" {} ''
          set -euETo pipefail
          shopt -s inherit_errexit 2>/dev/null || :
          echo "ok — ${toString (builtins.length (lib.attrNames surface.options))} native.settings options, no stale or shadowed exception-table rows, ${toString (builtins.length (lib.attrNames behaviorRows))} composed-surface cases green" > "$out"
        '';
  };
}
