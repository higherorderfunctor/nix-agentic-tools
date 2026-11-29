import { createHash } from "node:crypto";
import { parseBundle } from "./bundle.mjs";

// Extracts the three workflow prompts the Kiro engine ships as string literals
// (the orchestration steering and the `wf-workflow-creator` and `wf-planner`
// agent bodies). The bundle is parsed, never run.
// Usage: `node prompts.mjs <acp-server.js> <typescript> [--digest]`.
// Prints nested JSON facts with kind, start, end and text; with `--digest`,
// `text` is replaced by `sha256` of its UTF-8 bytes. `start`/`end` are the
// UTF-8 byte span of the whole literal including its quotes (end exclusive),
// the convention the `lib/packaging.nix` wrapper and
// `checks/prompt-extract.mjs` rely on. A prompt that is missing, duplicated or
// not one static string fails the run naming its fact key.

function fail(factKey, reason) {
  throw new Error(`kiro-extract: ${factKey}: ${reason}`);
}

try {
  const { file, ts } = parseBundle("acp-server.js");

  // The checker tells apart bindings that share a spelling: a minified name is
  // reused by unrelated scopes, so only symbol identity may join a use to its
  // writes.
  const host = ts.createCompilerHost({});
  host.getSourceFile = (name) => (name === file.fileName ? file : undefined);
  const checker = ts
    .createProgram(
      [file.fileName],
      { allowJs: true, noLib: true, noResolve: true, types: [] },
      host,
    )
    .getTypeChecker();

  const heading = "# Workflow Orchestration\n";
  const headingLiterals = [];
  const parsers = [];
  // Every identifier occurrence, keyed by checker symbol. Writes are found
  // from these through TypeScript's own write classification plus
  // `isAssignmentTarget` below for the cases it misses.
  const occurrences = new Map();
  // isWriteAccess misses rest targets and shorthand defaults, so an identifier
  // is also a write when it is part of an assignment target: walk up through
  // the destructuring node kinds and answer true when the chain ends as the
  // left of an `=` (a nested default included) or the head of a for-in/of. A
  // spread or assignment in value position ends elsewhere, so it is a read or
  // an ordinary write.
  const isTargetContainer = (parent, at) =>
    ts.isArrayLiteralExpression(parent) ||
    ts.isObjectLiteralExpression(parent) ||
    ts.isParenthesizedExpression(parent) ||
    ts.isSpreadElement(parent) ||
    ts.isSpreadAssignment(parent) ||
    (ts.isPropertyAssignment(parent) && parent.initializer === at) ||
    (ts.isShorthandPropertyAssignment(parent) && parent.name === at);
  const isAssignmentTarget = (node) => {
    for (let at = node; at.parent; at = at.parent) {
      const { parent } = at;
      if (
        (ts.isBinaryExpression(parent) &&
          parent.operatorToken.kind === ts.SyntaxKind.EqualsToken &&
          parent.left === at) ||
        ((ts.isForInStatement(parent) || ts.isForOfStatement(parent)) &&
          parent.initializer === at)
      )
        return true;
      if (!isTargetContainer(parent, at)) return false;
    }
    return false;
  };
  const symbolOf = (identifier) =>
    ts.isShorthandPropertyAssignment(identifier.parent) &&
    identifier.parent.name === identifier
      ? checker.getShorthandAssignmentValueSymbol(identifier.parent)
      : checker.getSymbolAtLocation(identifier);

  (function visit(node) {
    // A write inside `with` has no checker symbol, and a direct eval can write
    // any binding in scope, so neither could be seen.
    if (ts.isWithStatement(node)) fail("bundle", "the bundle uses with");
    if (ts.isCallExpression(node)) {
      // The bundler preserves the registration parser's original function name.
      const [fn, name] = node.arguments;
      if (
        fn &&
        ts.isIdentifier(fn) &&
        name &&
        ts.isStringLiteral(name) &&
        name.text === "parseBundledAgents"
      )
        parsers.push(fn);
      const callee = ts.skipParentheses(node.expression);
      if (ts.isIdentifier(callee) && callee.text === "eval")
        fail("bundle", "the bundle calls eval");
    }
    if (
      (ts.isStringLiteralLike(node) || ts.isTemplateHead(node)) &&
      node.text.startsWith(heading)
    )
      headingLiterals.push(node);
    const symbol = ts.isIdentifier(node) && symbolOf(node);
    if (symbol) {
      if (!occurrences.has(symbol)) occurrences.set(symbol, []);
      occurrences.get(symbol).push(node);
    }
    ts.forEachChild(node, visit);
  })(file);

  // The value a binding holds when it is static, else undefined. Static means
  // every declaration is a plain `var`/`let`/`const` of that name (not a
  // parameter, catch clause, function or loop head) and the
  // whole file writes it exactly once, as a declaration initializer or a plain
  // `name = value` assignment that is not part of a destructuring target.
  function soleWrittenValue(symbol) {
    const plain = (declaration) =>
      ts.isVariableDeclaration(declaration) &&
      ts.isVariableDeclarationList(declaration.parent) &&
      !ts.isForInStatement(declaration.parent.parent) &&
      !ts.isForOfStatement(declaration.parent.parent);
    if (!symbol?.declarations?.length || !symbol.declarations.every(plain))
      return undefined;
    const isInitializer = (id) =>
      ts.isVariableDeclaration(id.parent) &&
      id.parent.name === id &&
      id.parent.initializer;
    const writes = (occurrences.get(symbol) ?? []).filter(
      (id) =>
        ts.isWriteAccess(id) || isAssignmentTarget(id) || isInitializer(id),
    );
    if (writes.length !== 1) return undefined;
    const [id] = writes;
    const { parent } = id;
    if (isInitializer(id)) return parent.initializer;
    return ts.isBinaryExpression(parent) &&
      parent.left === id &&
      parent.operatorToken.kind === ts.SyntaxKind.EqualsToken &&
      !isAssignmentTarget(parent)
      ? parent.right
      : undefined;
  }

  // The literal an expression is, directly or through static bindings. An
  // alias cycle is unresolved.
  function staticLiteral(expression, seen = new Set()) {
    if (ts.isStringLiteralLike(expression)) return expression;
    if (!ts.isIdentifier(expression)) return undefined;
    const symbol = checker.getSymbolAtLocation(expression);
    const value = seen.has(symbol) ? undefined : soleWrittenValue(symbol);
    return value && staticLiteral(value, seen.add(symbol));
  }

  // Byte offsets, because consumers patch UTF-8 and TypeScript counts UTF-16.
  const utf8Offset = (position) =>
    Buffer.byteLength(file.text.slice(0, position));
  const digestOnly = process.argv[4] === "--digest";
  // Describe a patchable literal for the raw output or the digest-only drift gate.
  const fact = (literal) => ({
    end: utf8Offset(literal.end),
    kind: ts.isStringLiteral(literal)
      ? "StringLiteral"
      : "NoSubstitutionTemplateLiteral",
    ...(digestOnly
      ? { sha256: createHash("sha256").update(literal.text).digest("hex") }
      : {}),
    start: utf8Offset(literal.getStart(file)),
    ...(digestOnly ? {} : { text: literal.text }),
  });

  // Both table.map(([id]) => id) and the release's filtered registrations
  // pass only the first cell to their callback body, never the row or table.
  function readsIds(call, method) {
    if (
      !ts.isCallExpression(call) ||
      !ts.isPropertyAccessExpression(call.expression) ||
      call.expression.name.text !== method ||
      call.arguments.length !== 1
    )
      return false;
    const [fn] = call.arguments;
    if (!ts.isArrowFunction(fn) || fn.parameters.length !== 1) return false;
    const [param] = fn.parameters;
    if (
      param.dotDotDotToken ||
      param.initializer ||
      !ts.isArrayBindingPattern(param.name) ||
      param.name.elements.length !== 1
    )
      return false;
    const [item] = param.name.elements;
    return (
      ts.isBindingElement(item) &&
      !item.initializer &&
      !item.dotDotDotToken &&
      ts.isIdentifier(item.name) &&
      (method === "filter" ||
        (ts.isIdentifier(fn.body) && symbolOf(item.name) === symbolOf(fn.body)))
    );
  }
  const registrations = (
    parsers.length === 1 ? (occurrences.get(symbolOf(parsers[0])) ?? []) : []
  ).flatMap((fn) => {
    const call = fn.parent;
    if (
      fn === parsers[0] ||
      (ts.isFunctionDeclaration(call) && call.name === fn)
    )
      return [];
    if (!ts.isCallExpression(call) || call.expression !== fn)
      return fail("registration", "unsupported parser use");
    const [arg] = call.arguments;
    if (call.arguments.length === 1) {
      if (ts.isIdentifier(arg)) return [{ id: arg, filtered: false }];
      // The release also registers filtered rows from a non-workflow table.
      if (
        arg &&
        readsIds(arg, "filter") &&
        ts.isIdentifier(arg.expression.expression)
      )
        return [{ id: arg.expression.expression, filtered: true }];
    }
    return fail("registration", "unsupported parser argument");
  });
  const registrationReads = new Set(registrations.map(({ id }) => id));
  const registrationRows = registrations.flatMap(({ id, filtered }) => {
    const symbol = symbolOf(id),
      table = soleWrittenValue(symbol);
    if (
      !table ||
      !ts.isArrayLiteralExpression(table) ||
      !table.elements.every(
        (row) =>
          ts.isArrayLiteralExpression(row) &&
          row.elements.length === 2 &&
          // A spread or a hole changes the runtime cell count.
          row.elements.every(
            (cell) =>
              !ts.isSpreadElement(cell) && !ts.isOmittedExpression(cell),
          ),
      )
    )
      fail("registration", "expected one static table of pairs");
    if (
      !occurrences
        .get(symbol)
        .every(
          (id) =>
            registrationReads.has(id) ||
            (ts.isVariableDeclaration(id.parent) && id.parent.name === id) ||
            (id.parent === table.parent && id.parent.left === id) ||
            (id.parent.expression === id && readsIds(id.parent.parent, "map")),
        )
    )
      fail("registration", "unsupported table use");
    return table.elements.map((row) => {
      const id = staticLiteral(row.elements[0]);
      if (!id) fail("registration", "unresolved agent id");
      return { id: id.text, body: row.elements[1], filtered };
    });
  });

  // Resolve the sole registration for an agent id to its static body or name the missing fact.
  function agentFact(agentId, factKey) {
    const rows = registrationRows.filter(({ id }) => id === agentId);
    if (rows.some(({ filtered }) => filtered))
      fail(factKey, "workflow row in filtered registration");
    if (rows.length !== 1)
      fail(factKey, `${rows.length} registration rows for ${agentId}`);
    const body = staticLiteral(rows[0].body);
    if (!body) fail(factKey, `${agentId} body is not one static string`);
    return { ...fact(body), ...(digestOnly ? {} : { agentId }) };
  }

  // The engine receives the literal as the text of a Kiro steering entry.
  // Do not accept a partial expression there or another use of the binding.
  function isSteeringText(binding) {
    const reads = occurrences
      .get(symbolOf(binding))
      .filter(
        (id) =>
          id !== binding &&
          !(ts.isVariableDeclaration(id.parent) && id.parent.name === id),
      );
    if (reads.length !== 1) return false;
    const [id] = reads,
      prop = id.parent,
      entry = prop.parent;
    return (
      ts.isPropertyAssignment(prop) &&
      prop.initializer === id &&
      prop.name.text === "text" &&
      ts.isObjectLiteralExpression(entry) &&
      entry.properties.length === 2 &&
      entry.properties.some(
        (p) =>
          ts.isPropertyAssignment(p) &&
          p.name.text === "kind" &&
          ts.isStringLiteral(p.initializer) &&
          p.initializer.text === "kiro",
      )
    );
  }

  const orchestrationKey = "workflow.orchestration";
  if (headingLiterals.length !== 1)
    fail(orchestrationKey, `${headingLiterals.length} headed literals`);
  const [headed] = headingLiterals;
  const assignment = headed.parent;
  const binding = ts.isVariableDeclaration(assignment)
    ? assignment.name
    : ts.isBinaryExpression(assignment) &&
        ts.isExpressionStatement(assignment.parent)
      ? assignment.left
      : undefined;
  if (
    !binding ||
    !ts.isIdentifier(binding) ||
    soleWrittenValue(symbolOf(binding)) !== headed ||
    !isSteeringText(binding)
  )
    fail(orchestrationKey, "the headed literal is not one static string");

  process.stdout.write(
    JSON.stringify({
      agents: {
        workflow: {
          creator: agentFact("wf-workflow-creator", "agents.workflow.creator"),
          planner: agentFact("wf-planner", "agents.workflow.planner"),
        },
      },
      workflow: { orchestration: fact(headed) },
    }),
  );
} catch (error) {
  process.stderr.write(`${error.message}\n`);
  process.exit(1);
}
