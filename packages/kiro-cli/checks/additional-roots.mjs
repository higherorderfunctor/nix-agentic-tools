// Proves the session-roots patch on the pinned bundle. It patches a copy, then
// runs the real vendor functions the patch touches (workspace paths, the MCP
// roots entry and reader, the default permission rules), cut out by AST and run
// beside stubs. No session starts; vendor text is parsed, never printed.
// Usage: `node additional-roots.mjs <acp-server.js> <typescript> [<src>]`.
import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import fs from "node:fs";
import { createRequire } from "node:module";
import os from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import vm from "node:vm";

const [pinned, typescript, src = path.join(import.meta.dirname, "../src")] =
  process.argv.slice(2);
const ts = createRequire(import.meta.url)(typescript);
const tmp = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "roots-")));
const at = (...parts) => path.join(tmp, ...parts);
const write = (file, value) => {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(
    file,
    typeof value === "string" ? value : JSON.stringify(value),
  );
};
const read = (file) => fs.readFileSync(file, "utf8");
const stockSource = read(pinned);
// Keep the rejected source line out of errors and build logs.
const checkSyntax = (file) => {
  const { status } = spawnSync(process.execPath, ["--check", file], {
    stdio: "ignore",
  });
  if (status !== 0) throw new Error(`node --check exited ${status}`);
};
const invalid = at("invalid.js");
write(invalid, "const secretSyntaxMarker = ;");
const syntaxProbe = spawnSync(
  process.execPath,
  [
    "--input-type=module",
    "-e",
    `import {spawnSync} from "node:child_process"; (${checkSyntax})(process.argv[1]);`,
    invalid,
  ],
  { encoding: "utf8" },
);
assert.equal(
  syntaxProbe.status,
  1,
  "invalid JavaScript must stop the outer check",
);
assert.match(syntaxProbe.stderr, /Error: node --check exited 1/);
assert.ok(
  !syntaxProbe.stderr.includes("secretSyntaxMarker"),
  "syntax failure leaked the rejected source to stderr",
);
// The bundle `source` after the patcher ran over a copy of it, and its text.
const patchBundle = (source, name) => {
  const file = at(name, "acp-server.js");
  write(file, source);
  execFileSync(process.execPath, [
    path.join(src, "patch-session-roots.mjs"),
    file,
    typescript,
  ]);
  checkSyntax(file);
  return read(file);
};
const patchedSource = patchBundle(stockSource, "patched");
const roots = await import(
  pathToFileURL(path.join(src, "additional-roots.mjs"))
);

// The one node of `source` that `pick` accepts, as text.
const trees = new Map();
const matches = (source, pick) => {
  if (!trees.has(source))
    trees.set(
      source,
      ts.createSourceFile(
        "x.js",
        source,
        ts.ScriptTarget.Latest,
        true,
        ts.ScriptKind.JS,
      ),
    );
  const found = [];
  (function walk(node) {
    if (pick(node)) found.push(node);
    ts.forEachChild(node, walk);
  })(trees.get(source));
  return found;
};
const one = (rows, label) => {
  assert.equal(rows.length, 1, label);
  return rows[0];
};
const find = (source, pick) =>
  one(matches(source, pick), "one vendor anchor").getText();
const method = (source, name, arity) =>
  find(
    source,
    (n) =>
      ts.isMethodDeclaration(n) &&
      n.name.getText() === name &&
      n.parameters.length === arity,
  );
const registered = (source, label, select = () => true) => {
  const names = new Set(
    matches(
      source,
      (n) =>
        ts.isCallExpression(n) &&
        n.arguments[1]?.text === label &&
        ts.isIdentifier(n.arguments[0]),
    ).map((n) => n.arguments[0].text),
  );
  return one(
    matches(
      source,
      (n) =>
        ts.isFunctionDeclaration(n) &&
        ts.isSourceFile(n.parent) &&
        names.has(n.name?.text) &&
        select(n),
    ),
    label,
  );
};
const bindingOf = (name) =>
  one(
    matches(
      stockSource,
      (n) =>
        (ts.isVariableDeclaration(n) &&
          n.name.getText() === name &&
          n.initializer) ||
        (ts.isBinaryExpression(n) &&
          n.operatorToken.kind === ts.SyntaxKind.EqualsToken &&
          n.left.getText() === name),
    ),
    `definition of ${name}`,
  );
const initializer = (n) => n.initializer ?? n.right;
// Bind each slice in isolation. Only unresolved references need doubles; the
// operation at the reference, not the release's spelling, selects the double.
const runVendorSlice = (code, bindings = {}) => {
  const file = ts.createSourceFile(
    "slice.js",
    code,
    ts.ScriptTarget.Latest,
    true,
    ts.ScriptKind.JS,
  );
  const opts = { allowJs: true, noLib: true, noResolve: true };
  const program = ts.createProgram(["slice.js"], opts, {
    ...ts.createCompilerHost(opts),
    getSourceFile: (name) => (name === "slice.js" ? file : undefined),
  });
  const checker = program.getTypeChecker();
  const env = { __nixRoots: roots, ...bindings };
  const visit = (n) => {
    if (
      ts.isIdentifier(n) &&
      !(n.text in env) &&
      !(n.text in globalThis) &&
      !checker.getSymbolAtLocation(n)
    ) {
      const p = n.parent;
      if (ts.isPropertyAccessExpression(p) && p.expression === n) {
        if (["isAbsolute", "join"].includes(p.name.text)) env[n.text] = path;
        if (p.name.text === "warn") env[n.text] = { warn() {} };
      } else if (
        ts.isPropertyAssignment(p) &&
        p.initializer === n &&
        ["schemaVersion", "dataModelVersion"].includes(p.name.text)
      )
        env[n.text] = 1;
      else if (ts.isNewExpression(p) && p.expression === n) env[n.text] = Error;
      else if (ts.isCallExpression(p)) {
        if (p.expression === n)
          env[n.text] =
            p.arguments[0] && ts.isArrowFunction(p.arguments[0])
              ? (f) => f
              : () => [];
        else if (p.expression.name?.text === "join")
          env[n.text] = initializer(bindingOf(n.text)).text;
      }
    }
    ts.forEachChild(n, visit);
  };
  visit(file);
  return vm.runInNewContext(code, env);
};
const contains = (node, predicate) =>
  predicate(node) ||
  ts.forEachChild(node, (child) => contains(child, predicate));
const derive = (source) => {
  const resolver = registered(
    source,
    "resolveWorkspacePaths",
    (n) =>
      n.parameters.length === 2 &&
      contains(
        n.body,
        (child) =>
          ts.isPropertyAccessExpression(child) &&
          child.name.text === "additionalDirectories",
      ),
  );
  return runVendorSlice(
    [
      ...["validateDirectoryList", "validateAdditionalDirectories"].map(
        (label) => registered(stockSource, label).getText(),
      ),
      resolver.getText(),
      resolver.name.text,
    ].join(";"),
  );
};
// The patched array itself carries its provenance; compare copies by value.
const patchedRaw = derive(patchedSource);
const [stock, patched] = [derive(stockSource), patchedRaw].map(
  (call) =>
    (...args) => [...call(...args)],
);

process.env.KIRO_HOME = at("home");
const [repo, globalRoot, repoRoot, hostRoot] = [
  "repo",
  "global-root",
  "repo-root",
  "host-root",
].map((n) => {
  fs.mkdirSync(at(n));
  return at(n);
});
fs.symlinkSync(repoRoot, at("link"));
const listed = (file, entries) =>
  write(file, { "chat.additionalDirectories": entries });
const request = (...hostRoots) => ({
  cwd: repo,
  additionalDirectories: hostRoots,
});
const repoSettings = at("repo/.kiro/settings/cli.json");
listed(at("home/settings/cli.json"), [globalRoot, "../global-extra"]);
listed(repoSettings, ["../repo-root", "../link", "../missing"]);

// Fresh: the client's roots, then global, then repository entries, one spelling per directory.
assert.deepEqual(patched(request(hostRoot, hostRoot), false), [
  repo,
  hostRoot,
  hostRoot,
  globalRoot,
  at("home/global-extra"),
  repoRoot,
  at("missing"),
]);
assert.deepEqual(
  stock(request(hostRoot), false),
  [repo, hostRoot],
  "unmanaged stock adds nothing",
);
assert.deepEqual(
  patched(request(repoRoot), false).slice(0, 2),
  [repo, repoRoot],
  "the client's spelling wins",
);
// Resident joins keep the first derivation; a cold load reads current settings.
const resident = request(hostRoot);
const first = patched(resident, false);
listed(repoSettings, []);
assert.deepEqual(patched(resident, false), first);
assert.equal(patched(request(hostRoot), false).length, 4);
// Denied: the client's roots keep Kiro's own check; configured entries must be nonempty strings in an array.
assert.throws(() => patched(request("relative"), false), /absolute/);
for (const bad of ["not-an-array", [""]]) {
  listed(repoSettings, bad);
  assert.throws(() => patched(request(), false), /chat\.additionalDirectories/);
}

// MCP: the entry offers the reader the cwd and the client's roots; the reader reads each distinct config it is given and skips a root whose config is the global file.
listed(repoSettings, [repoRoot]);
for (const [root, name] of [
  [repoRoot, "configured"],
  [hostRoot, "host"],
  [repo, "cwd"],
])
  write(path.join(root, ".kiro/settings/mcp.json"), {
    mcpServers: { [name]: {} },
  });
const userConfigBase = at("home");
const userConfig = path.join(userConfigBase, "settings", "mcp.json");
const aliasRoot = at("user-config-alias");
const aliasConfig = path.join(aliasRoot, ".kiro", "settings", "mcp.json");
write(userConfig, { mcpServers: { global: {} } });
fs.mkdirSync(path.dirname(aliasConfig), { recursive: true });
fs.symlinkSync(userConfig, aliasConfig);
const readerSource = method(stockSource, "readWorkspaceFiles", 3);
const userConfigPathSource = method(stockSource, "userConfigPath", 0);
// The reader's file-identity helper (`fileKey`), the entry normalizer
// (`rawServerEntries`) and everything they call are cut from the vendor bundle
// too. Bound: the bundle's own `fs` and `path` imports, `process`, and the
// module-level case-folding cache that `isCaseInsensitive` reads on macOS.
// Double: `readParsedConfig` below reads plain JSON only (no empty-file or
// parse-error handling, and it ignores the unreadable-file set the vendor
// fills), so read and parse failures are not exercised here.
const isCaseInsensitiveSource = registered(stockSource, "isCaseInsensitive");
const cacheName = one(
  matches(
    isCaseInsensitiveSource.getText(),
    (n) =>
      ts.isCallExpression(n) &&
      ts.isPropertyAccessExpression(n.expression) &&
      n.expression.name.text === "get",
  ),
  "case-folding cache read",
).expression.expression.text;
const workspaceReaderDependencies = [
  `const ${cacheName}=${initializer(bindingOf(cacheName)).getText()}`,
  ...["canonicalPathKey", "toForwardSlashes", "rawServerEntries"].map((label) =>
    registered(stockSource, label).getText(),
  ),
  isCaseInsensitiveSource.getText(),
  registered(
    stockSource,
    "resolveSymlinks",
    (n) => n.parameters.length === 1,
  ).getText(),
  registered(
    stockSource,
    "fileKey",
    (n) => n.parameters.length === 1,
  ).getText(),
];
const nodeModules = { fs, path };
const vendorImports = Object.fromEntries(
  matches(
    stockSource,
    (n) => ts.isImportDeclaration(n) && n.moduleSpecifier.text in nodeModules,
  ).flatMap((n) => {
    const mod = nodeModules[n.moduleSpecifier.text];
    const clause = n.importClause?.namedBindings;
    if (clause && ts.isNamespaceImport(clause))
      return [[clause.name.text, mod]];
    return (clause?.elements ?? []).map((e) => [
      e.name.text,
      mod[(e.propertyName ?? e.name).text],
    ]);
  }),
);
const opened = [];
const vendor = runVendorSlice(
  `${workspaceReaderDependencies.join(";")};({${method(patchedSource, "setWorkspacePaths", 3)},${readerSource},${userConfigPathSource}})`,
  { ...vendorImports, process },
);
const self = {
  userConfigBase,
  userConfigPath: vendor.userConfigPath,
  items: { openSession: (_id, paths) => opened.push(paths) },
  configWatcher: { addWorkspacePaths() {} },
  readAndMergeFileConfigs: () => false,
  readParsedConfig: (file) =>
    fs.existsSync(file) ? JSON.parse(read(file)) : {},
  workspaceTrusted: true,
};
vendor.setWorkspacePaths.call(self, [repo, hostRoot, repoRoot], "s", {});
assert.deepEqual(opened, [[repo, hostRoot]]);
const servers = [
  ...vendor.readWorkspaceFiles.call(
    self,
    [repo, hostRoot, repoRoot],
    new Set(),
    [],
  ),
];
assert.deepEqual(
  servers.flatMap(([, entry]) => Object.keys(entry.servers)),
  ["cwd", "host", "configured"],
  "the vendor reader reads the distinct workspace configs it is given",
);
assert.equal(
  vendor.userConfigPath.call(self),
  userConfig,
  "the vendor global MCP config path formula drifted; the alias assertion below would target the wrong file",
);
assert.equal(
  vendor.readWorkspaceFiles
    .call(self, [aliasRoot], new Set(), [])
    .has(aliasRoot),
  false,
  "the workspace reader must not load the global MCP config through a symlink",
);
// A configured root stays withheld after its setting is removed: the derived
// array carries the answer, so a settings edit cannot turn it into a client root.
const effective = patchedRaw(request(hostRoot), false);
listed(repoSettings, []);
opened.length = 0;
vendor.setWorkspacePaths.call(self, effective, "s", {});
assert.ok(effective.includes(repoRoot));
assert.deepEqual(opened, [[repo, hostRoot]]);
// A copy has no provenance and settings no longer list the root, yet the root
// this module once derived as configured is still withheld.
opened.length = 0;
vendor.setWorkspacePaths.call(self, [...effective], "s", {});
assert.deepEqual(opened, [[repo, hostRoot]]);

// Workflow steps: both host functions run beside stubs that capture the request
// they would hand to the session factory. The owner must hold the cwd, extra
// roots the owner lacks are dropped. A named but unloaded owner refuses.
const stepHost = (ownerPaths, resident) => {
  const requests = [];
  const bindings = [];
  const record = async (request) => requests.push(request);
  return {
    bindings,
    requests,
    self: {
      bindStepToRun(runId, session) {
        bindings.push([runId, session]);
      },
      host: {
        messageStore: { async loadSession() {} },
        createServerSession: record,
        getSession: (id) =>
          id === "o"
            ? { workspacePaths: ownerPaths }
            : id === "s"
              ? resident
              : undefined,
        loadServerSession: record,
        adoptDelegatedMcp() {},
      },
      restampLegacyStepSessionRoot() {},
      runAuthorities: { launchingAuthority() {} },
      stepSessionSettings() {},
    },
  };
};
const stepFunctions = (source) =>
  runVendorSlice(
    `(function(){return {${["createWorkflowStepSession", "loadStepSession"]
      .map((name) =>
        find(
          source,
          (n) => ts.isPropertyAssignment(n) && n.name.getText() === name,
        ),
      )
      .join(",")}}})`,
  );
const startStep = async (stepFunctions, call, ownerPaths, saved) => {
  const { bindings, requests, self } = stepHost(ownerPaths, saved.resident);
  const functions = stepFunctions.call(self);
  const meta = { workflowId: "w", workflowName: "n", nodeId: "i" };
  const agent = { definition: { id: "g" } };
  await (call === "create"
    ? functions.createWorkflowStepSession({
        agent,
        meta,
        workspacePath: saved.cwd,
        additionalDirectories: saved.extras,
        ownerSessionId: saved.owner,
      })
    : functions.loadStepSession("s", saved.cwd, { workflowId: "w" }, agent, {
        additionalDirectories: saved.extras,
        ownerSessionId: saved.owner,
      }));
  return { bindings, requests };
};
const requestPaths = ({ requests }) =>
  requests.map(({ workspacePath, additionalDirectories }) => ({
    workspacePath,
    ...(additionalDirectories && { additionalDirectories }),
  }));
const outside = at("outside");
const held = [repo, hostRoot];
const stepCases = [
  [
    "owner holds both a client and a configured extra",
    [...held, repoRoot],
    { cwd: repo, extras: [hostRoot, repoRoot, outside], owner: "o" },
    [{ workspacePath: repo, additionalDirectories: [hostRoot, repoRoot] }],
  ],
  [
    "no extras left",
    held,
    { cwd: repo, extras: [outside], owner: "o" },
    [{ workspacePath: repo }],
  ],
  [
    "owner lacks the cwd",
    held,
    { cwd: outside, extras: [], owner: "o" },
    /not held/,
  ],
  [
    "owner named but not loaded",
    undefined,
    { cwd: repo, extras: [], owner: "o" },
    /not loaded/,
  ],
  [
    "owner named but unknown",
    held,
    { cwd: repo, extras: [hostRoot], owner: "x" },
    /not loaded/,
  ],
  [
    "ownerless step preserves cwd but not extras",
    held,
    { cwd: repo, extras: [hostRoot] },
    [{ workspacePath: repo }],
  ],
];
for (const [call, builderName] of [
  ["create", "buildCreateServerSessionRequest"],
  ["load", "buildLoadServerSessionRequest"],
]) {
  const builder = registered(patchedSource, builderName);
  const factory = runVendorSlice(`${builder.getText()};${builder.name.text}`);
  const patchedSteps = stepFunctions(patchedSource);
  for (const [name, ownerPaths, saved, expected] of stepCases) {
    const outcome = startStep(patchedSteps, call, ownerPaths, saved);
    if (expected instanceof RegExp)
      await assert.rejects(outcome, expected, `${call}: ${name}`);
    else {
      const captured = await outcome;
      assert.deepEqual(requestPaths(captured), expected, `${call}: ${name}`);
      if (expected[0].additionalDirectories) {
        const { params } = factory(captured.requests[0]);
        const stepPaths = patchedRaw(params, false);
        assert.deepEqual(
          [...stepPaths],
          [repo, hostRoot, repoRoot],
          `${call}: actual step role prevents configured roots being re-added`,
        );
        opened.length = 0;
        vendor.setWorkspacePaths.call(self, stepPaths, "s", {});
        assert.deepEqual(
          opened,
          [[repo, hostRoot]],
          `${call}: the step withholds only the configured extra from MCP`,
        );
      }
      if (!saved.owner) {
        listed(repoSettings, "malformed");
        assert.deepEqual(
          patched(factory(captured.requests[0]).params, false),
          [repo],
          `${call}: malformed settings cannot break an ownerless step`,
        );
        listed(repoSettings, []);
      }
    }
  }
  // Positive control: an ownerless request actually reaches the stock factory with extras.
  assert.deepEqual(
    requestPaths(
      await startStep(stepFunctions(stockSource), call, held, stepCases[5][2]),
    ),
    [{ workspacePath: repo, additionalDirectories: [hostRoot] }],
    `${call}: stock forwards saved roots unchecked`,
  );
}
const residentStep = { workspacePaths: [repo] };
const resumed = await startStep(
  stepFunctions(patchedSource),
  "load",
  undefined,
  {
    cwd: repo,
    owner: "o",
    resident: residentStep,
  },
);
assert.deepEqual(
  resumed.requests,
  [],
  "resident step does not reload its cold owner",
);
assert.deepEqual(
  resumed.bindings,
  [["w", residentStep]],
  "resident step still rebinds to its run",
);
// Capture the record passed to saveSession, not an earlier directory lookup.
const forkNode = one(
  matches(
    patchedSource,
    (n) =>
      ts.isMethodDeclaration(n) &&
      n.name.getText() === "forkSession" &&
      contains(
        n.body,
        (child) =>
          ts.isPropertyAccessExpression(child) &&
          child.expression.kind === ts.SyntaxKind.ThisKeyword &&
          child.name.text === "loadParentSession",
      ),
  ),
  "persistent fork",
);
const fork = runVendorSlice(`({${forkNode.getText()}})`).forkSession;
let explicitFork;
const stop = new Error("captured fork");
for (const [options, expected, label] of [
  [
    { cwd: repo, additionalDirectories: [hostRoot] },
    [repo, hostRoot],
    "fork child save with cwd uses request roots",
  ],
  [{}, [globalRoot], "fork child save without cwd uses supplied parent roots"],
]) {
  let saved;
  await assert.rejects(
    fork.call(
      {
        async loadParentSession() {
          return { metadata: { workspacePaths: [outside] }, messages: [] };
        },
        inheritGetExposures() {
          return [];
        },
        cleanupPartialFork() {},
        copyDetachedJobLogs() {
          return { logBytes: 0 };
        },
        persistence: {
          toolOutputsDir() {},
          saveSession(record) {
            saved = record.metadata.workspacePaths;
            if (options.cwd) explicitFork = record;
            throw stop;
          },
        },
      },
      { ...options, parentWorkspacePaths: [globalRoot] },
    ),
    (error) => error === stop,
  );
  assert.deepEqual([...saved], expected, label);
}
// A release that renames the creation parameter still patches correctly.
const registration = one(
  matches(
    stockSource,
    (n) =>
      ts.isPropertyAssignment(n) &&
      n.name.getText() === "createWorkflowStepSession",
  ),
  "step registration",
);
const renamed = registration.getText();
const parameter = registration.initializer.arguments[0].parameters[0].name.text;
const rename = (text) =>
  text.replace(
    new RegExp(
      `(?<![\\w$]|(?<!\\.)\\.)${parameter.replaceAll("$", "\\$")}(?![\\w$])`,
      "g",
    ),
    "zq",
  );
assert.notEqual(rename(renamed), renamed);
const renamedSteps = stepFunctions(
  patchBundle(stockSource.replace(renamed, rename(renamed)), "renamed"),
);
assert.deepEqual(
  requestPaths(
    await startStep(renamedSteps, "create", stepCases[0][1], stepCases[0][2]),
  ),
  stepCases[0][3],
);
// Persist through the injected metadata constructor and a JSON round trip. A
// client root survives while a configured root removed before reload does not.
const writeSite = one(
  matches(
    patchedSource,
    (n) =>
      ts.isCallExpression(n) && n.expression.name?.text === "tagSavedRecord",
  ),
  "saved record",
);
const recordArg = writeSite.arguments[0];
const spread = recordArg.properties.find(ts.isSpreadAssignment).expression
  .expression.text;
const saveRecord = runVendorSlice(`(${spread})=>${writeSite.getText()}`);
const savedRecord = JSON.parse(
  JSON.stringify(saveRecord({ metadata: { workspacePaths: effective } })),
);
const coldLoad = async (source, record = savedRecord, readError) => {
  const loaded = [];
  const vendor = runVendorSlice(
    `({${method(source, "loadSessionOnDemand", 2)}})`,
  );
  const resident = await vendor.loadSessionOnDemand.call(
    {
      host: {
        async loadPersistedSessionMessagingRecord() {
          if (readError) throw readError;
          return record;
        },
        loadSession: (r) => {
          if (readError) throw readError;
          loaded.push(r);
        },
        getSession() {},
      },
    },
    "s",
    record.workspacePaths,
  );
  return loaded[0]?.additionalDirectories ?? resident;
};
assert.deepEqual(
  await coldLoad(
    patchedSource,
    JSON.parse(JSON.stringify(saveRecord(explicitFork))),
  ),
  [hostRoot],
  "cold load preserves an explicit fork's protocol roots",
);
// Positive control: the vendor forwards the saved extras before the patch filters them.
assert.deepEqual(
  await coldLoad(stockSource),
  [...effective].slice(1),
  "stock reloads saved roots",
);
assert.deepEqual(
  await coldLoad(patchedSource),
  [hostRoot],
  "cold load restores only saved client roots after settings change",
);
assert.deepEqual(
  await coldLoad(patchedSource, { workspacePaths: effective }),
  [],
  "a legacy record with no provenance cannot resurrect revoked roots",
);
listed(repoSettings, [repoRoot]);
const overlap = patchedRaw(request(repoRoot), false);
assert.deepEqual(
  [...roots.mcpRoots(overlap)],
  [repo],
  "a client root also configured cannot supply MCP settings",
);
const tagged = JSON.parse(
  JSON.stringify(saveRecord({ metadata: { workspacePaths: overlap } })),
);
listed(repoSettings, []);
assert.deepEqual(
  await coldLoad(patchedSource, tagged),
  [repoRoot],
  "a client root also configured survives save and removal of the setting",
);
for (const source of [stockSource, patchedSource])
  assert.equal(
    await coldLoad(source, savedRecord, new Error("record read failed")),
    undefined,
    "cold-load record read failure keeps the stock undefined result",
  );
assert.equal(
  patchedSource.match(/__nixRoots\.\w+/g).length,
  9,
  "nine sites, no others",
);

// Writes: Kiro's default policy allows reading under the roots and allows no write, so membership still prompts.
const defaultBuilder = registered(stockSource, "buildDefaultAgentPolicy");
const defaultName =
  defaultBuilder.body.statements[0].thenStatement.expression.text;
const policyExpr = initializer(bindingOf(defaultName));
const elements = policyExpr.properties.find((p) => p.name.text === "rules")
  .initializer.elements;
const policy = JSON.parse(
  runVendorSlice(
    `JSON.stringify((()=>{${elements
      .flatMap((n) => {
        const ref = ts.isSpreadElement(n) ? n.expression : n;
        return ts.isIdentifier(ref)
          ? [`const ${ref.text}=${initializer(bindingOf(ref.text)).getText()};`]
          : [];
      })
      .join("")}return ${policyExpr.getText()}})())`,
  ),
);
const readRule = policy.rules.find((r) => r.capability === "fs_read");
assert.deepEqual(readRule, {
  capability: "fs_read",
  match: ["./**"],
  effect: "allow",
});
assert.deepEqual([...new Set(policy.rules.map((r) => r.capability))].sort(), [
  "fs_read",
  "shell",
  "web_fetch",
]);
// Exercise the vendor filesystem evaluator and its rule selection. The fixture
// uses an ordinary absolute file, no symlinks, ignore files or policy presets.
// Exact path matching is sufficient for the explicit allow below.
const policyFunctions = [
  "decidingRules",
  "expandCapability",
  "getEffectiveCapability",
  "isAbsolutePath",
  "ruleDecision",
  "strongestDecision",
].map((label) => registered(stockSource, label));
const expand = policyFunctions[1];
const aliases =
  expand.body.statements[0].declarationList.declarations[0].initializer
    .expression.text;
const aliasTable = initializer(bindingOf(aliases));
const dependencies = aliasTable.properties.flatMap((p) => {
  const ref = p.initializer;
  return ts.isIdentifier(ref)
    ? [`const ${ref.text}=${initializer(bindingOf(ref.text)).getText()};`]
    : [];
});
const evaluator = runVendorSlice(
  `${dependencies.join("")}const ${aliases}=${aliasTable.getText()};${policyFunctions.map((n) => n.getText()).join(";")};({${[
    ["evaluateFilesystem", 5],
    ["findMatchingFilesystemRules", 2],
    ["mostRestrictive", 1],
  ]
    .map(([name, arity]) => method(stockSource, name, arity))
    .join(",")}})`,
);
const evaluateWrite = (filename, extra = []) =>
  evaluator.evaluateFilesystem.call(
    {
      ...evaluator,
      policyLoaded: true,
      workspaceCount: effective.length,
      ignoreEvaluators: [],
      rules: [...policy.rules, ...extra].map((rule) => ({
        rule,
        source: "user",
      })),
      spelledPathViews: (value) => ({
        canonicalPath: value,
        absolutePath: value,
        lexicalAbsolutePath: value,
      }),
      isFilesystemPathCaseInsensitive: () => false,
      isSymlinkEscape: () => false,
      matchesKiroignore: () => false,
      matchFilesystemPathGlob: (views, pattern) =>
        path.matchesGlob(views.absolutePath, pattern),
    },
    "fs_write",
    filename,
    repoRoot,
  ).effect;
const addedFile = path.join(repoRoot, "file");
assert.equal(
  evaluateWrite(addedFile),
  "ask",
  "membership alone is not a write allow",
);
assert.equal(
  evaluateWrite(addedFile, [
    { capability: "fs_write", match: [addedFile], effect: "allow" },
  ]),
  "allow",
  "an explicit allow for this file is not lost on an added root",
);
fs.rmSync(tmp, { force: true, recursive: true });
console.log("PASS: additional roots");
