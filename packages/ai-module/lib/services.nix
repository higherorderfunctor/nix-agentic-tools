# Daemon schema, launch-time environment and backend lowering share one source.
{lib}: let
  redact = import ../../../lib/redact {inherit lib;};
  inherit (import ../../../lib/extracted/render.nix {inherit lib;}) placeholder placeholderName;
  strictShellApplication = import ../../../lib/strict-shell-application.nix;
  claimAssertions = claims:
    lib.concatLists (lib.mapAttrsToList (group: keys:
      lib.mapAttrsToList (key: owners: {
        assertion = builtins.length owners <= 1;
        message = "ai.claims.${group}.${key}: claimed by ${lib.concatStringsSep " and " (lib.sort lib.lessThan owners)}";
      })
      keys)
    claims);
  defaulted = type: default: lib.mkOption {inherit type default;};
  identifier = "[A-Za-z_][A-Za-z0-9_]*";
  # A config file rendered at start: JSON text whose secrets are whole-string
  # `{$NAME}` placeholders (lib/extracted/render.nix), so the text is safe in
  # the store; `secrets` maps each NAME to the reference that fills it, or to a
  # redact.types.secretFile value, which fills it with a secret file's path.
  fileEntry = lib.types.submodule {
    options = {
      content = lib.mkOption {type = lib.types.str;};
      schema = lib.mkOption {
        # A bare path string carries no build input, so the isolated check
        # could not read it; only Nix paths and tracked store paths qualify.
        type = lib.types.nullOr (lib.types.addCheck lib.types.path (schema: builtins.isPath schema || builtins.hasContext (toString schema)));
        default = null;
        description = "Nix path or tracked store path (such as a derivation output) of the JSON Schema checked before runtime secrets are filled.";
      };
      secrets = defaulted (lib.types.attrsOf (redact.types.orSecretFile redact.types.redacted)) {};
      variable = lib.mkOption {type = lib.types.strMatching identifier;};
    };
  };
  serviceEntry = lib.types.submodule {
    options = {
      command = lib.mkOption {type = lib.types.nonEmptyListOf lib.types.str;};
      enable = defaulted lib.types.bool true;
      environment = defaulted redact.types.environment {};
      files = defaulted (lib.types.attrsOf fileEntry) {};
      ports = defaulted (lib.types.attrsOf lib.types.port) {};
      restart = defaulted (lib.types.enum ["always" "never" "on-failure"]) "on-failure";
      restartOnChange = defaulted (lib.types.listOf (lib.types.strMatching "/.*")) [];
    };
  };
  # Files whose content change restarts the service: the declared paths plus
  # every `redact.file` the environment and the rendered files read, secret
  # files included.
  triggers = entry: let
    values = builtins.attrValues entry.environment ++ lib.concatMap (file: builtins.attrValues file.secrets) (builtins.attrValues entry.files);
  in
    lib.sort lib.lessThan (lib.unique (entry.restartOnChange ++ lib.concatMap redact.filePaths values));
  # One sha256 over each trigger path and its bytes; `files` is shell words.
  # sha256sum names a file it cannot read and fails, so a missing trigger
  # never hashes as empty.
  digest = pkgs: files: "${pkgs.coreutils}/bin/sha256sum -- ${files} | ${pkgs.coreutils}/bin/sha256sum | ${pkgs.coreutils}/bin/cut -d ' ' -f1";
  # Where a Home Manager launcher records what its start read. The user
  # manager sets XDG_RUNTIME_DIR for every unit; the reconcile entry exports
  # it before reading.
  stampFile = name: ''"$XDG_RUNTIME_DIR"/${lib.escapeShellArg "ai-service-${name}.stamp"}'';
  # Every NAME of a `{$NAME}` string in a JSON value.
  placeholders = value:
    if builtins.isString value
    then lib.optional (placeholderName value != null) (placeholderName value)
    else if builtins.isAttrs value
    then lib.concatMap placeholders (builtins.attrValues value)
    else if builtins.isList value
    then lib.concatMap placeholders value
    else [];
  # Content and secrets are both known at evaluation, so a mismatch fails the
  # build instead of a start: a placeholder with no secret would reach the
  # daemon as literal text, and a secret with no placeholder is never read.
  checkFile = option: file: let
    used = lib.unique (placeholders (builtins.fromJSON (builtins.unsafeDiscardStringContext file.content)));
    missing = lib.subtractLists (builtins.attrNames file.secrets) used;
    unused = lib.subtractLists used (builtins.attrNames file.secrets);
  in
    if missing != []
    then throw "${option}: placeholders with no secret: ${lib.concatStringsSep ", " missing}"
    else if unused != []
    then throw "${option}: secrets with no placeholder: ${lib.concatStringsSep ", " unused}"
    else file;
  # The launcher's files live in a 0700 per-service runtime directory, each
  # named by `fileName`: `<key>.json` for a rendered file, `<VARIABLE>` for a
  # secret-file environment variable and `<key>-<NAME>` for a secret-file
  # placeholder. Identifiers hold no `.` or `-`, so the three never collide.
  fileName = "[A-Za-z0-9][A-Za-z0-9_.-]*";
  # One private launcher variable per secret read for a rendered file or
  # written as a secret file, never exported: argv is world-readable in
  # /proc, so only jq's own environment carries a value.
  slotsOf = name: entry: let
    environmentSlots = lib.mapAttrsToList (exported: value: {
      inherit exported value;
      option = "ai.services.${name}.environment.${exported}";
      target = exported;
    }) (lib.filterAttrs (_: redact.isAsFile) entry.environment);
    fileSlots = lib.concatLists (lib.mapAttrsToList (key: file:
      lib.mapAttrsToList (secret: value: {
        inherit key secret value;
        option = "ai.services.${name}.files.${key}.secrets.${secret}";
        target = "${key}-${secret}";
      })
      (checkFile "ai.services.${name}.files.${key}" file).secrets)
    entry.files);
    named = slot:
      if builtins.match fileName slot.target == null
      then throw "${slot.option}: a secret file is named after it, and file names must match ${fileName}"
      else slot;
  in
    lib.imap0 (index: slot: named slot // {variable = "_ai_secret_${toString index}";}) (environmentSlots ++ fileSlots);
  # Reads a slot's reference into its variable. A secret-file slot then holds
  # the path of a 0600 file with the value, written as the rendered files
  # are: a temporary copy, then a same-directory rename.
  readSlot = pkgs: slot: let
    assignment = redact.assign {
      inherit pkgs;
      inherit (slot) option variable;
      value =
        if redact.isAsFile slot.value
        then slot.value._redact.asFile
        else slot.value;
    };
    target = ''"$_ai_dir"/${lib.escapeShellArg slot.target}'';
  in
    if redact.isAsFile slot.value
    then ''
      ${assignment}
      _ai_file="$(${pkgs.coreutils}/bin/mktemp "$_ai_dir/.${slot.target}.XXXXXX")"
      printf '%s' "''$${slot.variable}" > "$_ai_file"
      ${pkgs.coreutils}/bin/mv -f -- "$_ai_file" ${target}
      ${slot.variable}=${target}''
    else assignment;
  # The 0700 per-service runtime directory every launcher file goes to. It is
  # chosen after the declared environment is applied, so a declared
  # XDG_RUNTIME_DIR or TMPDIR picks it as it does for the daemon.
  runtimeDirectory = pkgs: name: let
    coreutils = "${pkgs.coreutils}/bin";
  in ''
    if [ -n "''${XDG_RUNTIME_DIR:-}" ]; then
      _ai_dir="$XDG_RUNTIME_DIR"/${lib.escapeShellArg "ai-service-${name}"}
    else
      _ai_dir="''${TMPDIR:-/tmp}/ai-service-$(${coreutils}/id -u)-"${lib.escapeShellArg name}
    fi
    umask 077
    if ! ${coreutils}/mkdir -m 0700 -- "$_ai_dir" 2>/dev/null; then
      if [ -L "$_ai_dir" ] || [ ! -d "$_ai_dir" ] || [ ! -O "$_ai_dir" ]; then
        printf '%s\n' ${lib.escapeShellArg "ai.services.${name}: runtime directory must be an owned directory, not a symlink:"} "$_ai_dir" >&2
        exit 1
      fi
    fi
    ${coreutils}/chmod 0700 "$_ai_dir"
  '';
  # Build the exact template consumed by jq. Validation never sees runtime secrets.
  writeJsonTemplate = pkgs: name: file:
    pkgs.writeTextFile {
      inherit name;
      text = file.content;
      checkPhase = lib.optionalString (file.schema or null != null) ''
        (
          set -euETo pipefail
          shopt -s inherit_errexit 2>/dev/null || :
          ${lib.getExe pkgs.check-jsonschema} --schemafile ${lib.escapeShellArg "${file.schema}"} "$out"
        )
      '';
    };
  # Each file is rendered to `<key>.json`: jq replaces every placeholder with
  # its slot as a JSON string, the value or a secret file's path, into a 0600
  # temporary copy renamed in place, so the daemon never reads a partial
  # file. The daemon gets the path in `variable`.
  renderFile = pkgs: name: slots: key: file: let
    coreutils = "${pkgs.coreutils}/bin";
    own = lib.filter (slot: slot.key or null == key) slots;
    tokens = builtins.listToAttrs (map (slot: lib.nameValuePair (placeholder slot.secret) slot.variable) own);
    target = ''"$_ai_dir"/${lib.escapeShellArg "${key}.json"}'';
  in
    if builtins.match fileName key == null
    then throw "ai.services.${name}.files.${key}: file keys must match ${fileName}"
    else ''
      _ai_file="$(${coreutils}/mktemp "$_ai_dir/.${key}.XXXXXX")"
      # jq's filter and token names are literal text.
      # shellcheck disable=SC2016
      ${lib.concatMapStrings (slot: slot.variable + "=\"$" + slot.variable + "\" ") own}${pkgs.jq}/bin/jq --argjson tokens ${lib.escapeShellArg (builtins.toJSON tokens)} \
        'walk(. as $value | if type == "string" and ($tokens | has($value)) then $ENV[$tokens[$value]] else . end)' \
        ${writeJsonTemplate pkgs "ai-service-${name}-${key}.json" file} > "$_ai_file"
      ${coreutils}/mv -f -- "$_ai_file" ${target}
      export ${file.variable}=${target}
    '';
  mkLauncher = {
    pkgs,
    name,
    entry,
    stamp ? false,
  }: let
    inherit (entry) files;
    coreutils = "${pkgs.coreutils}/bin";
    slots = slotsOf name entry;
    slotNames = lib.concatMapStringsSep " " (slot: slot.variable) slots;
    stamped = stamp && triggers entry != [];
    # Each stamp block ends in a newline and is spliced at the start of the
    # line it precedes, so an unstamped launcher's text is unchanged.
    hashBlock = lib.optionalString stamped ''
      # Hashed before any secret is read: a file replaced after this
      # leaves the stamp older than the daemon, never newer.
      _ai_digest="$(${digest pkgs (lib.escapeShellArgs (triggers entry))})"
    '';
    stampBlock = lib.optionalString stamped ''
      # What this invocation read, for Home Manager's post-reload check.
      _ai_stamp=${stampFile name}
      _ai_temporary="$(${coreutils}/mktemp "$_ai_stamp.XXXXXX")"
      printf '%s %s\n' "$_ai_digest" "$INVOCATION_ID" > "$_ai_temporary"
      ${coreutils}/mv -f -- "$_ai_temporary" "$_ai_stamp"
    '';
    # Inherited exported slots must lose both their value and export flag
    # before any reader runs; resolved slots are private to this launcher.
    unsetSlots = lib.optionalString (slots != []) "unset ${slotNames}\n";
    variables = builtins.attrNames entry.environment ++ lib.mapAttrsToList (_: file: file.variable) files;
    clashes = lib.unique (lib.filter (variable: lib.count (other: other == variable) variables > 1) variables);
    reserved =
      map (variable: "ai.services.${name}.environment.${variable}") (lib.filter (lib.hasPrefix "_ai_") (builtins.attrNames entry.environment))
      ++ lib.mapAttrsToList (key: _: "ai.services.${name}.files.${key}.variable") (lib.filterAttrs (_: file: lib.hasPrefix "_ai_" file.variable) files);
  in
    if reserved != []
    then throw "${lib.concatStringsSep ", " reserved}: the _ai_ variable prefix is reserved for the service launcher"
    else if clashes != []
    then throw "ai.services.${name}: a file variable repeats another file's or an environment variable: ${lib.concatStringsSep ", " clashes}"
    else
      strictShellApplication pkgs {
        name = "ai-service-${name}";
        text = ''
          ${hashBlock}${unsetSlots}# Generated literal assignments: dollar signs and quotes are data.
          # shellcheck disable=SC2016,SC2089,SC2090
          {
          ${lib.concatStringsSep "\n" (lib.mapAttrsToList (variable: value:
            redact.assign {
              inherit pkgs value variable;
              export = true;
              option = "ai.services.${name}.environment.${variable}";
            })
          (lib.filterAttrs (_: value: !redact.isAsFile value) entry.environment))}
          ${lib.optionalString (slots != [] || files != {}) (runtimeDirectory pkgs name)}${lib.concatMapStringsSep "\n" (readSlot pkgs) slots}
          ${lib.concatMapStrings (slot: lib.optionalString (slot ? exported) "export ${slot.exported}=\"\$${slot.variable}\"\n") slots}:
          }
          ${lib.concatStrings (lib.mapAttrsToList (renderFile pkgs name slots) files)}${unsetSlots}${stampBlock}# shellcheck disable=SC2016
          exec ${lib.escapeShellArgs entry.command}
        '';
      };
  enabled = lib.filterAttrs (_: entry: entry.enable);
  # The one restart policy every backend lowers from. A daemon that exits at
  # once is restarted `restartSec` apart, so its sixth start lands at
  # 5 x 5 = 25 s: systemd's default 10 s interval never sees more than three
  # starts and never trips, leaving a crash loop in activating/auto-restart.
  # Five starts in five minutes trips an instant crash loop after 25 s and
  # leaves a daemon that stays up about a minute between crashes alone.
  restartPolicy = {
    restartSec = 5;
    startLimit = {
      burst = 5;
      intervalSec = 300;
    };
  };
  launch = stamp: pkgs: name: entry: "${mkLauncher {inherit pkgs name entry stamp;}}/bin/ai-service-${name}";
  # A reference, or a trigger file: a restartOnChange path is read at start
  # like a file reference, so it waits for the providers as one does.
  readsSecrets = entry:
    triggers entry
    != []
    || lib.any (value: value != null && !builtins.isString value) (builtins.attrValues entry.environment)
    || lib.any (file: file.secrets != {}) (builtins.attrValues entry.files);
  hmUnits = pkgs: services: {
    providerUnits,
    userServices,
  }: let
    # Each provider unit defined here, with the targets it is wanted by. A unit
    # declared but not defined in this configuration contributes no target.
    defined = lib.concatMap (unit: let
      name = lib.removeSuffix ".service" unit;
    in
      lib.optional (builtins.hasAttr name userServices) {
        inherit unit;
        targets = lib.sort lib.lessThan (lib.unique (userServices.${name}.Install.WantedBy or []));
      })
    providerUnits;
    # A reader pulls every provider in through Wants=, so under the union of
    # two providers' targets it would start one provider early, under the
    # other's target. Readers follow one target set or evaluation stops.
    targetSets = lib.unique (map (provider: provider.targets) defined);
    wantedBy =
      if builtins.length targetSets > 1
      then throw "ai.activationOrder.secretProviders: provider units ${lib.concatMapStringsSep ", " (provider: "${provider.unit} (${lib.concatStringsSep " " provider.targets})") defined} start under different targets, so a secret-reading service cannot start with all of them; give their units the same WantedBy"
      else if targetSets == [] || builtins.head targetSets == []
      then ["default.target"]
      else builtins.head targetSets;
  in
    lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux (lib.mapAttrs (name: entry: let
      secretReader = readsSecrets entry;
    in
      if secretReader && builtins.elem "${name}.service" providerUnits
      then throw "ai.services.${name}: a secret-reading service cannot be its own provider unit"
      else {
        Install.WantedBy =
          if secretReader
          then wantedBy
          else ["default.target"];
        Service = {
          ExecStart = launch true pkgs name entry;
          Restart =
            if entry.restart == "never"
            then "no"
            else entry.restart;
          RestartSec = restartPolicy.restartSec;
        };
        # Wants=, not Requires= or After= alone: DESIGN.md, Services.
        Unit =
          {
            After = ["network.target"] ++ lib.optionals secretReader providerUnits;
            Description = "${name} (ai.services)";
            StartLimitBurst = restartPolicy.startLimit.burst;
            StartLimitIntervalSec = restartPolicy.startLimit.intervalSec;
          }
          // lib.optionalAttrs secretReader {Wants = providerUnits;};
      }) (enabled services));
  # launchd's KeepAlive for each `restart` value.
  keepAlive = {
    always = true;
    never = false;
    "on-failure" = {SuccessfulExit = false;};
  };
  # systemd's default stop timeout, which the Linux unit inherits; launchd
  # sends SIGKILL after 20 s unless told otherwise.
  stopTimeoutSec = 90;
  # Home Manager's launchd agents for the enabled services on Darwin, keyed
  # by service name; empty elsewhere. The module (modules/homeManager) sets
  # `launchd.agents` from it. Each agent runs the unstamped launcher devenv
  # execs, because launchd sets no `$INVOCATION_ID` for the stamp to record.
  # The launcher exports the environment, so the plist carries none.
  hmAgents = pkgs: services: {homeDirectory}:
    lib.optionalAttrs pkgs.stdenv.hostPlatform.isDarwin (lib.mapAttrs (name: entry: let
      log = "${homeDirectory}/Library/Logs/ai-service-${name}.log";
    in {
      config = {
        ExitTimeOut = stopTimeoutSec;
        KeepAlive = keepAlive.${entry.restart};
        ProgramArguments = [(launch false pkgs name entry)];
        RunAtLoad = true;
        StandardErrorPath = log;
        StandardOutPath = log;
        ThrottleInterval = restartPolicy.restartSec;
        WorkingDirectory = homeDirectory;
      };
      enable = true;
    }) (enabled services));
  # Each systemd behavior launchd lacks: which services use it, and the
  # warning that names them.
  launchdGaps = {
    restartOnChange = {
      applies = entry: triggers entry != [];
      text = names: "ai.services: launchd does not restart a service when a file it read at start changes (a restartOnChange path or a file a reference reads); restart it with `launchctl kickstart -k gui/$(id -u)/org.nix-community.home.<name>`. Services: ${names}";
    };
    secretProviderOrder = {
      applies = readsSecrets;
      text = names: "ai.services: launchd has no start ordering, so a service can start before its secret provider has run or before the files it reads are in place; only its restart policy retries a failed start. Services: ${names}";
    };
    startLimit = {
      applies = entry: entry.restart != "never";
      text = names: "ai.services: launchd has no start limit, so a crash loop restarts every ${toString restartPolicy.restartSec} seconds instead of ending failed after ${toString restartPolicy.startLimit.burst} starts in ${toString restartPolicy.startLimit.intervalSec} seconds. Services: ${names}";
    };
  };
  # The module's (modules/homeManager) `warnings` for the enabled services:
  # on Darwin one per launchd gap a service uses; on a host with neither
  # systemd nor launchd one naming every service, since none is written;
  # none on Linux.
  hmWarnings = pkgs: services: let
    platform = pkgs.stdenv.hostPlatform;
    # `text` given the enabled services `applies` holds for, if any.
    warnWhere = applies: text: let
      names = builtins.attrNames (lib.filterAttrs (_: applies) (enabled services));
    in
      lib.optional (names != []) (text (lib.concatStringsSep ", " names));
  in
    if platform.isDarwin
    then lib.concatLists (lib.mapAttrsToList (_: gap: warnWhere gap.applies gap.text) launchdGaps)
    else lib.optionals (!platform.isLinux) (warnWhere (_: true) (names: "ai.services: this platform has neither systemd user units nor launchd agents, so these services are not written: ${names}"));
  devenvProcesses = pkgs: services:
    lib.mapAttrs (
      name: entry:
        {
          exec = launch false pkgs name entry;
          restart = {
            # systemd counts starts and devenv's native supervisor counts
            # restarts after the first start, so the same limit is one less
            # burst, over the same sliding window; DESIGN.md, Start limit.
            max = restartPolicy.startLimit.burst - 1;
            on =
              if entry.restart == "on-failure"
              then "on_failure"
              else entry.restart;
            window = restartPolicy.startLimit.intervalSec;
          };
        }
        // lib.optionalAttrs (triggers entry != []) {watch.paths = triggers entry;}
    ) (enabled services);
  # Restarts readers whose stamp is stale after sd-switch; DESIGN.md, Services.
  hmReconcile = pkgs: services: {
    providerUnits,
    systemctlPath,
    # Seconds each pass waits for running starts to stamp; DESIGN.md, Services.
    stampTimeout ? 90,
  }: let
    coreutils = "${pkgs.coreutils}/bin";
    watched = lib.filterAttrs (_: paths: paths != []) (lib.mapAttrs (_: triggers) (enabled services));
    names = builtins.attrNames watched;
    observer = index: name: ''
      observe_${toString index}() { observe ${lib.escapeShellArg "${name}.service"} ${stampFile name} ${lib.escapeShellArgs watched.${name}}; }
    '';
  in
    lib.optionalAttrs (pkgs.stdenv.hostPlatform.isLinux && watched != {}) {
      services-reconcile = {
        after = ["files" "secrets"];
        afterNodes = {
          devenv = [];
          hm = ["reloadSystemd"];
        };
        before = ["shell"];
        command = ''
          ctl=${lib.escapeShellArg systemctlPath}
          uid="$(${coreutils}/id -u)"
          export XDG_RUNTIME_DIR="''${XDG_RUNTIME_DIR:-/run/user/$uid}"
          prop() { "$ctl" --user show --property="$2" --value "$1"; }
          # Sets `fresh` once the unit's running invocation has stamped: yes or
          # no for its stamp against the trigger files now, inactive, or
          # unstamped when it stays active past the pass's `deadline` without
          # a stamp from its running invocation. Each unit is read at least once.
          observe() {
            local unit=$1 stamp=$2 state sub invocation current recorded started
            shift 2
            while :; do
              state="$(prop "$unit" ActiveState)"
              sub="$(prop "$unit" SubState)"
              if [ "$state" = failed ] || [ "$sub" = auto-restart ]; then
                printf 'ai.services: %s is %s (%s)\n' "$unit" "$state" "$sub" >&2
                false
              fi
              if [ "$state" != active ]; then
                fresh=inactive
                return
              fi
              invocation="$(prop "$unit" InvocationID)"
              recorded="" started=""
              [ ! -f "$stamp" ] || read -r recorded started < "$stamp"
              if [ "$started" = "$invocation" ]; then
                current="$(${digest pkgs ''"$@"''})"
                fresh=no
                [ "$recorded" != "$current" ] || fresh=yes
                return
              fi
              if [ "$SECONDS" -ge "$deadline" ]; then
                fresh=unstamped
                return
              fi
              ${coreutils}/sleep 0.2
            done
          }
          ${lib.concatStrings (lib.imap0 observer names)}
          reconcile() {
            local provider load result index
            for provider in ${lib.escapeShellArgs providerUnits}; do
              load="$(prop "$provider" LoadState)"
              if [ "$load" != not-found ]; then
                result="$(prop "$provider" Result)"
                if [ "$result" != success ]; then
                  printf 'ai.services: secret provider %s last ran with Result=%s\n' "$provider" "$result" >&2
                  false
                fi
              fi
            done
            units=(${lib.escapeShellArgs (map (name: "${name}.service") names)})
            stale=() restart=()
            deadline=$((SECONDS + ${toString stampTimeout}))
            for index in "''${!units[@]}"; do
              "observe_$index"
              if [ "$fresh" = no ] || [ "$fresh" = unstamped ]; then
                stale+=("$index")
                restart+=("''${units[index]}")
              fi
            done
            if [ "''${#stale[@]}" -gt 0 ]; then
              "$ctl" --user try-restart "''${restart[@]}"
              deadline=$((SECONDS + ${toString stampTimeout}))
              for index in "''${stale[@]}"; do
                "observe_$index"
                if [ "$fresh" != yes ]; then
                  printf 'ai.services: %s did not restart onto its current trigger files (%s)\n' "''${units[index]}" "$fresh" >&2
                  false
                fi
              done
            fi
          }
          skip() { printf 'ai.services: the user manager is not running (%s); skipping service reconciliation\n' "$1"; }
          status="$("$ctl" --user is-system-running 2>&1 || :)"
          case "$status" in
            running | degraded) reconcile ;;
            starting | stopping) skip "$status" ;;
            *)
              manager="$("$ctl" --system show --property=ActiveState --value "user@$uid.service" 2>&1)" || manager="unknown: $manager"
              if [ "$manager" = active ]; then
                printf 'ai.services: user@%s.service is active, but its manager reports: %s\n' "$uid" "$status" >&2
                false
              fi
              skip "user@$uid.service: $manager"
              ;;
          esac
        '';
      };
    };
in {
  inherit claimAssertions devenvProcesses hmAgents hmReconcile hmUnits hmWarnings mkLauncher serviceEntry triggers;
}
