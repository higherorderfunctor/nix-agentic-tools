# cspell:ignore iceman longcat mimo multimodal
# OpenCode Go preset families, their pool hints and their drift from the
# pinned catalog. Every tier is a provisional routing judgment from the
# per-model research; none was measured on the operator's Go workload.
{
  activeExclusionPrefixes ? [],
  guidance ? null,
  lib,
  modelIds ? null,
  # Catalog identities by model id; the drift check refuses a preset-routed id
  # whose identity is absent or has a null maker. Synthetic fixtures pass their own.
  modelIdentities ? (import ../../cliproxyapi/lib/vendors/opencode-go.nix {inherit lib;}).catalog.models,
}: let
  fact = import ../../cliproxyapi/lib/opencode-go-models.nix {inherit lib;};
  # This preset-scope rule limits which Go models need routing guidance here;
  # it does not restrict the models a CPA credential may serve. Module and
  # manual callers resolve the option first; coverage receives active prefixes.
  scopeOption = lib.mkOption {
    type = lib.types.attrsOf (lib.types.nullOr lib.types.nonEmptyStr);
    default = {};
    description = "Named case-insensitive model prefixes excluded from Go fit-guidance coverage. Set a name to null to remove its exclusion; this does not change CPA offers or runtime reach.";
  };
  refuses = model:
    lib.any (prefix: lib.hasPrefix (lib.toLower prefix) (lib.toLower model))
    activeExclusionPrefixes;
  vendor = "opencode-go";
  # Pool hints and overlap checks cover all chat models, independently of preset scope.
  catalog =
    if modelIds == null
    then builtins.attrNames fact.models
    else modelIds;

  scopedCatalog = lib.filter (id: !(refuses id)) catalog;

  # Shell-style glob as a full-match POSIX regex: `*`, `?` and `[...]`/`[!...]`.
  globRegex = glob:
    (lib.foldl' (state: char:
      if state.class
      then
        state
        // {
          class = char != "]";
          out =
            state.out
            + (
              if char == "!" && lib.hasSuffix "[" state.out
              then "^"
              else char
            );
        }
      else
        state
        // {
          class = char == "[";
          out =
            state.out
            + (
              if char == "*"
              then ".*"
              else if char == "?"
              then "."
              else if builtins.elem char ["." "+" "(" ")" "|" "{" "}" "^" "$" "\\"]
              then "\\${char}"
              else char
            );
        }) {
      class = false;
      out = "";
    } (lib.stringToCharacters glob))
    .out;
  matchesId = family: id: builtins.match (globRegex family.match) id != null;
  matches = family: lib.filter (matchesId family) catalog;

  families = {
    go-beam-contributor = {
      avoidFor = "sole judging; reasoning across huge documents; time-critical work that depends on free capacity; data that cannot be used for training or retained for 30 days";
      defaultEffort = "high";
      effort = "high for bounded reasoning; max is vendor advice, gains above high unknown";
      match = "beam-contributor";
      tier = "mid";
      useFor = "bounded rule reasoning; checkable implementation; only with workspace opt-in to training on inputs and outputs and 30-day data retention";
    };
    go-deepseek-v4-pro = {
      avoidFor = "image input; sole final judge; trusting April preview scores for the served checkpoint";
      defaultEffort = "high";
      effort = "high default, max for named hard reasoning; best setting untested on Go";
      match = "deepseek-v4-pro";
      tier = "strong";
      useFor = "bounded code repair and implementation; repository investigation with independent verification";
    };
    "go-deepseek-v4.1-flash" = {
      avoidFor = "sole correctness judge; hardest autonomous tasks without review";
      defaultEffort = "high";
      effort = "high; low for mechanical tasks; max only after a task-specific check";
      match = "deepseek-v4.1-flash";
      tier = "strong";
      useFor = "bounded implementation; tests drafted against explicit behavior; image-assisted repository tasks";
    };
    "go-deepseek-v4.1-flash-fast" = {
      avoidFor = "routine work that would drain the smaller pool; sole judging; work that requires measured latency";
      defaultEffort = "high";
      effort = "Go advertises low, high and max plus a reasoning switch. Try high for bounded implementation and low for mechanical work.";
      match = "deepseek-v4.1-flash-fast";
      tier = "strong";
      useFor = "provisional: bounded coding and image-assisted investigation with checks, when the fast offer's price and smaller pool fit";
    };
    go-gemini-4-argon = {
      avoidFor = "routine cheap work; trusting full 1M recall; output over 65K tokens through Go";
      defaultEffort = "medium";
      effort = "medium default, high for hard multi-file work, low for extraction";
      match = "gemini-4-argon";
      tier = "strong";
      useFor = "hard terminal and coding tasks; multimodal document analysis; large-context reasoning with checks";
    };
    "go-grok-4.7" = {
      avoidFor = "cheap mechanical work; xhigh by default; relying on full-window recall";
      defaultEffort = "high";
      effort = "high (vendor default); xhigh only for named hard tasks, at high token use";
      match = "grok-4.7";
      tier = "strong";
      useFor = "agentic knowledge work; coding with acceptance checks; an alternate-vendor implementer";
    };
    go-hy4 = {
      avoidFor = "sole judging; latency-sensitive work; hardest unattended runs";
      defaultEffort = "high";
      effort = "none or high; high is the vendor default";
      match = "hy4";
      tier = "mid";
      useFor = "provisional: bounded coding and long-horizon agent steps with review; chart and image analysis with checks";
    };
    go-hy4-flash = {
      avoidFor = "sole judging, complex repository-wide work, or long unattended runs";
      defaultEffort = "high";
      effort = "Go advertises none or high. Use high for bounded reasoning and none for mechanical tasks as provisional choices.";
      match = "hy4-flash";
      tier = "small";
      useFor = "provisional: search, extraction, summaries, simple tool tasks, and image-assisted reading with checks";
    };
    go-iceman-contributor-free = {
      avoidFor = "long autonomous tool loops; sole judging; inputs that must not be used for training";
      defaultEffort = null;
      effort = "leave unset; no effort levels advertised";
      match = "iceman-contributor-free";
      tier = "small";
      useFor = "provisional: disposable tool-free experiments and drafts with human checks; maker undisclosed";
    };
    go-kimi-k3 = {
      avoidFor = "routine extraction; latency-sensitive work; final presentation polish; sole judge";
      defaultEffort = "max";
      effort = "always thinks; max only on Go";
      match = "kimi-k3";
      tier = "strong";
      useFor = "multi-turn coding repairs and implementation; analytical work with verifiable deliverables";
    };
    "go-kimi-k3.1-pro" = {
      avoidFor = "latency-sensitive routine work at max; sole finance or legal auditor; trusting full-window accuracy";
      defaultEffort = "max";
      effort = "max default and the tested hard-task setting; low for bounded latency-sensitive work";
      match = "kimi-k3.1-pro";
      tier = "strong";
      useFor = "difficult terminal coding and tool-driven implementation; source-grounded research with checks";
    };
    "go-longcat-2.5" = {
      avoidFor = "provisional: sole judging; unattended long-horizon work; inputs that cannot be hosted in China (Global regions required)";
      defaultEffort = null;
      effort = "thinking on or off only; no effort levels advertised by Go";
      match = "longcat-2.5";
      tier = "mid";
      useFor = "provisional: bounded coding and tool tasks; visual code investigation with tests and review";
    };
    "go-mimo-v2.6-flash" = {
      avoidFor = "sole final judge; latency-critical work; long unattended tool runs (repetition untested)";
      defaultEffort = null;
      effort = "thinks by default; on/off switch, no effort levels";
      match = "mimo-v2.6-flash";
      tier = "strong";
      useFor = "low-cost coding and automation with executable acceptance criteria";
    };
    "go-mimo-v2.6-pro" = {
      avoidFor = "latency-sensitive routine work; sole final judgment; trusting the full 1M context";
      defaultEffort = null;
      effort = "thinks by default; on/off switch, no effort levels";
      match = "mimo-v2.6-pro";
      tier = "strong";
      useFor = "implementation and tool-driven investigation with concrete tests";
    };
    go-minimax-m3 = {
      avoidFor = "sole factual judge; hardest autonomous runs; trusting full 1M recall";
      defaultEffort = null;
      effort = "thinking on or off only; on for reasoning, off for simple turns";
      match = "minimax-m3";
      tier = "mid";
      useFor = "provisional: bounded coding and tool-assisted implementation; visual code investigation with checks";
    };
    "go-minimax-m3.1-flash" = {
      avoidFor = "latency-sensitive interaction; unchecked numeric claims; hardest unattended runs; sole judging";
      defaultEffort = "max";
      effort = "always adaptive; max is the vendor default and evaluated setting";
      match = "minimax-m3.1-flash";
      tier = "mid";
      useFor = "bounded code writing and background analytics with executable checks";
    };
    # OpenCode Go's 2026-12-03 pinned catalog (opencodeGo.models.minimax-m4)
    # describes a coding and agentic model with image inputs and tool support.
    go-minimax-m4 = {
      avoidFor = "sole judgment; unattended long-horizon work; relying on full-window recall";
      defaultEffort = "max";
      effort = "OpenCode Go advertises low, medium, high, xhigh and max; max is its catalog default.";
      match = "minimax-m4";
      tier = "mid";
      useFor = "provisional: bounded coding and tool-assisted implementation with executable checks; image-assisted investigation with review";
    };
    # Fit from Meta's Muse Ember 1.1 release and the pinned Go offer.
    "go-muse-ember-1.1-free" = {
      avoidFor = "sole judging; work that depends on temporary free capacity; data that cannot be retained for 30 days";
      defaultEffort = null;
      effort = "Go advertises minimal, low, medium, high, xhigh and max. Try medium for bounded work; Go lists no default.";
      match = "muse-ember-1.1-free";
      tier = "mid";
      useFor = "provisional: bounded agent and coding tasks with checks; image- and PDF-assisted reading in supported regions";
    };
    # The research groups 1.2 and 1.3: same role, effort ladder and training terms.
    go-muse-spark-contributor = {
      avoidFor = "content that must stay out of training; sole judging; trusting full-window recall";
      defaultEffort = "xhigh";
      effort = "minimal to xhigh, no max; xhigh has independent task evidence";
      match = "muse-spark-1.[23]-contributor";
      tier = "strong";
      useFor = "tool-driven coding and professional deliverables with checks, when training on inputs is acceptable";
    };
    "go-qwen3.7-plus" = {
      avoidFor = "sole diagnostic judgment; latency-sensitive work; million-token reasoning";
      defaultEffort = null;
      effort = "thinking on for analysis, off for mechanical work; no effort levels";
      match = "qwen3.7-plus";
      tier = "mid";
      useFor = "provisional: bounded tool-assisted analysis";
    };
    "go-qwen3.8-flash" = {
      avoidFor = "sole judging; hard synthesis; final prose polish; long autonomous runs";
      defaultEffort = "medium";
      effort = "medium; low or off for mechanical work; xhigh for named hard tasks";
      match = "qwen3.8-flash";
      tier = "mid";
      useFor = "provisional: bounded code, CLI, documentation and tool tasks";
    };
    "go-qwen3.8-max" = {
      avoidFor = "sole judge; unverified autonomous delivery; latency-sensitive tasks";
      defaultEffort = "medium";
      effort = "low, medium or xhigh plus a thinking switch; medium for bounded tasks (untested)";
      match = "qwen3.8-max";
      tier = "mid";
      useFor = "provisional: bounded repair candidates with executable validation";
    };
    go-qwen4-max = {
      avoidFor = "sole judging; terminal-heavy autonomous runs; whole-program replication; chart-heavy document reading; video input (untested); latency-sensitive work at xhigh";
      defaultEffort = "high";
      effort = "low, high or xhigh plus a thinking switch; high is the vendor default and passed one independent coding test; published benchmark scores are at xhigh, so move up only after a measured gain";
      match = "qwen4-max";
      tier = "mid";
      useFor = "provisional: implementation and code repair with executable checks; finance and professional-services agent tasks with checks";
    };
    go-step-5 = {
      avoidFor = "sole judging, unverified technical conclusions, or long unattended runs";
      defaultEffort = null;
      effort = "Go advertises low, medium, high, xhigh and max. Leave unset to use the provider default, or try medium for bounded tasks.";
      match = "step-5";
      tier = "strong";
      useFor = "provisional: bounded coding and professional analysis with acceptance checks, including tasks using images or video";
    };
    # Fit from the Savant release and the pinned Go offer.
    "go-subq-savant-1.4-free" = {
      avoidFor = "sole judging; relying on full-window recall; work that depends on temporary free capacity; data incompatible with retention or abuse review";
      defaultEffort = "high";
      effort = "Go advertises low, high and max, with high as its default.";
      match = "subq-savant-1.4-free";
      tier = "mid";
      useFor = "provisional: retrieval and synthesis across large documents or repositories with source checks; bounded coding with executable tests";
    };
  };

  # Monthly limit: the list-price dollars that empty the account's monthly
  # pool, so a lower limit weighs more per dollar. Free models say unlimited.
  poolHint = plan: match: let
    limits = fact.monthlyLimits.${plan};
    ids = matches {inherit match;};
    show = id:
      if limits.${id} == "unlimited"
      then "unlimited"
      else "$" + toString limits.${id};
    shown = lib.unique (map show ids);
  in
    lib.optionalString (ids != []) (
      if shown == ["unlimited"]
      then "${plan}: unlimited"
      else "${plan}: ${
        if lib.length shown == 1
        then lib.head shown
        else lib.concatMapStringsSep ", " (id: "${show id} (${id})") ids
      } of list-price use empties the monthly pool"
    );

  # Catalog ids that a selected preset and any other family selected on the
  # same runtime both match: the skill would show two rows for one id.
  # Family names are unique across vendors, so the shipped names identify the
  # presets, and a custom opencode-go family counts as another family.
  overlaps = selected:
    lib.concatMap (id: let
      matching = lib.filter (family: matchesId family id) selected;
      owners = map (family: "${family.vendor}.${family.name}") matching;
    in
      lib.optional (lib.length owners > 1 && lib.any (family: families ? ${family.name}) matching)
      "${id} (${lib.concatStringsSep ", " owners})")
    catalog;

  # Every vendor's families: the shipped set, or the caller's guidance.
  guidanceFamilies =
    if guidance == null
    then import ./families.nix // {opencode-go = families;}
    else guidance;

  # Coverage includes native guidance without copying it into Go families.
  # Missing/ambiguous human guidance fails here; a preset that no longer matches
  # any catalog model fails in unmatchedPresets. The maker refusal covers every routed
  # id, since guidance exclusions do not change which models a preset routes.
  drift = let
    flattened = (import ./select-families.nix {inherit lib;}).flatten guidanceFamilies;
    owners = id: lib.filter (family: matchesId family id) flattened;
    complete = family: (family.useFor or "") != "" && (family.avoidFor or "") != "" && (family.effort or "") != "";
  in
    map (id: "catalog model `${id}` matches no preset") (lib.filter (id: owners id == []) scopedCatalog)
    ++ map (id: "catalog model `${id}` matches several presets: ${lib.concatStringsSep ", " (map (family: "${family.vendor}.${family.name}") (owners id))}") (lib.filter (id: lib.length (owners id) > 1) scopedCatalog)
    ++ map (id: "catalog model `${id}` is routed by a preset but has no maker") (lib.filter (id: owners id != [] && (modelIdentities.${id}.maker or null) == null) catalog)
    ++ map (id: "catalog model `${id}` lacks fit guidance") (lib.filter (id: lib.any (family: !(complete family)) (owners id)) scopedCatalog);

  # Go presets that match no id in the unscoped catalog, by preset name. Only
  # the shipped-preset check asserts this. Skill builds assert drift alone,
  # because a consumer cannot fix a shipped preset and its own Go families may
  # target models the pinned catalog does not list.
  unmatchedPresets =
    map (name: "preset `${vendor}.${name}` matches no catalog model")
    (lib.filter (name: matches guidanceFamilies.${vendor}.${name} == [])
      (builtins.attrNames (guidanceFamilies.${vendor} or {})));
in {
  inherit drift families overlaps poolHint scopeOption unmatchedPresets vendor;
  plans = builtins.attrNames fact.monthlyLimits;
}
