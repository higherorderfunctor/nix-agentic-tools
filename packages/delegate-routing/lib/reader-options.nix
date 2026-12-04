# Module and manual skill builders share the credential Reader registration schema.
{lib}: let
  inherit (import ./vocabulary.nix) supportedRuntimes;
  usage = lib.mkOption {
    type = lib.types.nullOr (lib.types.submodule {
      options = {
        runtime = lib.mkOption {
          type = lib.types.enum supportedRuntimes;
          description = "Enabled runtime whose usage technique reads this pool.";
        };
        technique = lib.mkOption {
          type = lib.types.str;
          description = "Enabled usage technique with a non-empty command for this pool.";
        };
      };
    });
    default = null;
    description = "Canonical usage reader for this budget, resolved from the runtime's techniques.";
  };
  inherit (lib) mkOption types;
in {
  inherit usage;
  credentialUsage = mkOption {
    default = {};
    description = "Reader registrations by CPA instance/credential.";
    type = types.attrsOf (types.submodule {
      options = {
        inherit usage;
        layers = mkOption {
          type = types.listOf types.nonEmptyStr;
          default = [];
          description = "Layer names reachable through this credential, independently of measured allowance.";
        };
        meters = mkOption {
          default = {};
          description = "Windows supplied by this credential's Reader, grouped by layer.";
          type = types.attrsOf (types.submodule {
            options = {
              baseline = mkOption {
                type = types.bool;
                default = false;
                description = "Use this unnested subscription or main window as a baseline. Baseline windows reachable by the same model must have the same period.";
              };
              layer = mkOption {
                type = types.nonEmptyStr;
                description = "Configured layer this meter belongs to.";
              };
              models = mkOption {
                type = types.nullOr (types.nonEmptyListOf types.nonEmptyStr);
                default = null;
                description = "Canonical model IDs covered by this meter. Null covers every offer on this credential.";
              };
              window = mkOption {
                type = types.nonEmptyStr;
                description = "Exact Reader window key, with an optional `:child` for a nested window. A baseline must be unnested and use `monthly` or a positive whole number without leading zeros followed by `h` or `d`.";
              };
            };
          });
        };
        pin = mkOption {
          type = types.nullOr types.nonEmptyStr;
          default = null;
          description = "CPA auth index. Null asks the Reader to discover one eligible account.";
        };
        readerPool = mkOption {
          type = types.nonEmptyStr;
          description = "Expected pool label in the Reader response.";
        };
        transport = {
          retries = mkOption {
            type = types.ints.unsigned;
            default = 0;
            description = "Network retries per HTTP operation.";
          };
          timeout = mkOption {
            type = types.numbers.positive;
            default = 75;
            description = "HTTP timeout in seconds.";
          };
        };
      };
    });
  };
}
