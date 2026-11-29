import { readFileSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";

// Routes the KAS bundle's session roots through `additional-roots.mjs`, in
// place. Input: the bundle and the TypeScript library. `lib/kas.nix` runs it
// at build time when `chat.additionalDirectories` is configured. It finds the
// sites by AST, never by minified name, and refuses the build when a
// release has moved one: where a session's workspace paths are derived, where
// the MCP configuration reader takes a session's roots, where a workflow step
// is created or loaded and its ACP request built, and where metadata is saved
// and restored on demand.
const [path, typescript] = process.argv.slice(2);
const ts = createRequire(import.meta.url)(typescript);
const source = readFileSync(path, "utf8");
const file = ts.createSourceFile(
  path,
  source,
  ts.ScriptTarget.Latest,
  true,
  ts.ScriptKind.JS,
);
if (file.parseDiagnostics.length)
  throw new Error("session-roots: invalid bundle JavaScript");
const nodes = [];
const collect = (node) => (nodes.push(node), ts.forEachChild(node, collect));
collect(file);

function only(predicate, what) {
  const found = nodes.filter(predicate);
  if (found.length !== 1)
    throw new Error(
      `session-roots: expected one ${what}, found ${found.length}`,
    );
  return found[0];
}
const text = (node) => node.getText(file);
// Identify the naming wrapper from the two registrations of the stable vendor
// name, then require the same wrapper around the host's arrow functions.
const isRegistration = (n) =>
  ts.isCallExpression(n) &&
  ts.isIdentifier(n.expression) &&
  n.arguments.length === 2 &&
  ts.isStringLiteral(n.arguments[1]);
const resolverRegistrations = nodes.filter(
  (n) =>
    isRegistration(n) &&
    ts.isIdentifier(n.arguments[0]) &&
    n.arguments[1].text === "resolveWorkspacePaths",
);
const wrappers = new Set(resolverRegistrations.map((n) => n.expression.text));
if (wrappers.size !== 1)
  throw new Error("session-roots: expected one registration helper");
const edits = [];
const insert = (at, code) => edits.push({ start: at, end: at, code });
// Kiro registers each host function as `name: helper(async (...) => {...}, "name")`.
const hostFunction = (name) =>
  only(
    (n) =>
      ts.isPropertyAssignment(n) &&
      text(n.name) === name &&
      isRegistration(n.initializer) &&
      wrappers.has(n.initializer.expression.text) &&
      n.initializer.arguments[1].text === name,
    `${name} host function`,
  ).initializer.arguments[0];

// Two functions register as resolveWorkspacePaths; only one returns the
// request cwd followed by host roots.
const registered = new Set(
  resolverRegistrations.map((n) => text(n.arguments[0])),
);
const returnsRoots = (n) => {
  const last = n.body?.statements.at(-1);
  const roots = ts.isReturnStatement(last) ? last.expression : undefined;
  return (
    roots &&
    ts.isArrayLiteralExpression(roots) &&
    roots.elements.length === 2 &&
    ts.isSpreadElement(roots.elements[1]) &&
    text(roots.elements[0]).endsWith(".cwd")
  );
};
const resolver = only(
  (n) =>
    ts.isFunctionDeclaration(n) &&
    registered.has(n.name?.text) &&
    returnsRoots(n),
  "workspace path function",
);
const roots = resolver.body.statements.at(-1).expression;
const [request] = resolver.parameters.map(text);
edits.push({
  start: roots.getStart(file),
  end: roots.end,
  code: ` __nixRoots.withConfiguredRoots(${request},${text(roots)})`,
});

const mcp = only(
  (n) =>
    ts.isMethodDeclaration(n) &&
    text(n.name) === "setWorkspacePaths" &&
    n.parameters.length === 3,
  "MCP setWorkspacePaths",
);
const [paths] = mcp.parameters.map(text);
insert(mcp.body.getStart(file) + 1, `${paths}=__nixRoots.mcpRoots(${paths});`);

// A step's saved roots go through its owner. `create` reads its run from the
// one parameter and `load` its cwd and options from the second and fifth; each
// must be an arrow function (so `this` is the host's) that reads the fields the
// helper replaces, or the release moved the shape and the build refuses.
const readsFields = (fn, param, names) => {
  const read = new Set();
  const visit = (n) => {
    if (ts.isPropertyAccessExpression(n) && text(n.expression) === param)
      read.add(text(n.name));
    if (
      ts.isVariableDeclaration(n) &&
      ts.isObjectBindingPattern(n.name) &&
      n.initializer &&
      text(n.initializer).replace(/\?\?\{\}$/, "") === param
    )
      for (const element of n.name.elements)
        read.add(text(element.propertyName ?? element.name));
    ts.forEachChild(n, visit);
  };
  visit(fn.body);
  return names.every((name) => read.has(name));
};
const stepFunction = (name, count, ...reads) => {
  const fn = hostFunction(name);
  const params = fn.parameters;
  if (
    !ts.isArrowFunction(fn) ||
    !ts.isBlock(fn.body) ||
    params.length !== count ||
    !params.every((p) => ts.isIdentifier(p.name)) ||
    !reads.every(([at, names]) => readsFields(fn, text(params[at]), names))
  )
    throw new Error(`session-roots: unexpected shape of ${name}`);
  return { body: fn.body, params: params.map(text) };
};
const stepPatch = (body, cwd, options, guard = "") =>
  insert(
    body.getStart(file) + 1,
    `${guard}${options}=__nixRoots.stepOptions(${cwd},${options},this.host);`,
  );
const create = stepFunction("createWorkflowStepSession", 1, [
  0,
  ["additionalDirectories", "ownerSessionId", "workspacePath"],
]);
stepPatch(create.body, `${create.params[0]}.workspacePath`, create.params[0]);
const load = stepFunction("loadStepSession", 5, [
  4,
  ["additionalDirectories", "ownerSessionId"],
]);
// A resident step does not load a new workspace. Its owner may already be cold.
stepPatch(
  load.body,
  load.params[1],
  load.params[4],
  `if(!this.host.getSession(${load.params[0]}))`,
);

// The server translates both step factory requests into ordinary ACP requests.
// Mark those exact objects; client metadata is not a workflow-role signal.
for (const [label, role] of [
  ["buildCreateServerSessionRequest", "role"],
  ["buildLoadServerSessionRequest", "withoutRecord?.role"],
]) {
  const registration = only(
    (n) =>
      isRegistration(n) &&
      wrappers.has(n.expression.text) &&
      n.arguments[1].text === label,
    label,
  );
  const builder = only(
    (n) =>
      ts.isFunctionDeclaration(n) &&
      ts.isSourceFile(n.parent) &&
      n.name?.text === registration.arguments[0].text,
    `${label} declaration`,
  );
  const result = builder.body.statements.at(-1).expression;
  const params = result.properties?.find(
    (p) => p.name?.text === "params",
  )?.initializer;
  if (!params || !ts.isObjectLiteralExpression(params))
    throw new Error(`session-roots: missing ${label} params`);
  insert(
    params.getStart(file),
    `__nixRoots.serverParams(${text(builder.parameters[0].name)}.${role},`,
  );
  insert(params.end, ")");
}
// Only the explicit-cwd arm consists entirely of client roots. The parent
// arm keeps the provenance of the supplied array.
const forkPaths = only(
  (n) =>
    ts.isConditionalExpression(n) &&
    ts.isArrayLiteralExpression(n.whenTrue) &&
    n.whenTrue.elements[0]?.name?.text === "cwd" &&
    n.whenFalse.left?.name?.text === "parentWorkspacePaths" &&
    ts.findAncestor(
      n,
      (parent) =>
        ts.isMethodDeclaration(parent) &&
        parent.name.getText() === "forkSession",
    ),
  "explicit fork workspace paths",
).whenTrue;
insert(forkPaths.getStart(file), "__nixRoots.markForkClientRoots(");
insert(forkPaths.end, ")");
// Keep provenance beside the vendor record, not in a process-local cache. Both
// supported bundles preserve extension keys inside the record's _meta object.
const metadata = only(
  (n) =>
    ts.isObjectLiteralExpression(n) &&
    n.properties.some(
      (p) => ts.isSpreadAssignment(p) && p.expression.name?.text === "metadata",
    ) &&
    ["schemaVersion", "dataModelVersion", "lastModifiedAt"].every((key) =>
      n.properties.some((p) => p.name?.getText() === key),
    ),
  "session metadata write",
);
insert(metadata.getStart(file), "__nixRoots.tagSavedRecord(");
insert(metadata.end, ")");
// An on-demand load starts from the roots saved with the session.
const onDemand = only(
  (n) =>
    ts.isMethodDeclaration(n) &&
    text(n.name) === "loadSessionOnDemand" &&
    n.parameters.length === 2,
  "loadSessionOnDemand",
);
const saved = text(onDemand.parameters[1]);
const loadTry = only(
  (n) => ts.isTryStatement(n) && n.parent === onDemand.body && n.catchClause,
  "on-demand load failure boundary",
);
insert(
  loadTry.tryBlock.getStart(file) + 1,
  `${saved}=__nixRoots.savedRoots(${saved},await this.host.loadPersistedSessionMessagingRecord(${text(onDemand.parameters[0])},${saved}));`,
);

let patched = source;
for (const { start, end, code } of edits.toSorted(
  (a, b) => b.start - a.start || b.end - a.end,
))
  patched = patched.slice(0, start) + code + patched.slice(end);
writeFileSync(path, patched);
