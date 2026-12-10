# Drift and shape checks for the option table the built server prints with
# `--help`. `ms-365-help-fixtures` runs the parser on saved help text, and
# `ms-365-mcp-extracted` compares the committed sidecar with a fresh extraction
# by the recipe's `passthru.extracted`. The fixture is what keeps a regeneration
# from turning a collapsed extraction into the new committed truth.
{
  extractedLib,
  lib,
  pkgs,
  self,
  ...
}: let
  inherit (extractedLib {inherit pkgs;}) mkOwnerCheck;
  python = "${pkgs.python3}/bin/python3";
  jq = lib.getExe pkgs.jq;
  # What the v0.196.1 server prints for `--help`, verbatim: the header and eight
  # of its 49 rows, covering every row shape the parser handles. Commander starts
  # every description two columns past its table's longest flag and wraps it at
  # 80 columns, so a wrapped line begins at column 37. Nix strips the string's
  # common indentation, so each row keeps exactly commander's two-column indent.
  help = ''
    Usage: ms-365-mcp-server [options]

    Microsoft 365 MCP Server

    Options:
      -V, --version                      output the version number
      -v                                 Enable verbose logging
      --login                            Login to Microsoft account
      --select-account <accountId>       Select a specific account by ID
      --no-message-signoff               Disable both message signoffs, overriding
                                         the env vars.
      --http [address]                   Use Streamable HTTP transport instead of
                                         stdio. Format: [host:]port (e.g.,
                                         "localhost:3000", ":3000", "3000").
                                         Default: all interfaces on port 3000
      --no-dynamic-registration          Keep OAuth Dynamic Client Registration
                                         off, even when
                                         --enable-dynamic-registration or
                                         MS365_MCP_ENABLE_DCR is set. Equivalent
                                         env var: MS365_MCP_DISABLE_DCR=true.
      -h, --help                         display help for command
  '';
  # The same help with one line inside the list that is neither a row nor the
  # wrapped rest of one.
  unclassifiable = lib.replaceStrings ["Options:\n"] ["Options:\n  Read the README instead\n"] help;
  refused = "ms-365-help: option line not understood: '  Read the README instead'";
in {
  checks =
    {
      ms-365-help-fixtures = let
        # One row per field a reader relies on, each a shape the parser can get
        # wrong on its own. The description of `--no-dynamic-registration` wraps
        # onto a line that starts with another flag.
        expected = {
          "--http.description" = ''Use Streamable HTTP transport instead of stdio. Format: [host:]port (e.g., "localhost:3000", ":3000", "3000"). Default: all interfaces on port 3000'';
          "--http.value" = "optional";
          "--login.negated" = false;
          "--login.short" = null;
          "--login.value" = "none";
          "--no-dynamic-registration.description" = ''Keep OAuth Dynamic Client Registration off, even when --enable-dynamic-registration or MS365_MCP_ENABLE_DCR is set. Equivalent env var: MS365_MCP_DISABLE_DCR=true.'';
          "--no-message-signoff.negated" = true;
          "--select-account.value" = "required";
          "--version.short" = "-V";
        };
        expect = key: value: let
          flag = lib.head (lib.splitString "." key);
          field = lib.last (lib.splitString "." key);
        in ''
          flag=${lib.escapeShellArg flag} field=${lib.escapeShellArg field} expected=${lib.escapeShellArg (builtins.toJSON value)}
          if ! "$jq" -e --arg flag "$flag" --arg field "$field" --argjson expected "$expected" '.cli.options[$flag][$field] == $expected' actual.json > /dev/null; then
            echo "FAIL: $flag.$field is $("$jq" -c --arg flag "$flag" --arg field "$field" '.cli.options[$flag][$field]' actual.json), expected $expected" >&2
            exit 1
          fi
        '';
      in
        pkgs.runCommand "ms-365-help-fixtures" {inherit jq python;} ''
          set -euETo pipefail
          shopt -s inherit_errexit 2>/dev/null || :
          "$python" -I ${../extract/cli.py} < ${pkgs.writeText "ms-365-mcp-server-help.txt" help} > actual.json
          ${lib.concatStrings (lib.mapAttrsToList expect expected)}
          "$jq" -e '.cli.options | keys == ["--help", "--http", "--login", "--no-dynamic-registration", "--no-message-signoff", "--select-account", "--version", "-v"]' actual.json > /dev/null \
            || { echo "FAIL: rows parsed: $("$jq" -c '.cli.options | keys' actual.json)" >&2; exit 1; }
          if "$python" -I ${../extract/cli.py} < ${pkgs.writeText "ms-365-mcp-server-help-unclassifiable.txt" unclassifiable} > unclassifiable.json 2> unclassifiable.err; then
            echo "FAIL: a line that is not an option was skipped: $("$jq" -c '.cli.options | keys' unclassifiable.json)" >&2
            exit 1
          fi
          grep -Fx ${lib.escapeShellArg refused} unclassifiable.err > /dev/null \
            || { echo "FAIL: refused for another reason:" >&2; cat unclassifiable.err >&2; exit 1; }
          touch "$out"
        '';
    }
    // mkOwnerCheck {
      dir = ../extracted;
      name = "ms-365-mcp";
      extracted.x86_64-linux = self.ciPackages.x86_64-linux.ms-365-mcp.passthru.extracted;
      # Read again after every regeneration, so a regeneration that retypes the
      # value fails here instead of becoming the committed truth. The need names
      # the leaf row of facts.json because a need compares the entry at its key
      # whole: on the option record alone it would pin the description too.
      needs = [
        {
          key = "cli.options.--http.value";
          value = "optional";
        }
      ];
    };
}
