# What each option of the `--help` table ms-365-mcp-server prints is to its
# server definition: a typed setting lowered to argv, or an exclusion with its
# reason. `classification` judges every row of the committed option table and
# `report` diffs the two in both directions, so a release that adds or drops an
# option fails a check instead of leaving a flag nobody judged. Each setting's
# option comes from lib/extracted/options.nix, typed by the flag's placeholder:
# a flag that takes no value is a bool, one that takes a value a string.
#
# Read by modules/mcp-server.nix (the settings and argv of an
# `ai.mcpServers.ms-365-mcp` entry) and lib/mkMs365.nix;
# checks/factory-eval.nix reads `report`, `reportOf` and `settingNames`.
{lib}: let
  facts = import ../../../lib/extracted/facts.nix {inherit lib;};
  inherit (facts.load {dir = ../extracted;}) aggregate;
  options = facts.children aggregate "cli.options.<name>";

  excluded = reason: {inherit reason;};
  # A typed setting, named after its long flag as commander names it: without
  # the dashes and a `--no-` prefix, in camel case, so `--enabled-tools` is
  # `enabledTools` and `--no-message-signoff` is `messageSignoff`. `-v` has no
  # long flag, so its row names it.
  setting = {};

  # Why an option is excluded; one binding per group that shares a reason.
  actsOnce = excluded "acts once per invocation and exits, so it is not a setting";
  instanceListener = excluded "the hosted instance owns the listener and fixes its loopback bind from its port";
  localIdentity = excluded "pins the locally cached MSAL identity, which this owner does not use";
  needsEnvironment = excluded "needs environment variables that the option table does not type yet";
  orgModeAlias = excluded "an alias of --org-mode, which is typed";
  ownSignIn = excluded "selects the server's own authorization server or proxy-auth posture, which the shared proxy replaces";
  ownToken = excluded "changes the server's own token request or cloud, which the proxy's token fixes";

  classification = {
    "--allow-unauthenticated-discovery" = ownSignIn;
    "--allowed-scopes" = setting;
    "--app-mode" = ownSignIn;
    "--attachment-host" = needsEnvironment;
    "--attachment-port" = needsEnvironment;
    "--auth-browser" = ownSignIn;
    "--blob-output" = setting;
    "--cloud" = ownToken;
    "--default-timezone" = setting;
    "--discovery" = setting;
    "--eager-tools" = setting;
    "--enable-attachment-urls" = needsEnvironment;
    "--enable-auth-tools" = ownSignIn;
    "--enable-dynamic-registration" = ownSignIn;
    "--enable-mcp-apps" = setting;
    "--enabled-tools" = setting;
    "--enabled-tools-file" = setting;
    "--expected-home-account-id" = localIdentity;
    "--expected-username" = localIdentity;
    "--extra-scopes" = ownToken;
    "--force-work-scopes" = orgModeAlias;
    "--help" = actsOnce;
    "--http" = instanceListener;
    "--http-local-file-tools" = setting;
    "--list-accounts" = actsOnce;
    "--list-permissions" = actsOnce;
    "--list-presets" = actsOnce;
    "--login" = actsOnce;
    "--logout" = actsOnce;
    "--message-signoff-prefix" = setting;
    "--message-signoff-suffix" = setting;
    "--no-client-metadata-documents" = ownSignIn;
    "--no-dynamic-registration" = ownSignIn;
    "--no-message-signoff" = setting;
    "--obo" = ownSignIn;
    "--org-mode" = setting;
    "--preset" = setting;
    "--public-url" = ownSignIn;
    "--read-only" = setting;
    "--remove-account" = actsOnce;
    "--select-account" = actsOnce;
    "--strict-params" = setting;
    "--toon" = setting;
    "--trust-proxy-auth" = ownSignIn;
    "--user-fields" = setting;
    "--verify-login" = actsOnce;
    "--version" = actsOnce;
    "--work-mode" = orgModeAlias;
    "-v" = setting // {name = "verbose";};
  };

  settings = lib.filterAttrs (_: row: !(row ? reason)) classification;

  # The name commander stores a long flag's value under.
  commanderName = flag: lib.strings.toCamelCase (lib.removePrefix "no-" (lib.removePrefix "--" flag));

  # `{<flag> = <setting name>}` of setting `rows`, a row's own `name` winning.
  # Two flags naming one setting would merge into one option, so that is refused.
  settingNames = rows: let
    names = lib.mapAttrs (flag: row: row.name or (commanderName flag)) rows;
    flagsOf = lib.groupBy (flag: names.${flag}) (lib.attrNames rows);
    merged = lib.filter (name: lib.length flagsOf.${name} > 1) (lib.attrNames flagsOf);
  in
    if merged == []
    then names
    else throw "ms-365-mcp: two flags name one setting: ${lib.concatMapStringsSep ", " (name: "${name}, from ${lib.concatStringsSep " and " flagsOf.${name}}") merged}";

  names = settingNames settings;

  # A flag taking no value is a bool; one taking `<value>` or `[value]` a string.
  typeOfValue = {
    none = "bool";
    optional = "string";
    required = "string";
  };
  nodeOf = flag: record: {
    inherit (record) description;
    type =
      typeOfValue.${record.value}
      or (throw "ms-365-mcp option ${flag} takes a value of an unknown kind, ${record.value}");
  };
  nodes = lib.foldl' (all: flag: all // {${names.${flag}} = nodeOf flag options.${flag};}) {} (lib.attrNames settings);
  generated = import ../../../lib/extracted/options.nix {inherit lib;} {
    inherit nodes;
    tool = "ms-365-mcp-server";
  };

  # Commander reads an absent flag as false and an absent `--no-` flag as true,
  # so a boolean setting passes its bare flag only when it differs from that.
  # A setting that takes a value passes one `--flag=value` word, whatever the
  # value holds.
  wordOf = values: flag: let
    record = options.${flag};
    value = values.${names.${flag}};
    passed = value != null && (record.value != "none" || value != record.negated);
    word =
      if record.value == "none"
      then flag
      else "${flag}=${value}";
  in
    lib.optionals passed [word];

  # `settings` is keyed by flag, so sorted attribute names give argv flag order.
  settingsToArgs = values: lib.concatMap (wordOf values) (lib.attrNames settings);

  # Attribute names come sorted, so a difference of two such lists is sorted.
  without = have: lack: lib.subtractLists lack have;
  # A classification against an option table, both ways: the rows whose flag
  # the table lacks, and the options without a row.
  reportOf = {
    classification,
    options,
  }: {
    staleClassification = without (builtins.attrNames classification) (builtins.attrNames options);
    unclassifiedOptions = without (builtins.attrNames options) (builtins.attrNames classification);
  };
in {
  inherit reportOf settingNames settingsToArgs;

  # `{<preset> = [<Graph permission>]}`: what each preset the server lists asks
  # a signed-in user to consent to, for an instance's default scopes.
  permissions = facts.children aggregate "permissions.<name>";

  settingsOptions = generated.options;

  report = reportOf {inherit classification options;};
}
