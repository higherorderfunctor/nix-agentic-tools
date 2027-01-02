#!/usr/bin/env node

/** The package build reads Kimchi and pi with TypeScript to produce settings facts. */

import { readdir, readFile, writeFile } from "node:fs/promises";
import { dirname, join, resolve } from "node:path";
import { pathToFileURL } from "node:url";

function fail(message) {
  throw new Error(`kimchi-extract: ${message}`);
}

function parseArguments(argv) {
  const result = {};
  for (let index = 0; index < argv.length; index += 2) {
    const name = argv[index];
    const value = argv[index + 1];
    if (!name?.startsWith("--") || value === undefined)
      fail(`invalid argument list near ${name ?? "<end>"}`);
    result[name.slice(2)] = value;
  }
  for (const name of [
    "annotations",
    "kimchi-lock",
    "kimchi-source",
    "kimchi-source-url",
    "kimchi-version",
    "out",
    "pi-agent-core-package",
    "pi-ai-package",
    "pi-package",
    "pi-tui-package",
    "typebox-package",
    "typescript",
  ]) {
    if (!result[name]) fail(`missing --${name}`);
  }
  return result;
}

async function filesUnder(root, accepted) {
  const found = [];
  async function visit(directory) {
    for (const entry of await readdir(directory, { withFileTypes: true })) {
      const path = join(directory, entry.name);
      if (entry.isDirectory()) {
        if (!accepted.excludedDirectories.has(entry.name)) await visit(path);
      } else if (accepted.file(path)) {
        found.push(path);
      }
    }
  }
  await visit(root);
  return found.sort();
}

function sortObject(value) {
  return Object.fromEntries(
    Object.entries(value).sort(([left], [right]) => left.localeCompare(right)),
  );
}

function syntaxName(node, ts) {
  if (
    ts.isIdentifier(node) ||
    ts.isStringLiteralLike(node) ||
    ts.isNumericLiteral(node)
  )
    return node.text;
  if (
    ts.isComputedPropertyName(node) &&
    ts.isStringLiteralLike(node.expression)
  )
    return node.expression.text;
  return undefined;
}

// The symbol `node` refers to, through any import alias.
function symbolAt(node, checker, ts) {
  const symbol = checker.getSymbolAtLocation(node);
  return symbol && symbol.flags & ts.SymbolFlags.Alias
    ? checker.getAliasedSymbol(symbol)
    : symbol;
}

// The initializer of the constant `identifier` names, resolved through the
// checker (so a same-named constant elsewhere can never stand in for it).
function constantInitializer(identifier, checker, ts) {
  const symbol = symbolAt(identifier, checker, ts);
  const initializers = (symbol?.declarations ?? [])
    .filter(
      (declaration) =>
        ts.isVariableDeclaration(declaration) && declaration.initializer,
    )
    .map((declaration) => declaration.initializer);
  if (initializers.length !== 1)
    fail(
      `cannot resolve constant ${identifier.text} in ${identifier.getSourceFile().fileName} (${initializers.length} initialized declarations)`,
    );
  return initializers[0];
}

function literalValue(node, ts, checker, seen = new Set()) {
  // pi's defaults are exported as a readonly object with singleton property
  // types; ask the checker for SETTINGS_DEFAULTS.defaultProjectTrust's value.
  if (ts.isPropertyAccessExpression(node)) {
    const type = checker.getTypeAtLocation(node);
    if (type.isStringLiteral?.()) return type.value;
  }
  if (ts.isStringLiteralLike(node) || ts.isNumericLiteral(node))
    return node.text;
  if (node.kind === ts.SyntaxKind.TrueKeyword) return true;
  if (node.kind === ts.SyntaxKind.FalseKeyword) return false;
  if (node.kind === ts.SyntaxKind.NullKeyword) return null;
  if (ts.isPrefixUnaryExpression(node) && ts.isNumericLiteral(node.operand)) {
    const number = Number(node.operand.text);
    return node.operator === ts.SyntaxKind.MinusToken ? -number : number;
  }
  if (ts.isArrayLiteralExpression(node))
    return node.elements.map((element) =>
      literalValue(element, ts, checker, seen),
    );
  if (ts.isObjectLiteralExpression(node)) {
    const object = {};
    for (const property of node.properties) {
      if (
        !ts.isPropertyAssignment(property) &&
        !ts.isShorthandPropertyAssignment(property)
      ) {
        fail(`unsupported object member ${property.getText()}`);
      }
      const name = syntaxName(property.name, ts);
      if (name === undefined)
        fail(`unsupported computed object key ${property.name.getText()}`);
      object[name] = ts.isShorthandPropertyAssignment(property)
        ? literalValue(property.name, ts, checker, seen)
        : literalValue(property.initializer, ts, checker, seen);
    }
    return object;
  }
  if (ts.isIdentifier(node)) {
    if (seen.has(node.text))
      fail(`constant cycle while evaluating ${node.text}`);
    return literalValue(
      constantInitializer(node, checker, ts),
      ts,
      checker,
      new Set([...seen, node.text]),
    );
  }
  fail(`unsupported constant expression ${node.getText()}`);
}

// Group declarations from the supplied files by name. Keep all matches so
// requireDeclaration can report ambiguity when it needs a single declaration.
function declarationIndex(sourceFiles, ts) {
  const declarations = new Map();
  const add = (name, node) => {
    if (!declarations.has(name)) declarations.set(name, []);
    declarations.get(name).push(node);
  };
  for (const sourceFile of sourceFiles) {
    function visit(node) {
      if (
        (ts.isInterfaceDeclaration(node) ||
          ts.isTypeAliasDeclaration(node) ||
          ts.isFunctionDeclaration(node)) &&
        node.name
      ) {
        add(node.name.text, node);
      }
      if (ts.isVariableDeclaration(node) && ts.isIdentifier(node.name))
        add(node.name.text, node);
      ts.forEachChild(node, visit);
    }
    visit(sourceFile);
  }
  return declarations;
}

function requireDeclaration(declarations, name, predicate = () => true) {
  const found = (declarations.get(name) ?? []).filter(predicate);
  if (found.length !== 1) {
    const where = found.map((declaration) => {
      const sourceFile = declaration.getSourceFile();
      const { line } = sourceFile.getLineAndCharacterOfPosition(
        declaration.getStart(),
      );
      return `${sourceFile.fileName}:${line + 1}`;
    });
    fail(
      found.length === 0
        ? `TypeScript declaration ${name} was not found in the expected form`
        : `TypeScript declaration ${name} is declared ${found.length} times (${where.join(", ")}); the extraction cannot tell which one Kimchi uses`,
    );
  }
  return found[0];
}

// The declaration `name` refers to at the top level of `sourceFile`: its own
// declaration or the one it imports, never a same-named one elsewhere.
function declarationInScope(sourceFile, name, predicate, checker, ts) {
  let symbol = checker
    .getSymbolsInScope(
      sourceFile,
      ts.SymbolFlags.Value | ts.SymbolFlags.Type | ts.SymbolFlags.Alias,
    )
    .find((candidate) => candidate.name === name);
  if (symbol && symbol.flags & ts.SymbolFlags.Alias)
    symbol = checker.getAliasedSymbol(symbol);
  const found = (symbol?.declarations ?? []).filter(predicate);
  if (found.length !== 1)
    fail(
      `${sourceFile.fileName} does not reach exactly one ${name} in the expected form (found ${found.length})`,
    );
  return found[0];
}

function docsFor(symbol, checker, ts) {
  const text = ts
    .displayPartsToString(symbol?.getDocumentationComment(checker) ?? [])
    .trim();
  return text || undefined;
}

function descriptorForType(type, node, checker, ts, options = {}) {
  const typeFlags =
    ts.TypeFormatFlags.NoTruncation | ts.TypeFormatFlags.InTypeAlias;
  const typeExpression = checker.typeToString(type, node, typeFlags);
  const descriptor = { typeExpression };
  const members = type.isUnion() ? type.types : [type];
  const material = members.filter(
    (member) =>
      !(
        member.flags &
        (ts.TypeFlags.Undefined | ts.TypeFlags.Null | ts.TypeFlags.Never)
      ),
  );
  const literals = material.filter(
    (member) =>
      member.isStringLiteral?.() ||
      member.isNumberLiteral?.() ||
      member.flags & ts.TypeFlags.BooleanLiteral,
  );
  if (typeExpression === "boolean") {
    descriptor.type = "boolean";
  } else if (literals.length === material.length && literals.length > 0) {
    descriptor.type = "enum";
    descriptor.enum = literals.map((member) => {
      if (member.isStringLiteral?.() || member.isNumberLiteral?.())
        return member.value;
      return checker.typeToString(member, node) === "true";
    });
  } else if (
    material.length === 1 &&
    material[0].flags & ts.TypeFlags.StringLike
  ) {
    descriptor.type = "string";
  } else if (
    material.length === 1 &&
    material[0].flags & ts.TypeFlags.NumberLike
  ) {
    descriptor.type = "number";
  } else if (
    material.length === 1 &&
    material[0].flags & ts.TypeFlags.BooleanLike
  ) {
    descriptor.type = "boolean";
  } else if (material.length === 1 && checker.isArrayType(material[0])) {
    descriptor.type = "array";
    if (options.deep) {
      const arguments_ = checker.getTypeArguments(material[0]);
      if (arguments_[0])
        descriptor.items = descriptorForType(
          arguments_[0],
          node,
          checker,
          ts,
          options,
        );
    }
  } else if (material.length === 1 && material[0].flags & ts.TypeFlags.Object) {
    descriptor.type = "object";
    if (options.deep) {
      const properties = {};
      for (const property of checker.getPropertiesOfType(material[0])) {
        const declaration =
          property.valueDeclaration ?? property.declarations?.[0] ?? node;
        const propertyType = checker.getTypeOfSymbolAtLocation(
          property,
          declaration,
        );
        const child = descriptorForType(
          propertyType,
          declaration,
          checker,
          ts,
          options,
        );
        if (property.flags & ts.SymbolFlags.Optional) child.optional = true;
        const description = docsFor(property, checker, ts);
        if (description) child.description = description;
        properties[property.name] = child;
      }
      if (Object.keys(properties).length > 0)
        descriptor.properties = sortObject(properties);
      const index = checker
        .getIndexInfosOfType(material[0])
        .find(
          (info) =>
            info.keyType.flags &
            (ts.TypeFlags.StringLike | ts.TypeFlags.TemplateLiteral),
        );
      if (index)
        descriptor.additionalProperties = descriptorForType(
          index.type,
          node,
          checker,
          ts,
          options,
        );
    }
  } else if (material.length > 1) {
    descriptor.type = "union";
    if (options.deep)
      descriptor.alternatives = material.map((member) =>
        descriptorForType(member, node, checker, ts, options),
      );
    if (literals.length > 0) {
      descriptor.enum = literals.map(
        (member) =>
          member.value ?? checker.typeToString(member, node) === "true",
      );
    }
  } else {
    descriptor.type = "named";
  }
  return descriptor;
}

function descriptorForNode(node, checker, ts, deep = false) {
  return descriptorForType(checker.getTypeAtLocation(node), node, checker, ts, {
    deep,
  });
}

function membersOfTypeNode(node, checker, ts, deep = false) {
  const type = checker.getTypeAtLocation(node);
  const result = {};
  for (const property of checker.getPropertiesOfType(type)) {
    const declaration =
      property.valueDeclaration ?? property.declarations?.[0] ?? node;
    const descriptor = descriptorForType(
      checker.getTypeOfSymbolAtLocation(property, declaration),
      declaration,
      checker,
      ts,
      {
        deep,
      },
    );
    if (property.flags & ts.SymbolFlags.Optional) descriptor.optional = true;
    const description = docsFor(property, checker, ts);
    if (description) descriptor.description = description;
    result[property.name] = descriptor;
  }
  return sortObject(result);
}

function membersOfDeclaration(declaration, checker, ts, deep = false) {
  return membersOfTypeNode(declaration, checker, ts, deep);
}

// The JSON files config.ts reads, by the basename its readFileSync path ends
// in. Every parse must land in exactly one of these; config.ts reading any
// other file is a new surface and stops the extraction.
const CONFIG_TS_PARSE_TARGETS = {
  "config.json": "config",
  "settings.json": "harness",
};

// A path parameter of an exported config.ts function stands for a caller's
// override (tests, alternate homes). It never decides which file is read.
const CALLER_OVERRIDE = Symbol("caller override");

function unwrapExpression(expression, ts) {
  while (
    ts.isAsExpression(expression) ||
    ts.isNonNullExpression(expression) ||
    ts.isParenthesizedExpression(expression) ||
    ts.isSatisfiesExpression(expression)
  ) {
    expression = expression.expression;
  }
  return expression;
}

// Attribute each parsed object in config.ts to the file it was read from by
// following the parse argument back to readFileSync's path, then the path
// through constants, defaults, `??`/`||` fallbacks, and in-file call sites.
// config.ts resolves the harness directory (AGENT_CONFIG_DIR) as well as
// config.json, and earlier releases parsed harness/settings.json here. So
// "every JSON.parse here is config.json" is not assumed: a harness read is
// counted with the harness keys and reconciled by extract/rules.nix, and an
// unattributable parse fails rather than being guessed.
function discoverConfigKeys(sourceFile, checker, ts) {
  const location = (node) => {
    const { line } = sourceFile.getLineAndCharacterOfPosition(node.getStart());
    return `config.ts:${line + 1}`;
  };
  const symbolOf = (node) => symbolAt(node, checker, ts);
  const callSites = new Map();
  function indexCalls(node) {
    if (ts.isCallExpression(node)) {
      const symbol = symbolOf(node.expression);
      if (symbol) {
        if (!callSites.has(symbol)) callSites.set(symbol, []);
        callSites.get(symbol).push(node);
      }
    }
    ts.forEachChild(node, indexCalls);
  }
  indexCalls(sourceFile);

  const pathCache = new Map();
  function pathTargets(expression, seen = new Set()) {
    expression = unwrapExpression(expression, ts);
    if (ts.isStringLiteralLike(expression))
      return new Set([expression.text.split("/").pop()]);
    if (
      ts.isBinaryExpression(expression) &&
      [ts.SyntaxKind.QuestionQuestionToken, ts.SyntaxKind.BarBarToken].includes(
        expression.operatorToken.kind,
      )
    ) {
      return new Set([
        ...pathTargets(expression.left, seen),
        ...pathTargets(expression.right, seen),
      ]);
    }
    if (
      ts.isCallExpression(expression) &&
      ["join", "resolve"].includes(
        ts.isPropertyAccessExpression(expression.expression)
          ? expression.expression.name.text
          : expression.expression.getText(),
      ) &&
      expression.arguments.length > 0
    ) {
      return pathTargets(expression.arguments.at(-1), seen);
    }
    if (ts.isPropertyAccessExpression(expression)) {
      const root = pathTargets(expression.expression, seen);
      return root.size === 1 && root.has(CALLER_OVERRIDE) ? root : new Set();
    }
    if (!ts.isIdentifier(expression)) return new Set();
    const symbol = symbolOf(expression);
    if (!symbol || seen.has(symbol)) return new Set();
    if (pathCache.has(symbol)) return pathCache.get(symbol);
    const nextSeen = new Set([...seen, symbol]);
    const targets = new Set();
    for (const declaration of symbol.declarations ?? []) {
      if (ts.isVariableDeclaration(declaration) && declaration.initializer) {
        for (const target of pathTargets(declaration.initializer, nextSeen))
          targets.add(target);
      } else if (ts.isParameter(declaration)) {
        const owner = declaration.parent;
        if (declaration.initializer) {
          for (const target of pathTargets(declaration.initializer, nextSeen))
            targets.add(target);
        }
        if (!ts.isFunctionDeclaration(owner) || !owner.name) continue;
        if (ts.getCombinedModifierFlags(owner) & ts.ModifierFlags.Export)
          targets.add(CALLER_OVERRIDE);
        const index = owner.parameters.indexOf(declaration);
        for (const call of callSites.get(symbolOf(owner.name)) ?? []) {
          const argument = call.arguments[index];
          if (!argument) continue;
          for (const target of pathTargets(argument, nextSeen))
            targets.add(target);
        }
      }
    }
    if (seen.size === 0) pathCache.set(symbol, targets);
    return targets;
  }
  function surfaceOfPath(pathExpression, node) {
    const files = [...pathTargets(pathExpression)].filter(
      (target) => target !== CALLER_OVERRIDE,
    );
    const surface =
      files.length === 1 ? CONFIG_TS_PARSE_TARGETS[files[0]] : undefined;
    if (!surface) {
      fail(
        `cannot attribute the JSON read at ${location(node)} (${node.getText()}) to config.json or harness/settings.json; it resolves to ${JSON.stringify(files.sort())}`,
      );
    }
    return surface;
  }
  // JSON.parse's argument is the file text: readFileSync(path, ...) directly
  // or through a local bound to it.
  function readPath(expression, seen = new Set()) {
    expression = unwrapExpression(expression, ts);
    if (
      ts.isCallExpression(expression) &&
      expression.expression.getText() === "readFileSync" &&
      expression.arguments[0]
    ) {
      return expression.arguments[0];
    }
    if (!ts.isIdentifier(expression)) return undefined;
    const symbol = symbolOf(expression);
    if (!symbol || seen.has(symbol)) return undefined;
    for (const declaration of symbol.declarations ?? []) {
      if (ts.isVariableDeclaration(declaration) && declaration.initializer)
        return readPath(declaration.initializer, new Set([...seen, symbol]));
    }
    return undefined;
  }
  // The local a read is assigned to, or fails. A read that is a branch of a
  // conditional (`cond ? readJson(p) : readConfigObject(p)`) binds like a
  // direct read; one used as the condition is only tested, never bound.
  function boundSymbol(call) {
    let read = call;
    while (
      ts.isConditionalExpression(read.parent) &&
      read.parent.condition !== read
    )
      read = read.parent;
    const parent = read.parent;
    if (
      ts.isVariableDeclaration(parent) &&
      parent.initializer === read &&
      ts.isIdentifier(parent.name)
    )
      return symbolOf(parent.name);
    if (
      ts.isBinaryExpression(parent) &&
      parent.right === read &&
      parent.operatorToken.kind === ts.SyntaxKind.EqualsToken &&
      ts.isIdentifier(parent.left)
    )
      return symbolOf(parent.left);
    fail(
      `the JSON read at ${location(call)} is not bound to a local, so its keys cannot be counted`,
    );
  }

  // Kimchi's legacy PR-cost consent mirror is runtime state, not a setting:
  // `join(agentDir, "pr-cost-reporting", "state.json")`, directly or through
  // one local. Matched on the whole suffix, so any other `state.json` stays an
  // unattributable parse.
  function readsLegacyConsentState(pathExpression) {
    let path = unwrapExpression(pathExpression, ts);
    const declaration = ts.isIdentifier(path)
      ? symbolOf(path)?.valueDeclaration
      : undefined;
    if (declaration && ts.isVariableDeclaration(declaration))
      path = unwrapExpression(declaration.initializer ?? path, ts);
    if (!ts.isCallExpression(path) || path.expression.getText() !== "join")
      return false;
    const suffix = path.arguments.slice(-2);
    return (
      suffix.length === 2 &&
      suffix.every(
        (part, index) =>
          ts.isStringLiteralLike(part) &&
          part.text === ["pr-cost-reporting", "state.json"][index],
      )
    );
  }

  const parsedSymbols = new Map();
  const found = { config: new Set(), harness: new Set() };
  // Decides whether `property` (the parent of the reader call `read`) is a
  // direct optional read of one statically named key, made by the file's own
  // top-level reader function and passed to a call or used as a variable
  // declaration's initializer, so the whole config object never escapes.
  // Other shapes, plain assignment included, fall through to `boundSymbol`.
  // Caller: the read-call visitor below.
  function isInlineSingleRead(called, property, read) {
    if (!ts.isIdentifier(called) || called.text !== "readConfigObject")
      return false;
    const reader = symbolOf(called)?.valueDeclaration;
    const readerIsTopLevelFunction =
      reader &&
      ts.isFunctionDeclaration(reader) &&
      reader.parent === sourceFile;
    const isOptionalDotRead =
      ts.isPropertyAccessExpression(property) &&
      property.expression === read &&
      property.questionDotToken;
    const isCallArgument =
      isOptionalDotRead &&
      ts.isCallExpression(property.parent) &&
      property.parent.arguments.includes(property);
    const isLocalInitializer =
      isOptionalDotRead &&
      ts.isVariableDeclaration(property.parent) &&
      property.parent.initializer === property &&
      ts.isIdentifier(property.parent.name);
    return Boolean(
      readerIsTopLevelFunction && (isCallArgument || isLocalInitializer),
    );
  }
  function identify(node) {
    if (ts.isCallExpression(node)) {
      const called = node.expression;
      let pathExpression;
      if (
        ts.isPropertyAccessExpression(called) &&
        called.expression.getText() === "JSON" &&
        called.name.text === "parse"
      ) {
        pathExpression = readPath(node.arguments[0]);
        if (!pathExpression)
          fail(
            `cannot follow the JSON.parse argument at ${location(node)} back to a readFileSync path`,
          );
      } else if (
        ts.isIdentifier(called) &&
        (called.text === "readConfigObject" || called.text === "readJson")
      ) {
        pathExpression = node.arguments[0];
      }
      if (pathExpression && !readsLegacyConsentState(pathExpression)) {
        const surface = surfaceOfPath(pathExpression, node);
        const property = node.parent;
        if (isInlineSingleRead(called, property, node)) {
          found[surface].add(property.name.text);
        } else {
          parsedSymbols.set(boundSymbol(node), surface);
        }
      }
      if (ts.isIdentifier(called) && called.text === "updateConfigFile") {
        const surface = surfaceOfPath(node.arguments[0], node);
        const callback = node.arguments.find(
          (argument) =>
            ts.isArrowFunction(argument) || ts.isFunctionExpression(argument),
        );
        const parameter = callback?.parameters[0]?.name;
        if (parameter && ts.isIdentifier(parameter))
          parsedSymbols.set(symbolOf(parameter), surface);
      }
    }
    ts.forEachChild(node, identify);
  }
  identify(sourceFile);
  function visit(node) {
    // `delete raw.key` removes a key; it reads nothing.
    if (ts.isDeleteExpression(node)) return;
    let name;
    if (
      ts.isPropertyAccessExpression(node) &&
      ts.isIdentifier(node.expression)
    ) {
      name = node.name.text;
    } else if (
      ts.isElementAccessExpression(node) &&
      ts.isIdentifier(node.expression) &&
      ts.isStringLiteralLike(node.argumentExpression)
    ) {
      name = node.argumentExpression.text;
    }
    const surface = name && parsedSymbols.get(symbolOf(node.expression));
    if (surface) found[surface].add(name);
    ts.forEachChild(node, visit);
  }
  visit(sourceFile);
  return found;
}

function discoverProjectConfigKeys(configSource, annotations, checker, ts) {
  const loadConfig = declarationInScope(
    configSource,
    "loadConfig",
    ts.isFunctionDeclaration,
    checker,
    ts,
  );
  let merge;
  function locate(node) {
    if (
      ts.isVariableDeclaration(node) &&
      ts.isIdentifier(node.name) &&
      node.name.text === "extras" &&
      node.initializer &&
      ts.isObjectLiteralExpression(node.initializer)
    ) {
      merge = node.initializer;
    }
    ts.forEachChild(node, locate);
  }
  locate(loadConfig);
  if (!merge) fail("loadConfig no longer has an object-literal extras merge");

  const canonical = new Set();
  for (const property of merge.properties) {
    if (!ts.isPropertyAssignment(property))
      fail("loadConfig extras merge contains an unsupported member");
    const name = syntaxName(property.name, ts);
    let readsProject = false;
    function inspect(node) {
      if (
        ts.isPropertyAccessExpression(node) &&
        ts.isIdentifier(node.expression) &&
        node.expression.text === "projectExtras"
      ) {
        readsProject = true;
      }
      ts.forEachChild(node, inspect);
    }
    inspect(property.initializer);
    if (readsProject) canonical.add(name);
  }

  const result = new Set(canonical);
  for (const [name, annotation] of Object.entries(annotations)) {
    if (
      typeof annotation?.aliasFor === "string" &&
      canonical.has(annotation.aliasFor)
    )
      result.add(name);
  }
  return result;
}

// Resolve a guard expression to a key path, or undefined if unresolved.
// Callers resolve identifiers and omit computedKeyFallback to refuse computed
// keys, as helper following does to keep guards tied to a specific input.
function accessPath(expression, ts, identifierPath, computedKeyFallback) {
  expression = unwrapExpression(expression, ts);
  if (ts.isIdentifier(expression)) return identifierPath(expression);
  let key;
  if (ts.isPropertyAccessExpression(expression)) {
    key = expression.name.text;
  } else if (ts.isElementAccessExpression(expression)) {
    key = ts.isStringLiteralLike(expression.argumentExpression)
      ? expression.argumentExpression.text
      : computedKeyFallback;
  }
  if (key === undefined) return undefined;
  const parent = accessPath(
    expression.expression,
    ts,
    identifierPath,
    computedKeyFallback,
  );
  return parent && [...parent, key];
}

function runtimeValidationKinds(node, ts, initialAliases = {}) {
  const aliases = new Map(Object.entries(initialAliases));
  const identifierPath = (identifier) => aliases.get(identifier.text);
  const pathFor = (expression) =>
    accessPath(expression, ts, identifierPath, "*");
  function collectAliases(current) {
    if (
      ts.isVariableDeclaration(current) &&
      ts.isIdentifier(current.name) &&
      current.initializer
    ) {
      const path = pathFor(current.initializer);
      if (path) aliases.set(current.name.text, path);
    }
    if (
      ts.isCallExpression(current) &&
      ts.isPropertyAccessExpression(current.expression) &&
      current.expression.name.text === "every"
    ) {
      const path = pathFor(current.expression.expression);
      const callback = current.arguments[0];
      const parameter =
        callback &&
        (ts.isArrowFunction(callback) || ts.isFunctionExpression(callback)) &&
        callback.parameters[0]?.name;
      if (path && parameter && ts.isIdentifier(parameter))
        aliases.set(parameter.text, [...path, "[]"]);
    }
    ts.forEachChild(current, collectAliases);
  }
  collectAliases(node);

  const found = new Map();
  function record(path, kind) {
    const key = path.join(".");
    if (!found.has(key)) found.set(key, new Set());
    found.get(key).add(kind);
  }
  function visit(current) {
    if (ts.isBinaryExpression(current)) {
      for (const [typed, literal] of [
        [current.left, current.right],
        [current.right, current.left],
      ]) {
        if (
          ts.isTypeOfExpression(typed) &&
          ts.isStringLiteralLike(literal) &&
          ["boolean", "number", "object", "string"].includes(literal.text)
        ) {
          const path = pathFor(typed.expression);
          if (path) record(path, literal.text);
        }
      }
    }
    if (
      ts.isCallExpression(current) &&
      ts.isPropertyAccessExpression(current.expression) &&
      ts.isIdentifier(current.expression.expression) &&
      current.expression.expression.text === "Array" &&
      current.expression.name.text === "isArray" &&
      current.arguments.length === 1
    ) {
      const path = pathFor(current.arguments[0]);
      if (path) record(path, "array");
    }
    ts.forEachChild(current, visit);
  }
  visit(node);
  return found;
}

function validateRuntimeDescriptor(
  name,
  descriptor,
  validationKinds,
  path = [name],
) {
  const key = path.join(".");
  if (
    ["array", "boolean", "number", "object", "string"].includes(descriptor.type)
  ) {
    if (!validationKinds.get(key)?.has(descriptor.type)) {
      fail(
        `config.json validation shape changed: ${key} is no longer guarded as a ${descriptor.type}`,
      );
    }
  }
  if (descriptor.type === "array" && descriptor.items) {
    validateRuntimeDescriptor(name, descriptor.items, validationKinds, [
      ...path,
      "[]",
    ]);
  }
  for (const [property, child] of Object.entries(descriptor.properties ?? {})) {
    if (child.type !== "enum" && child.type !== "union")
      validateRuntimeDescriptor(name, child, validationKinds, [
        ...path,
        property,
      ]);
  }
}

// config.json keys that have no runtime effect, derived rather than annotated.
// A key is inert when its loaded KimchiConfig member is tagged @deprecated
// upstream AND nothing reads it: neither the loaded member anywhere, nor the
// raw readConfigExtras member outside config.ts (whose own parse, merge and
// obsolete-key warning read it by design). A release that starts consuming the
// key clears the flag, and the key becomes an ordinary option.
function inertConfigKeys(
  configSource,
  kimchiSources,
  readExtras,
  kimchiConfig,
  checker,
  ts,
) {
  const memberNamed = (container, name) =>
    container.members.find(
      (member) => member.name && syntaxName(member.name, ts) === name,
    );
  const deprecated = new Map();
  for (const member of kimchiConfig.members) {
    const tag = ts
      .getJSDocTags(member)
      .find((candidate) => candidate.tagName.text === "deprecated");
    if (!tag || !member.name) continue;
    const text = ts.getTextOfJSDocComment(tag.comment)?.trim() ?? "";
    deprecated.set(syntaxName(member.name, ts), text);
  }
  const loaded = new Map();
  const raw = new Map();
  for (const name of deprecated.keys()) {
    loaded.set(memberNamed(kimchiConfig, name), name);
    const rawMember = memberNamed(readExtras.type, name);
    if (rawMember) raw.set(rawMember, name);
  }
  const consumed = new Map();
  for (const sourceFile of kimchiSources) {
    function record(symbol, node) {
      for (const declaration of symbol?.declarations ?? []) {
        const name =
          loaded.get(declaration) ??
          (sourceFile !== configSource ? raw.get(declaration) : undefined);
        if (name && !consumed.has(name)) {
          const { line } = sourceFile.getLineAndCharacterOfPosition(
            node.getStart(),
          );
          consumed.set(name, `${sourceFile.fileName}:${line + 1}`);
        }
      }
    }
    function visit(node) {
      if (
        (ts.isPropertyAccessExpression(node) ||
          ts.isElementAccessExpression(node)) &&
        !isWriteOnly(node, ts)
      ) {
        record(
          checker.getSymbolAtLocation(
            ts.isPropertyAccessExpression(node)
              ? node.name
              : node.argumentExpression,
          ),
          node,
        );
      }
      if (ts.isBindingElement(node) && ts.isObjectBindingPattern(node.parent)) {
        const property = syntaxName(node.propertyName ?? node.name, ts);
        if (property !== undefined) {
          record(
            checker.getTypeAtLocation(node.parent).getProperty?.(property),
            node,
          );
        }
      }
      ts.forEachChild(node, visit);
    }
    visit(sourceFile);
  }
  return new Map([...deprecated].filter(([name]) => !consumed.has(name)));
}

// The reverse direction of a hand shape: every path the reader guards under
// `name` must resolve in `descriptor`, so a guarded member the release adds
// stops the extraction instead of passing as an undescribed option. A caller
// that knows the reader's name passes it; one that only holds the collected
// guards names the path alone.
function failOnGuardedPathMissing(name, descriptor, kinds, readerName) {
  const resolve = (node, segments) =>
    segments.reduce(
      (current, segment) =>
        current &&
        (current.properties?.[segment] ?? current.additionalProperties),
      node,
    );
  for (const path of kinds.keys()) {
    const [head, ...rest] = path.split(".");
    if (head === name && !resolve(descriptor, rest))
      fail(
        readerName
          ? `config.json hand shape changed: ${readerName} reads ${path}, which the ${name} shape lacks`
          : `config.json hand shape changed: ${path} is guarded but absent from the ${name} shape`,
      );
  }
}

// A config.json shape written by hand (the compiler has no declared type for
// it) must match its reader's runtime guards both ways: every scalar leaf is
// guarded as its type, and every guarded path under the key is in the shape.
// So a release that reads a new member, or re-types one, stops the extraction
// instead of meeting a closed submodule as an unknown option.
function validateHandShape(name, descriptor, reader, aliases, ts) {
  const kinds = runtimeValidationKinds(reader, ts, aliases);
  const functionName = reader.name?.text ?? "<anonymous>";
  function leaves(node, path) {
    if (["boolean", "number", "string"].includes(node.type)) {
      if (!kinds.get(path.join("."))?.has(node.type))
        fail(
          `config.json hand shape changed: ${functionName} no longer guards ${path.join(".")} as a ${node.type}`,
        );
    }
    for (const [child, value] of Object.entries(node.properties ?? {}))
      leaves(value, [...path, child]);
    if (node.additionalProperties)
      leaves(node.additionalProperties, [...path, "*"]);
  }
  leaves(descriptor, [name]);
  failOnGuardedPathMissing(name, descriptor, kinds, functionName);
}

function extractConfig(
  sourceFile,
  discovered,
  annotations,
  kimchiSources,
  checker,
  analysisChecker,
  ts,
) {
  // Every name below is resolved as config.ts itself sees it: Kimchi 1.1.37
  // also declares a loadConfig in extensions/permissions/config.ts.
  const configDeclaration = (name, predicate) =>
    declarationInScope(sourceFile, name, predicate, checker, ts);
  const readExtras = configDeclaration(
    "readConfigExtras",
    ts.isFunctionDeclaration,
  );
  if (!readExtras.type)
    fail("readConfigExtras no longer has an explicit return type");
  const extras = membersOfTypeNode(readExtras.type, checker, ts, true);
  const interfaceMembers = (name) => {
    const declaration = configDeclaration(name, ts.isInterfaceDeclaration);
    return membersOfDeclaration(declaration, checker, ts, true);
  };
  const keys = { ...extras };
  const aliases = Object.entries(annotations).filter(
    ([name, row]) =>
      discovered.has(name) &&
      typeof row?.aliasFor === "string" &&
      keys[row.aliasFor],
  );
  for (const [name, row] of aliases)
    keys[name] = structuredClone(keys[row.aliasFor]);
  // These objects are read behind presence/type guards rather than declared in
  // readConfigExtras, so absence is a valid state even though their nested
  // interfaces describe required fields once the object exists.
  keys.telemetry = {
    ...keys.telemetry,
    optional: true,
    type: "object",
    typeExpression: "TelemetryConfig",
    properties: interfaceMembers("TelemetryConfig"),
  };
  // readTelemetryConfig returns apiKey resolved from KIMCHI_API_KEY or the
  // top-level config key; it never reads telemetry.apiKey. Refuse that inert
  // input rather than generating an option that Kimchi silently ignores.
  delete keys.telemetry.properties.apiKey;
  for (const property of Object.values(keys.telemetry.properties)) {
    // readTelemetryConfig independently validates each input member and fills
    // any absent value from an environment value or runtime default.
    property.optional = true;
  }
  keys.surveys = {
    ...keys.surveys,
    optional: true,
    type: "object",
    typeExpression: "Record<string, SurveyConfig>",
    additionalProperties: {
      type: "object",
      typeExpression: "SurveyConfig",
      properties: interfaceMembers("SurveyConfig"),
    },
  };
  keys.gitTokens = {
    ...keys.gitTokens,
    optional: true,
    type: "object",
    typeExpression: "Record<string, string>",
    additionalProperties: descriptorForType(
      checker.getStringType(),
      sourceFile,
      checker,
      ts,
    ),
  };

  // The user-authored review shape, not the ReviewConfig that
  // parseReviewConfig returns: that output type carries the parser's own
  // ok/error union per lens and a derived `errors` list, neither of which a
  // user writes or a guard reads. parseReviewConfig's own guards pin `review`
  // and `review.lenses` as objects. The lens entry follows the source, not a
  // guard: parseCustomReviewLensConfigEntry validates it one call further
  // than followHelpers reaches, with assertOnlyFields(value, ["name",
  // "focus"]) and validateLensText's `typeof nameValue !== "string"` /
  // `typeof focusValue !== "string"`, `name` defaulting to the lens id when
  // absent (value.name === undefined ? id : value.name). validateRuntimeDescriptor
  // does not descend into additionalProperties, so those leaf types are
  // unverified here; following that second call is a resolver change.
  keys.review = {
    optional: true,
    type: "object",
    typeExpression:
      "{ lenses?: Record<string, { name?: string; focus: string }> }",
    properties: {
      lenses: {
        optional: true,
        type: "object",
        typeExpression: "Record<string, { name?: string; focus: string }>",
        additionalProperties: {
          type: "object",
          typeExpression: "{ name?: string; focus: string }",
          properties: {
            name: {
              ...descriptorForType(
                checker.getStringType(),
                sourceFile,
                checker,
                ts,
              ),
              optional: true,
            },
            focus: descriptorForType(
              checker.getStringType(),
              sourceFile,
              checker,
              ts,
            ),
          },
        },
      },
    },
  };

  keys.webFetch = {
    optional: true,
    type: "object",
    typeExpression: "{ allowPrivateNetworks?: boolean }",
    properties: {
      allowPrivateNetworks: {
        ...descriptorForType(checker.getBooleanType(), sourceFile, checker, ts),
        optional: true,
      },
    },
  };

  for (const [name, reader, aliases] of [
    ["gitTokens", "readGitToken", { parsed: [] }],
    ["surveys", "readSurveyConfig", { parsed: [] }],
    [
      "webFetch",
      "readWebFetchAllowPrivateNetworksSetting",
      { webFetch: ["webFetch"] },
    ],
  ]) {
    validateHandShape(
      name,
      keys[name],
      configDeclaration(reader, ts.isFunctionDeclaration),
      aliases,
      ts,
    );
  }
  const extrasValidation = runtimeValidationKinds(readExtras, ts, {
    parsed: [],
  });
  // readConfigExtras hands some keys to a validating helper, such as
  // parseOnboardingConfig(parsed.onboarding): the helper's guards on that
  // parameter are guards on the key.
  const parsedSymbols = new Set();
  (function bindings(node) {
    if (
      ts.isVariableDeclaration(node) &&
      ts.isIdentifier(node.name) &&
      node.name.text === "parsed"
    )
      parsedSymbols.add(symbolAt(node.name, checker, ts));
    ts.forEachChild(node, bindings);
  })(readExtras);
  if (parsedSymbols.size !== 1)
    fail(
      `readConfigExtras no longer binds exactly one parsed (found ${parsedSymbols.size})`,
    );
  // Match helper inputs to the parse's symbol, following only initialized
  // const aliases declared before use so their binding identifies the value.
  function parsedIdentifierPath(identifier) {
    const symbol = symbolAt(identifier, checker, ts);
    if (parsedSymbols.has(symbol)) return [];
    const declaration = symbol?.valueDeclaration;
    if (
      declaration &&
      ts.isVariableDeclaration(declaration) &&
      (declaration.parent.flags & ts.NodeFlags.Const) !== 0 &&
      declaration.initializer &&
      declaration.end < identifier.pos
    )
      return accessPath(declaration.initializer, ts, parsedIdentifierPath);
    return undefined;
  }
  (function followHelpers(node) {
    if (ts.isCallExpression(node)) {
      node.arguments.forEach((argument, index) => {
        const path = accessPath(argument, ts, parsedIdentifierPath);
        if (!path?.length) return;
        const helper = symbolAt(
          node.expression,
          checker,
          ts,
        )?.declarations?.find(ts.isFunctionDeclaration);
        const parameter = helper?.parameters[index]?.name;
        if (!helper?.body || !parameter || !ts.isIdentifier(parameter)) return;
        const kinds = runtimeValidationKinds(helper, ts, {
          [parameter.text]: path,
        });
        for (const [key, found] of kinds) {
          if (!extrasValidation.has(key)) extrasValidation.set(key, new Set());
          for (const kind of found) extrasValidation.get(key).add(kind);
        }
      });
    }
    ts.forEachChild(node, followHelpers);
  })(readExtras);
  // Validate the descriptor that ships: a hand-written shape (review)
  // replaces the derived one against the same helper guards.
  for (const name of Object.keys(extras)) {
    if (name === "migrationState") continue;
    validateRuntimeDescriptor(name, keys[name], extrasValidation);
  }
  // review's forward pin runs above through extrasValidation (its object
  // guards); this is its reverse pin, over the same collected paths, so a
  // member the reader starts guarding must be in the hand shape.
  failOnGuardedPathMissing("review", keys.review, extrasValidation);
  for (const [alias, row] of aliases) {
    const kind = keys[row.aliasFor].type;
    if (!extrasValidation.get(alias)?.has(kind)) {
      fail(
        `config.json validation shape changed: ${alias} is no longer guarded as a ${kind}`,
      );
    }
  }
  validateRuntimeDescriptor(
    "telemetry",
    keys.telemetry,
    runtimeValidationKinds(
      configDeclaration("readTelemetryConfig", ts.isFunctionDeclaration),
      ts,
      { parsed: [] },
    ),
  );
  if (discovered.has("harness")) {
    fail(
      "config.json exposes a top-level 'harness' key; this collides with the reserved harness settings namespace",
    );
  }
  const projectKeys = discoverProjectConfigKeys(
    sourceFile,
    annotations,
    checker,
    ts,
  );
  const inert = inertConfigKeys(
    sourceFile,
    kimchiSources,
    readExtras,
    configDeclaration("KimchiConfig", ts.isInterfaceDeclaration),
    analysisChecker,
    ts,
  );
  for (const name of discovered) {
    keys[name] = {
      ...(keys[name] ?? { type: null }),
      ...(inert.has(name) ? { deprecated: inert.get(name), inert: true } : {}),
      project: projectKeys.has(name),
    };
  }
  return {
    keys: sortObject(keys),
    projectTier: {
      gatedByProjectTrust: true,
      honoredKeys: [...projectKeys].sort(),
    },
  };
}

function extractDefaultProjectTrust(sourceFile, checker, ts) {
  let settingsManager;
  function findClass(node) {
    if (ts.isClassDeclaration(node) && node.name?.text === "SettingsManager") {
      settingsManager = node;
      return;
    }
    ts.forEachChild(node, findClass);
  }
  findClass(sourceFile);
  if (!settingsManager) fail("pi SettingsManager class was not found");
  const method = settingsManager.members.find(
    (member) =>
      ts.isMethodDeclaration(member) &&
      syntaxName(member.name, ts) === "getDefaultProjectTrust",
  );
  if (!method?.body)
    fail("pi getDefaultProjectTrust method was not found in the expected form");
  const returnStatement = method.body.statements.find(ts.isReturnStatement);
  const expression = returnStatement?.expression;
  if (!expression || !ts.isConditionalExpression(expression)) {
    fail("pi getDefaultProjectTrust no longer returns a conditional fallback");
  }
  const fallback = literalValue(expression.whenFalse, ts, checker);
  if (typeof fallback !== "string")
    fail("pi getDefaultProjectTrust fallback is no longer a string literal");
  return fallback;
}

// Which scope pi reads each Settings key from. SettingsManager deep-merges the
// project file over the global one into `this.settings`; a key read through
// that merge honors a project harness settings.json. A key read only through
// `this.globalSettings` or `getGlobalSettings()` (project trust, the HTTP
// proxy) ignores it. A key the extractor sees no read of stops the extraction
// rather than defaulting either way.
function piSettingsScopes(names, piSources, ignored, ts) {
  const merged = new Set();
  const global = new Set();
  const isThisMember = (node, member) =>
    ts.isPropertyAccessExpression(node) &&
    node.expression.kind === ts.SyntaxKind.ThisKeyword &&
    node.name.text === member;
  const callsMethod = (node, name) =>
    ts.isCallExpression(node) &&
    ts.isPropertyAccessExpression(node.expression) &&
    node.expression.name.text === name;
  for (const sourceFile of piSources) {
    function visit(node) {
      if (ts.isPropertyAccessExpression(node) && !isWriteOnly(node, ts)) {
        const object = unwrapExpression(node.expression, ts);
        const name = node.name.text;
        if (
          isThisMember(object, "settings") ||
          callsMethod(object, "getSettings")
        )
          merged.add(name);
        if (
          isThisMember(object, "globalSettings") ||
          callsMethod(object, "getGlobalSettings")
        )
          global.add(name);
      }
      ts.forEachChild(node, visit);
    }
    visit(sourceFile);
  }
  const unread = names.filter(
    (name) => !merged.has(name) && !global.has(name) && !ignored.has(name),
  );
  if (unread.length)
    fail(
      `pi reads Settings keys ${JSON.stringify(unread.sort())} in no way the extractor recognizes, so their scope is unknown`,
    );
  // Explicitly ignored metadata keeps its raw key and unknown scope. Reconcile
  // checks the annotation and omits the key before any option is delivered.
  return new Map(
    names.map((name) => [
      name,
      merged.has(name) ? true : global.has(name) ? false : null,
    ]),
  );
}

// Every key Kimchi passes to config/settings.ts's harness helpers
// (readConfigSetting and friends read and write ~/.config/kimchi/harness/
// settings.json by key). A key that is not a constant stops the extraction.
const SETTINGS_HELPERS = [
  "readConfigSetting",
  "readConfigSettingAsync",
  "writeConfigSetting",
  "writeConfigSettingAsync",
];

function jsonKinds(descriptor) {
  if (descriptor.type === "enum")
    return [...new Set(descriptor.enum.map((value) => typeof value))];
  return ["array", "boolean", "number", "object", "string"].includes(
    descriptor.type,
  )
    ? [descriptor.type]
    : [];
}

function settingsHelperKeys(settingsSource, kimchiSources, context) {
  const { checker, ts } = context;
  const helpers = new Set(
    SETTINGS_HELPERS.flatMap((name) => {
      const declarations = settingsSource.statements.filter(
        (statement) =>
          ts.isFunctionDeclaration(statement) && statement.name?.text === name,
      );
      if (!declarations.length)
        fail(`${settingsSource.fileName} no longer declares ${name}`);
      return declarations;
    }),
  );
  const keys = new Map();
  for (const sourceFile of kimchiSources) {
    if (sourceFile === settingsSource) continue;
    function visit(node) {
      if (ts.isCallExpression(node)) {
        const symbol = symbolAt(node.expression, checker, ts);
        if (
          symbol?.declarations?.some((declaration) => helpers.has(declaration))
        ) {
          const key =
            node.arguments[0] && stringConstant(node.arguments[0], context);
          if (key === undefined) {
            const { line } = sourceFile.getLineAndCharacterOfPosition(
              node.getStart(),
            );
            fail(
              `${sourceFile.fileName}:${line + 1} passes a non-constant key to ${symbol.name}: ${node.getText()}`,
            );
          }
          const location = sourceFile.getLineAndCharacterOfPosition(
            node.getStart(),
          );
          const where = `${sourceFile.fileName}:${location.line + 1}`;
          const reads = symbol.declarations.some(
            (declaration) =>
              helpers.has(declaration) &&
              declaration.name?.text.startsWith("readConfigSetting"),
          );
          const guard = reads && node.arguments[1];
          const signatures = guard
            ? checker.getTypeAtLocation(guard).getCallSignatures()
            : [];
          const predicate =
            signatures.length === 1 &&
            checker.getTypePredicateOfSignature(signatures[0]);
          const accepted =
            predicate?.type &&
            !(predicate.type.flags & (ts.TypeFlags.Any | ts.TypeFlags.Unknown))
              ? predicate.type
              : undefined;
          const previous = keys.get(key);
          if (
            accepted &&
            previous?.type &&
            (!checker.isTypeAssignableTo(accepted, previous.type) ||
              !checker.isTypeAssignableTo(previous.type, accepted))
          )
            fail(
              `harness setting ${key} has incompatible read guards: ${previous.where} accepts ${previous.descriptor.typeExpression}; ${where} accepts ${descriptorForType(accepted, guard, checker, ts).typeExpression}`,
            );
          keys.set(key, {
            descriptor:
              previous?.descriptor ??
              (accepted &&
                descriptorForType(accepted, guard, checker, ts, {
                  deep: true,
                })),
            type: previous?.type ?? accepted,
            unresolvedAt:
              previous?.unresolvedAt ??
              (reads && !accepted ? where : undefined),
            where: previous?.type ? previous.where : where,
          });
        }
      }
      ts.forEachChild(node, visit);
    }
    visit(sourceFile);
  }
  return keys;
}

// main writes these harness key descriptors to the settings sidecar. Derive
// them from pi and Kimchi declarations and settings accesses. A Kimchi key
// whose type cannot be inferred has type null. Only pi keys read from merged
// settings accept project overrides. Ignored, unread pi keys retain null scope.
function extractHarness(
  declarations,
  settingsManagerSource,
  settingsDeclarationSource,
  piSources,
  settingsHelperSource,
  kimchiSources,
  analysisContext,
  configTsHarnessReads,
  harnessAnnotations,
  checker,
  ts,
) {
  // Follow Settings through settings-manager's imports/re-exports and its
  // inherited TypeBox schema, using the same checker renderer for all keys.
  const settings = declarationInScope(
    settingsDeclarationSource,
    "Settings",
    ts.isInterfaceDeclaration,
    checker,
    ts,
  );
  const baseKeys = membersOfDeclaration(settings, checker, ts, true);
  const defaultProjectTrust = extractDefaultProjectTrust(
    settingsManagerSource,
    checker,
    ts,
  );
  if (!baseKeys.defaultProjectTrust?.enum?.includes(defaultProjectTrust))
    fail("pi default project trust is outside DefaultProjectTrust");
  baseKeys.defaultProjectTrust.default = defaultProjectTrust;
  const ferment = requireDeclaration(
    declarations,
    "FermentV2Settings",
    ts.isInterfaceDeclaration,
  );
  const resourceSettings = requireDeclaration(
    declarations,
    "ResourceSettings",
    ts.isInterfaceDeclaration,
  );
  const terminalWarnings = requireDeclaration(
    declarations,
    "TerminalWarningSettings",
    ts.isInterfaceDeclaration,
  );
  const statusLine = requireDeclaration(
    declarations,
    "StatusLineConfig",
    ts.isTypeAliasDeclaration,
  );
  const resourceMembers = membersOfDeclaration(
    resourceSettings,
    checker,
    ts,
    true,
  );
  const terminalMembers = membersOfDeclaration(
    terminalWarnings,
    checker,
    ts,
    true,
  );
  const additions = {
    fermentV2: {
      type: "object",
      typeExpression: "FermentV2Settings",
      properties: membersOfDeclaration(ferment, checker, ts, true),
    },
    lastTerminalWarnings: terminalMembers.lastTerminalWarnings,
    resources: resourceMembers.resources,
    statusLine: descriptorForNode(statusLine.type, checker, ts, true),
  };
  // Kimchi's harness settings readers accept an absent top-level key and
  // either return undefined or apply a fallback; none is required in the file.
  for (const descriptor of Object.values(additions)) descriptor.optional = true;
  // Ferment fills in missing properties when it reads the persisted object.
  for (const property of Object.values(additions.fermentV2.properties))
    property.optional = true;
  additions.statusLine.properties.pinned.optional = true;
  additions.statusLine.properties.command = descriptorForType(
    checker.getStringType(),
    statusLine,
    checker,
    ts,
  );
  additions.statusLine.properties.command.optional = true;
  const overlap = Object.keys(additions).filter((name) => baseKeys[name]);
  if (overlap.length)
    fail(
      `Kimchi harness additions now overlap pi Settings: ${JSON.stringify(overlap.sort())}`,
    );
  const keys = {};
  const ignored = new Set(
    Object.entries(harnessAnnotations)
      .filter(([, row]) => row.ignored)
      .map(([name]) => name),
  );
  const piProject = piSettingsScopes(
    Object.keys(baseKeys),
    piSources,
    ignored,
    ts,
  );
  for (const [name, descriptor] of Object.entries(baseKeys))
    keys[name] = { source: "pi", ...descriptor, project: piProject.get(name) };
  for (const [name, descriptor] of Object.entries(baseKeys)) {
    if (descriptor.type === "named")
      fail(`pi harness setting ${name} has an unresolved named type`);
  }
  if (!baseKeys.modelThinkingLevels.additionalProperties)
    fail("pi modelThinkingLevels value type was not resolved");
  // Kimchi reads its additions itself, from the user harness file only
  // (~/.config/kimchi/harness). Only pi's SettingsManager merges project settings.
  for (const [name, descriptor] of Object.entries(additions))
    keys[name] = { source: "kimchi", ...descriptor, project: false };
  // A key Kimchi reads or writes (in config.ts or through config/settings.ts)
  // that is neither a pi Setting nor a typed addition is a fact with no
  // derivable type; extract/rules.nix decides whether it needs a human. Like
  // the additions, Kimchi reads it from the user file only, and absent is
  // allowed.
  const helperKeys = settingsHelperKeys(
    settingsHelperSource,
    kimchiSources,
    analysisContext,
  );
  for (const [name, read] of helperKeys) {
    if (keys[name]) {
      if (read.unresolvedAt)
        console.warn(
          `kimchi-extract: ${read.unresolvedAt} has an unresolved read guard for known harness setting ${name}`,
        );
      const retained = jsonKinds(keys[name]);
      const accepted = read.descriptor && jsonKinds(read.descriptor);
      if (
        accepted?.length &&
        retained.length &&
        accepted.every((kind) => !retained.includes(kind))
      )
        fail(
          `harness setting ${name} has incompatible retained ${keys[name].typeExpression} and read guard ${read.descriptor.typeExpression} at ${read.where}`,
        );
      continue;
    }
    keys[name] = {
      source: "kimchi",
      optional: true,
      project: false,
      ...(read.descriptor && !read.unresolvedAt
        ? read.descriptor
        : { type: null }),
    };
  }
  for (const name of configTsHarnessReads) {
    if (keys[name]) continue;
    keys[name] = {
      source: "kimchi",
      optional: true,
      project: false,
      type: null,
    };
  }
  return {
    keys: sortObject(keys),
  };
}

function stringConstant(expression, context, seen = new Set()) {
  const { checker, declarations, ts } = context;
  if (ts.isStringLiteralLike(expression)) return expression.text;
  if (ts.isTemplateExpression(expression)) {
    let value = expression.head.text;
    for (const span of expression.templateSpans) {
      const part = stringConstant(span.expression, context, seen);
      if (part === undefined) return undefined;
      value += part + span.literal.text;
    }
    return value;
  }
  if (
    ts.isCallExpression(expression) &&
    ts.isPropertyAccessExpression(expression.expression) &&
    expression.expression.name.text === "toUpperCase" &&
    expression.arguments.length === 0
  ) {
    return stringConstant(
      expression.expression.expression,
      context,
      seen,
    )?.toUpperCase();
  }
  if (!ts.isIdentifier(expression)) return undefined;
  const fromDeclaration = (declaration) =>
    stringConstant(declaration.initializer, context, seen);
  const symbol = symbolAt(expression, checker, ts);
  if (symbol) {
    if (seen.has(symbol)) return undefined;
    seen.add(symbol);
    for (const declaration of symbol.declarations ?? []) {
      if (ts.isVariableDeclaration(declaration) && declaration.initializer) {
        const value = fromDeclaration(declaration);
        if (value !== undefined) return value;
      }
    }
    // A parameter or a computed local is not a constant.
    const constantShaped = (symbol.declarations ?? []).every(
      (declaration) =>
        ts.isBindingElement(declaration) ||
        (ts.isVariableDeclaration(declaration) && !declaration.initializer),
    );
    if (!constantShaped) return undefined;
  }
  // No usable initializer: an import that resolves to pi's .d.ts rather than
  // its .js, or a destructured re-import in a bundled chunk. Fall back to the
  // constants of that name everywhere, but only when they all agree.
  const values = new Set(
    (declarations.get(expression.text) ?? [])
      .filter(
        (declaration) =>
          ts.isVariableDeclaration(declaration) && declaration.initializer,
      )
      .map(fromDeclaration)
      .filter((value) => value !== undefined),
  );
  if (values.size > 1)
    fail(
      `constant ${expression.text} in ${expression.getSourceFile().fileName} is ambiguous: same-named constants evaluate to ${JSON.stringify([...values].sort())}`,
    );
  return [...values][0];
}

function isWriteOnly(node, ts) {
  const parent = node.parent;
  if (ts.isDeleteExpression(parent)) return true;
  if (
    ts.isBinaryExpression(parent) &&
    parent.left === node &&
    parent.operatorToken.kind === ts.SyntaxKind.EqualsToken
  )
    return true;
  return false;
}

// The program source files `sourceFile` imports: static imports and re-exports
// that execute (never `import type`), plus `import("…")` when `dynamic`.
function importedSourceFiles(sourceFile, program, ts, { dynamic, types }) {
  const specifiers = [];
  function visit(node) {
    if (
      (ts.isImportDeclaration(node) || ts.isExportDeclaration(node)) &&
      node.moduleSpecifier &&
      ts.isStringLiteralLike(node.moduleSpecifier) &&
      (types ||
        !(ts.isImportDeclaration(node)
          ? node.importClause?.isTypeOnly
          : node.isTypeOnly))
    ) {
      specifiers.push(node.moduleSpecifier.text);
    }
    if (
      dynamic &&
      ts.isCallExpression(node) &&
      node.expression.kind === ts.SyntaxKind.ImportKeyword &&
      node.arguments[0] &&
      ts.isStringLiteralLike(node.arguments[0])
    ) {
      specifiers.push(node.arguments[0].text);
    }
    ts.forEachChild(node, visit);
  }
  visit(sourceFile);
  return specifiers
    .map(
      (specifier) =>
        ts.resolveModuleName(
          specifier,
          sourceFile.fileName,
          program.getCompilerOptions(),
          ts.sys,
        ).resolvedModule?.resolvedFileName,
    )
    .map((fileName) => fileName && program.getSourceFile(fileName))
    .filter(Boolean);
}

// Every program source file reachable from `roots` through imports.
function moduleClosure(roots, program, ts, options) {
  const reached = new Set(roots);
  const queue = [...roots];
  while (queue.length) {
    for (const imported of importedSourceFiles(
      queue.pop(),
      program,
      ts,
      options,
    )) {
      if (!reached.has(imported)) {
        reached.add(imported);
        queue.push(imported);
      }
    }
  }
  return reached;
}

function virtualPackages(source, ts) {
  const object = requireDeclaration(
    declarationIndex([source], ts),
    "VIRTUAL_MODULES",
    (node) =>
      ts.isVariableDeclaration(node) &&
      node.initializer &&
      ts.isObjectLiteralExpression(node.initializer),
  ).initializer;
  return [
    ...new Set(
      object.properties.map((property) => {
        const key = property.name && syntaxName(property.name, ts);
        if (!ts.isPropertyAssignment(property) || !key)
          fail("pi VIRTUAL_MODULES has a non-literal module key");
        return key
          .split("/")
          .slice(0, key.startsWith("@") ? 2 : 1)
          .join("/");
      }),
    ),
  ].sort();
}

async function main() {
  const args = parseArguments(process.argv.slice(2));
  const tsModule = await import(pathToFileURL(resolve(args.typescript)).href);
  const ts = tsModule.default ?? tsModule;
  const annotations = JSON.parse(
    await readFile(resolve(args.annotations), "utf8"),
  );
  const kimchiRoot = resolve(args["kimchi-source"]);
  const piRoot = resolve(args["pi-package"]);
  const piTypePackages = {
    "@earendil-works/pi-agent-core": resolve(args["pi-agent-core-package"]),
    "@earendil-works/pi-ai": resolve(args["pi-ai-package"]),
    "@earendil-works/pi-tui": resolve(args["pi-tui-package"]),
    typebox: resolve(args["typebox-package"]),
  };
  const declarationPaths = Object.fromEntries(
    await Promise.all(
      Object.entries(piTypePackages).map(async ([name, root]) => {
        const metadata = JSON.parse(
          await readFile(join(root, "package.json"), "utf8"),
        );
        return [name, [join(root, metadata.types)]];
      }),
    ),
  );
  const kimchiPaths = await filesUnder(join(kimchiRoot, "src"), {
    excludedDirectories: new Set(["__mocks__", "node_modules"]),
    file: (path) => path.endsWith(".ts") && !path.endsWith(".test.ts"),
  });
  const piPaths = await filesUnder(join(piRoot, "dist"), {
    excludedDirectories: new Set(),
    file: (path) =>
      (path.endsWith(".js") || path.endsWith(".d.ts")) &&
      !path.endsWith(".test.js"),
  });
  const compilerOptions = {
    allowJs: true,
    allowSyntheticDefaultImports: true,
    baseUrl: "/",
    checkJs: false,
    module: ts.ModuleKind.NodeNext,
    moduleResolution: ts.ModuleResolutionKind.NodeNext,
    noEmit: true,
    paths: declarationPaths,
    skipLibCheck: true,
    target: ts.ScriptTarget.ESNext,
  };
  const rootNames = [...kimchiPaths, ...piPaths];
  const program = ts.createProgram({ rootNames, options: compilerOptions });
  const checker = program.getTypeChecker();
  // A second checker over the same parsed files, for analyses that type-check
  // arbitrary Kimchi code. The checker numbers types as it first meets them and
  // prints unions in that order, so running those queries through `checker`
  // would reorder the extracted enums. The syntax trees are shared, so nodes
  // and bound symbols compare across the two.
  const analysisHost = ts.createCompilerHost(compilerOptions);
  const parse = analysisHost.getSourceFile;
  analysisHost.getSourceFile = (fileName, ...rest) =>
    program.getSourceFile(fileName) ??
    parse.call(analysisHost, fileName, ...rest);
  const analysisProgram = ts.createProgram({
    host: analysisHost,
    options: compilerOptions,
    rootNames,
  });
  for (const fileName of rootNames) {
    if (
      analysisProgram.getSourceFile(fileName) !==
      program.getSourceFile(fileName)
    )
      fail(`the analysis program re-parsed ${fileName}`);
  }
  const analysisChecker = analysisProgram.getTypeChecker();
  const sourceFiles = program
    .getSourceFiles()
    .filter(
      (sourceFile) =>
        kimchiPaths.includes(sourceFile.fileName) ||
        piPaths.includes(sourceFile.fileName),
    );
  const liveKimchi = moduleClosure(
    [
      program.getSourceFile(join(kimchiRoot, "src/entry.ts")) ??
        fail("program did not load src/entry.ts"),
    ],
    program,
    ts,
    { dynamic: true, types: true },
  );
  const declarations = declarationIndex(
    sourceFiles.filter(
      (sourceFile) =>
        liveKimchi.has(sourceFile) || piPaths.includes(sourceFile.fileName),
    ),
    ts,
  );
  const byPath = new Map(
    sourceFiles.map((sourceFile) => [resolve(sourceFile.fileName), sourceFile]),
  );
  const requireSource = (path) =>
    byPath.get(resolve(path)) ?? fail(`program did not load ${path}`);
  const piPackage = JSON.parse(
    await readFile(join(piRoot, "package.json"), "utf8"),
  );
  const kimchiPackage = JSON.parse(
    await readFile(join(kimchiRoot, "package.json"), "utf8"),
  );
  const piVersion = piPackage.version;
  // The declaration packages must be the versions the shipped binary bundles:
  // what Kimchi's pnpm-lock.yaml (converted to JSON) resolves pi's own
  // dependencies to, not the floor of pi's caret ranges.
  const lock = JSON.parse(await readFile(resolve(args["kimchi-lock"]), "utf8"));
  const bareVersion = (reference) => reference?.split("(")[0];
  const piReference =
    lock.importers?.["."]?.dependencies?.["@earendil-works/pi-coding-agent"]
      ?.version;
  if (bareVersion(piReference) !== piVersion)
    fail(
      `Kimchi's pnpm-lock.yaml resolves pi to ${JSON.stringify(bareVersion(piReference))}, but the supplied pi source is ${JSON.stringify(piVersion)}`,
    );
  const piSnapshot =
    lock.snapshots?.[`@earendil-works/pi-coding-agent@${piReference}`] ??
    fail(`Kimchi's pnpm-lock.yaml has no snapshot for pi ${piReference}`);
  for (const [name, root] of Object.entries(piTypePackages)) {
    const dependencyPackage = JSON.parse(
      await readFile(join(root, "package.json"), "utf8"),
    );
    const locked = bareVersion(piSnapshot.dependencies?.[name]);
    if (!locked || dependencyPackage.version !== locked) {
      fail(
        `Kimchi's pnpm-lock.yaml resolves pi's ${name} to ${JSON.stringify(locked)}, but the supplied declaration package is ${JSON.stringify(dependencyPackage.version)}`,
      );
    }
  }
  const expectedKimchiSourceUrl = new URL(
    `https://github.com/getkimchi/kimchi/archive/refs/tags/v${args["kimchi-version"]}.tar.gz`,
  );
  let kimchiSourceUrl;
  try {
    kimchiSourceUrl = new URL(args["kimchi-source-url"]);
  } catch {
    fail("--kimchi-source-url is not a valid URL");
  }
  if (kimchiSourceUrl.href !== expectedKimchiSourceUrl.href) {
    fail(
      `Kimchi source URL ${JSON.stringify(kimchiSourceUrl.href)} does not match --kimchi-version ${JSON.stringify(args["kimchi-version"])}`,
    );
  }
  if (
    kimchiPackage.dependencies?.["@earendil-works/pi-coding-agent"] !==
    piVersion
  ) {
    fail(
      `Kimchi pins pi ${JSON.stringify(kimchiPackage.dependencies?.["@earendil-works/pi-coding-agent"])}, but the supplied pi source is ${JSON.stringify(piVersion)}`,
    );
  }

  const configSource = requireSource(join(kimchiRoot, "src/config.ts"));
  const configTsReads = discoverConfigKeys(configSource, checker, ts);
  const context = { checker, declarations, ts };
  const result = {
    config: extractConfig(
      configSource,
      configTsReads.config,
      annotations.config,
      sourceFiles.filter((sourceFile) =>
        kimchiPaths.includes(sourceFile.fileName),
      ),
      checker,
      analysisChecker,
      ts,
    ),
    harness: extractHarness(
      declarations,
      requireSource(join(piRoot, "dist/core/settings-manager.js")),
      requireSource(join(piRoot, "dist/core/settings-manager.d.ts")),
      sourceFiles.filter(
        (sourceFile) =>
          piPaths.includes(sourceFile.fileName) &&
          sourceFile.fileName.endsWith(".js"),
      ),
      requireSource(join(kimchiRoot, "src/config/settings.ts")),
      sourceFiles.filter((sourceFile) =>
        kimchiPaths.includes(sourceFile.fileName),
      ),
      { ...context, checker: analysisChecker },
      configTsReads.harness,
      annotations.harness ?? {},
      checker,
      ts,
    ),
    virtualPackages: virtualPackages(
      requireSource(join(piRoot, "dist/core/extensions/virtual-modules.js")),
      ts,
    ),
  };
  // The pinned release reads 22 config keys.
  if (Object.keys(result.config.keys).length < 11)
    fail("config surface fell below 11 keys");
  // The pinned release reads 60 harness keys.
  if (Object.keys(result.harness.keys).length < 30)
    fail("harness surface fell below 30 keys");
  const encoded = `${JSON.stringify(result, null, 2)}\n`;
  if (args.out === "-") process.stdout.write(encoded);
  else await writeFile(args.out, encoded);
}

main().catch((error) => {
  console.error(error instanceof Error ? error.message : error);
  process.exitCode = 1;
});
