# Generate `lib.mkOption` declarations for Claude's settings.json from the
# drift-checked sidecar (`packages/claude-code/extracted/` → `settings.paths`).
#
# The pinned CLI describes public inputs with --settings-schema. Private
# declarations inform unknown-key warnings but never generate options.
#
#   settings = {
#     publicKeys   = [ <sorted public roots> ];
#     internalKeys = [ <sorted owner-declared roots> ];
#     paths = {
#       "<dotted.path>" = {
#         type = "boolean"|"string"|"number"|"integer"|"array"
#              |"object"|"anyOf"|"never"|"any";
#         enum = [ ... ];   # optional
#       };
#     };
#   };
#
# Path grammar: nested keys use dots, user-keyed maps use `.*`, array elements
# use `[]`.
#
# Consumed by packages/claude-code/lib/nativeOptions.nix, which merges
# `.options` with the hand-authored exceptions and hands the result to
# mkClaude.nix's `native.settings`, already declared as
#   lib.types.submodule { freeformType = (pkgs.formats.json {}).type; options = …; }
# so generated options slot straight into that existing structure. Nothing else
# should call `generate` — a second call site is a second exception table.
#
# ── The three invariants this file exists to hold ───────────────────────────
#
# 1. Generate only public roots, never private declarations.
#
# 2. NO option may materialize a key the user never set. Every generated option
#    is `nullOr T` with `default = null`, and mkClaude lowers with
#    `aiCommon.filterNulls`, which drops both `null` and `{}` RECURSIVELY. An
#    unset nested submodule therefore evaluates to an all-null attrset, collapses
#    to `{}`, and is dropped before it can reach settings.json.
#
# 3. Arrays are NEVER given a typed element submodule — see `walkType`'s "array"
#    branch. `filterNulls` recurses into attrsets but NOT into lists, so a
#    `listOf (submodule { … })` element materializes `"serverCommand": null`
#    inside settings.json for every declared-but-unset element field, and
#    nothing downstream strips it. Array elements stay freeform.
#
# Hand-authored declarations always win (`externalPaths`). The report tracks
# stale hand declarations and shadowed overrides.
{lib}: let
  inherit (lib) types;

  sortStrs = lib.sort (a: b: a < b);

  # ── path parsing ──────────────────────────────────────────────────────────
  # One raw dotted segment can expand to TWO tree steps: `options[]` is the key
  # `options` followed by an element level.
  #
  # Re-parse the prefix so `*[]` becomes a wildcard followed by an element.
  parseSegment = s:
    if s == "[]"
    then [{kind = "elem";}]
    else if lib.hasSuffix "[]" s
    then parseSegment (lib.removeSuffix "[]" s) ++ [{kind = "elem";}]
    else if s == "*"
    then [{kind = "wild";}]
    else [
      {
        kind = "key";
        name = s;
      }
    ];

  segmentsOf = path: lib.concatMap parseSegment (lib.splitString "." path);

  # ── tree construction ─────────────────────────────────────────────────────
  emptyNode = {
    type = null;
    enum = null;
    children = {};
    wild = null;
    elem = null;
  };

  orEmpty = n:
    if n == null
    then emptyNode
    else n;

  insertPath = node: segs: leaf:
    if segs == []
    then
      node
      // {
        type = leaf.type or null;
        enum = leaf.enum or null;
      }
    else let
      s = builtins.head segs;
      rest = builtins.tail segs;
    in
      if s.kind == "wild"
      then node // {wild = insertPath (orEmpty node.wild) rest leaf;}
      else if s.kind == "elem"
      then node // {elem = insertPath (orEmpty node.elem) rest leaf;}
      else
        node
        // {
          children =
            node.children
            // {
              ${s.name} = insertPath (orEmpty (node.children.${s.name} or null)) rest leaf;
            };
        };

  joinPath = prefix: name:
    if prefix == ""
    then name
    else "${prefix}.${name}";
in rec {
  # ── seed override table ───────────────────────────────────────────────────
  # HAND-AUTHORED OVERRIDES, keyed by dotted path. Adding a future exception is
  # one row here.
  #
  # Values are finished option declarations, normally from `lib.mkOption`.
  #
  # An override only applies to a path that EXISTS in the sidecar. One that does
  # not is surfaced as `report.staleOverrides` rather than silently emitted, so
  # an upstream rename cannot leave a dead exception sitting here unnoticed.
  overrideTable = {
    # Open on purpose: the binary accepts arbitrary `custom:<name>` themes
    # alongside its built-ins, so neither the schema's enum nor an anyOf
    # branch set is a closed world here.
    theme = lib.mkOption {
      type = types.nullOr types.str;
      default = null;
      description = ''
        Claude UI theme. Left open rather than enumerated: the binary accepts
        arbitrary `custom:<name>` theme ids in addition to its built-ins.
      '';
    };
  };

  # ── the generator ─────────────────────────────────────────────────────────
  #
  #   generate {
  #     settings       # the sidecar's `settings` object
  #     freeformType   # (pkgs.formats.json {}).type
  #     overrides ? {} # path -> option
  #     externalPaths ? []  # paths hand-declared elsewhere; generator stands down
  #   }
  #   => { options = <attrsOf option declarations>; report = { … }; }
  #
  # Callers use `.options`; the schema check consumes `.report`.
  generate = {
    settings,
    freeformType,
    overrides ? {},
    externalPaths ? [],
  }: let
    inherit (settings) internalKeys publicKeys;
    allPaths = settings.paths;

    firstSegment = path: builtins.head (lib.splitString "." (builtins.head (lib.splitString "[" path)));

    # Invariant 1: public keys only, and belt-and-braces against anything that
    # also shows up in internalKeys.
    isPublic = path: let
      top = firstSegment path;
    in
      lib.elem top publicKeys && !(lib.elem top internalKeys);

    # A numbered anyOf branch is not a separate settings option.
    isBranchPath = path: lib.hasInfix "|" path;

    keptPaths = lib.filterAttrs (p: _: isPublic p && !(isBranchPath p)) allPaths;

    tree =
      lib.foldl'
      (acc: path: insertPath acc (segmentsOf path) keptPaths.${path})
      emptyNode
      (lib.attrNames keptPaths);

    describe = path: "Generated from the packaged claude-code settings schema (settings.json `${path}`).";

    # Map a projected node to its option type, or null for freeform passthrough.
    walkType = path: node: let
      enumVals = node.enum;
      t = node.type;
    in
      # On objects (hooks), enum lists valid keys rather than values.
      if enumVals != null && enumVals != [] && t != "object"
      then types.enum enumVals
      else if t == "boolean"
      then types.bool
      else if t == "string"
      then types.str
      else if t == "integer"
      then types.int
      else if t == "number"
      then types.number
      else if t == "array"
      then types.listOf freeformType
      else if t != "object"
      then null
      else if node.wild != null
      then let
        valueType = walkType "${path}.*" node.wild;
      in
        types.attrsOf (
          if valueType == null
          then freeformType
          else valueType
        )
      else if node.children != {}
      then
        types.submodule {
          inherit freeformType;
          options = walkChildren path node.children;
        }
      else types.attrsOf freeformType;

    # Hand-authored declarations own their entire subtree.
    walkOption = path: node: let
      type = walkType path node;
    in
      if lib.elem path externalPaths
      then null
      else
        overrides.${
          path
        } or (
          if type == null
          then null
          else
            lib.mkOption {
              type = types.nullOr type;
              default = null;
              description = describe path;
            }
        );

    walkChildren = prefix: children:
      lib.filterAttrs (_: option: option != null)
      (lib.mapAttrs (name: walkOption (joinPath prefix name)) children);

    # A path that IS in the sidecar, at any depth.
    knownPath = p: allPaths ? ${p};
  in {
    options = walkChildren "" tree.children;
    report = {
      # Exception-table rot: an override or hand-declaration aimed at a path
      # the binary no longer emits.
      staleOverrides = sortStrs (lib.filter (p: !(knownPath p)) (lib.attrNames overrides));
      staleExternalPaths = sortStrs (lib.filter (p: !(knownPath p)) externalPaths);
      # An override row that a hand-declaration shadows: `externalPaths` wins,
      # so the row is INERT. Either delete the hand
      # declaration and let the override own the path, or delete the row.
      shadowedOverrides =
        sortStrs (lib.filter (p: overrides ? ${p}) externalPaths);
    };
  };
}
