// cspell:ignore nongit untemplated
import { ok, rejects } from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import fs from "node:fs";
import { createRequire } from "node:module";
import os from "node:os";
import path from "node:path";
import vm from "node:vm";

// Proves the per-session fill on the pinned bundle: it patches a copy with
// `{{primary}}`/`{{repo}}` entries, finds the two readers of the prompts by
// AST, and runs them (Kiro's `subagentPrompt` and the orchestration block of
// `assembleSteeringBlocks`) for several working directories in turn. Vendor
// text is read at run time to choose anchors and is never printed.
// Usage: `node session-prompts.mjs <acp-server.js> <typescript> [<patcher> <extractor> <src> [<worktrees-only bundle> <combined bundle> <consumer marker>]]`.
const here = import.meta.dirname;
const [
  pinned,
  typescript,
  patcher = path.join(here, "../lib/kiro-bundle-patch.py"),
  extractor = path.join(here, "../extract/prompts.mjs"),
  src = path.join(here, "../src"),
  installed,
  combined,
  marker,
] = process.argv.slice(2);
const ts = createRequire(import.meta.url)(typescript);
const scratch = fs.realpathSync(
  fs.mkdtempSync(path.join(os.tmpdir(), "session-prompts-")),
);
const failures = [];
const expect = (name, ok, detail = "") =>
  ok || failures.push(`${name}: ${detail}`);
const extract = (bundle) =>
  JSON.parse(
    execFileSync(process.execPath, [extractor, bundle, typescript], {
      maxBuffer: 1 << 26,
    }),
  );
const patch = (name, entries, worktrees, source = pinned) => {
  const out = path.join(scratch, name);
  fs.mkdirSync(out);
  fs.writeFileSync(path.join(scratch, `${name}.json`), JSON.stringify(entries));
  const selection = path.join(out, "worktrees.json");
  if (worktrees) fs.writeFileSync(selection, JSON.stringify(worktrees));
  const run = spawnSync(
    "python3",
    [
      patcher,
      source,
      path.join(scratch, "facts.json"),
      path.join(out, "acp-server.js"),
      "--prompts",
      path.join(scratch, `${name}.json`),
      ...(worktrees ? ["--worktrees", selection] : []),
      "--session-fill",
      src,
    ],
    { encoding: "utf8" },
  );
  return { out, run };
};

const git = (cwd, ...args) =>
  execFileSync(
    "git",
    [
      "-c",
      "user.name=n",
      "-c",
      "user.email=e",
      "-c",
      "protocol.file.allow=always",
      "-C",
      cwd,
      ...args,
    ],
    {
      env: {
        ...process.env,
        GIT_CONFIG_GLOBAL: "/dev/null",
        GIT_CONFIG_NOSYSTEM: "1",
      },
      stdio: "pipe",
    },
  );
const dir = (...parts) =>
  fs.mkdirSync(path.join(scratch, ...parts), { recursive: true }) ??
  path.join(scratch, ...parts);
const repo = (name) => (
  git(dir(name), "init", "-q"),
  git(path.join(scratch, name), "commit", "-q", "--allow-empty", "-m", name),
  path.join(scratch, name)
);

try {
  const tree = extract(pinned);
  fs.writeFileSync(path.join(scratch, "facts.json"), JSON.stringify(tree));
  const leaves = (node, path = []) =>
    "text" in node
      ? [[path.join("."), node]]
      : Object.entries(node).flatMap(([key, child]) =>
          leaves(child, [...path, key]),
        );
  const facts = Object.fromEntries(leaves(tree));
  const orchestration = "workflow.orchestration";
  // A 24-character window at or after `from` that has no braces or newlines and occurs once.
  const window = (text, from) => {
    for (let at = from; at < text.length; at++) {
      const found = text.slice(at, at + 24);
      if (
        !/[{}\n]/.test(found) &&
        text.indexOf(found) === text.lastIndexOf(found)
      )
        return found;
    }
  };
  const entries = {};
  for (const [leaf, { text }] of Object.entries(facts)) {
    const from = text.startsWith("---\n") ? text.indexOf("\n---\n", 4) + 5 : 40;
    entries[`${leaf}-session`] = {
      target: leaf,
      match: window(text, from),
      replace: "<{{repo}}|{{primary}}>",
    };
    entries[`${leaf}-literal`] = {
      target: leaf,
      match: window(text, from + 500),
      replace: `LITERAL-${leaf}`,
    };
  }
  // Only the exact token in this mixed replacement belongs to the session fill.
  entries[`${orchestration}-session`].replace += "{{ repo }}";
  const { out, run } = patch("filled", entries);
  expect("patch", run.status === 0, run.stderr);
  const patched = path.join(out, "acp-server.js");
  const parse = (bundle) =>
    ts.createSourceFile(
      bundle,
      fs.readFileSync(bundle, "utf8"),
      ts.ScriptTarget.Latest,
      true,
      ts.ScriptKind.JS,
    );
  const file = parse(patched);
  const module = await import(path.join(out, "session-prompts.mjs"));

  // The readers, found as the vendor names them, not as the patcher does.
  const find = (test, within = file) => {
    let found;
    (function visit(node) {
      if (!found && test(node)) found = node;
      else ts.forEachChild(node, visit);
    })(within);
    return found;
  };
  // Read the actual patched literals; their steering use is no longer the stock extractor shape.
  const literalFor = (leaf) => (node) =>
    ts.isStringLiteral(node) && node.text.includes(`LITERAL-${leaf}`);
  const after = Object.fromEntries(
    Object.keys(facts).map((leaf) => [leaf, find(literalFor(leaf))]),
  );
  const named = (name) => (node) => node.name?.text === name;
  const registered = find(
    (n) => ts.isCallExpression(n) && n.arguments[1]?.text === "subagentPrompt",
  ).arguments[0].text;
  const agentReader = find(
    (n) => ts.isFunctionDeclaration(n) && named(registered)(n),
  );
  const render = find(
    (n) =>
      ts.isCallExpression(n) &&
      n.arguments[1]?.getText(file).endsWith(".promptContext"),
    agentReader,
  ).expression.text;
  // Kiro's own registration (its `trim` of the text after the front matter) and
  // Mustache render, evaluated from the bundle; the YAML reader is stubbed. The scope below maps
  // other unresolved identifiers to identity functions.
  let registration = find(
    (n) =>
      ts.isPropertyAssignment(n) &&
      n.name.getText(file) === "prompt" &&
      n.initializer.getText(file).endsWith(".trim()"),
  );
  while (!ts.isFunctionDeclaration(registration))
    registration = registration.parent;
  const frontMatterReader = find(
    (n) =>
      ts.isVariableDeclaration(n) &&
      ts.isObjectBindingPattern(n.name) &&
      n.initializer !== undefined &&
      ts.isCallExpression(n.initializer),
    registration,
  ).initializer.expression.text;
  const declarations = new Map(
    file.statements
      .filter(ts.isFunctionDeclaration)
      .map((f) => [f.name.text, f.getText(file)]),
  );
  const engine = vm.createContext({ a: (f) => f });
  const mustacheName = find(
    (n) => ts.isCallExpression(n) && n.expression.name?.text === "render",
    file.statements.find(named(render)),
  ).expression.expression.text;
  let wrapper = find(
    (n) =>
      ts.isBinaryExpression(n) &&
      n.left.text === mustacheName &&
      ts.isIdentifier(n.right),
  );
  while (!ts.isArrowFunction(wrapper)) wrapper = wrapper.parent;
  for (;;)
    try {
      vm.runInContext(wrapper.body.getText(file), engine);
      break;
    } catch (error) {
      const [, missing] = /^(\S+) is not defined/.exec(error.message) ?? [];
      if (!declarations.has(missing)) throw error;
      vm.runInContext(declarations.get(missing), engine);
    }
  vm.runInContext(declarations.get(render), engine);
  const scope = (known) =>
    new Proxy(known, {
      has: (t, k) => k in t || (typeof k === "string" && !(k in globalThis)),
      get: (t, k) =>
        k in t ? t[k] : k === Symbol.unscopables ? undefined : (x) => x,
    });
  const evaluate = (code, known) =>
    vm.runInNewContext(`with (scope) (${code})`, { scope: scope(known) });
  const kiro = {
    __kiroFillAgent: module.fillAgentDefinition,
    __kiroFillPrompt: module.fillPrompt,
    [render]: engine[render],
  };
  const agentBody = (text) =>
    evaluate(registration.getText(file), {
      [frontMatterReader]: (t) => ({
        data: { name: "x" },
        content: t.slice(t.indexOf("\n---\n", 4) + 5),
      }),
    })(text, { safeParse: (data) => ({ success: true, data }) }).prompt;
  const agent = await evaluate(agentReader.getText(file), kiro);
  const steeringReader = (syntax) => {
    const method = find(
      (n) => ts.isMethodDeclaration(n) && named("assembleSteeringBlocks")(n),
      syntax,
    );
    const block = find(
      (n) =>
        ts.isObjectLiteralExpression(n) &&
        n.properties.some(
          (p) => p.name?.text === "text" && ts.isAwaitExpression(p.initializer),
        ),
      method,
    );
    const session = method.parameters[0].name.text;
    const binding = block.properties.find((p) => p.name.text === "text")
      .initializer.expression.arguments[1].text;
    const code = `(async () => (${block.getText(syntax)}))()`;
    return (cwd, text, fill = module.fillPrompt) =>
      evaluate(code, {
        ...kiro,
        __kiroFillPrompt: fill,
        [binding]: text,
        [session]: { workspacePaths: [cwd] },
      }).then((filled) => filled.text);
  };
  const steering = steeringReader(file);
  // The one caller awaits the now-async helper inside an async method.
  const steeringCalls = [];
  (function visit(node) {
    if (
      ts.isCallExpression(node) &&
      node.expression.name?.text === "assembleSteeringBlocks"
    )
      steeringCalls.push(node);
    ts.forEachChild(node, visit);
  })(file);
  let enclosing = steeringCalls[0]?.parent;
  while (enclosing && !ts.isMethodDeclaration(enclosing))
    enclosing = enclosing.parent;
  expect(
    "the only assembleSteeringBlocks call is awaited in an async method",
    steeringCalls.length === 1 &&
      ts.isAwaitExpression(steeringCalls[0].parent) &&
      enclosing?.modifiers?.some(
        (m) => m.kind === ts.SyntaxKind.AsyncKeyword,
      ) === true,
    `${steeringCalls.length} call(s)`,
  );

  const primary = repo("primary");
  const odd = repo("odd$&name");
  const braced = repo("brace{{native}}{{{raw}}}name");
  const spaced = repo("café docs");
  git(odd, "worktree", "add", "-q", path.join(scratch, "linked"));
  git(dir("bare.git"), "init", "-q", "--bare");
  git(
    dir("sep"),
    "init",
    "-q",
    "--separate-git-dir",
    path.join(scratch, "sep.git"),
  );
  git(primary, "submodule", "add", "-q", odd, "sub");
  // A registered submodule with its own .git directory, before Git absorbs it.
  git(primary, "clone", "-q", odd, "old");
  git(primary, "submodule", "add", "-q", odd, "old");
  // [label, session cwd, the root it must resolve to]; a cwd without one keeps the original text.
  const sessions = [
    ["primary checkout", primary, primary],
    [
      "linked worktree of another repository",
      path.join(scratch, "linked"),
      odd,
    ],
    ["primary again", primary, primary],
    ["braces in the path", braced, braced],
    ["a space and an accented letter in the path", spaced, spaced],
    ["not git", dir("nongit")],
    ["bare", path.join(scratch, "bare.git")],
    ["separate git dir", path.join(scratch, "sep")],
    ["submodule", path.join(primary, "sub")],
  ];
  const expected = (text, match, root) =>
    root
      ? text.replace(match, () => `<${path.basename(root)}|${root}>{{ repo }}`)
      : text;
  // Every native variable renders as its own name, so a lost one shows in the result.
  const context = new Proxy(
    {},
    {
      has: () => true,
      get: (_, name) => (typeof name === "string" ? `[${name}]` : undefined),
    },
  );
  // Kiro's render of the body with the filled text inserted after it, as a marker.
  const rendered = (body, match, root) => {
    const marker = "\u0000";
    const output = engine[render](
      root ? body.replace(match, () => marker) : body,
      context,
    );
    return output.replace(marker, () => `<${path.basename(root)}|${root}>`);
  };
  const workspace = (cwd) => ({
    defaultPromptWorkspace: () => ({
      listWorkspaceFolders: () => ({ folders: [{ uri: { fsPath: cwd } }] }),
    }),
    promptContext: context,
  });

  expect(
    "unknown agent named like an Object property keeps its prompt",
    (await agent(
      { id: "hasOwnProperty", prompt: "original" },
      undefined,
      workspace(primary),
    )) === "original",
  );
  expect(
    "old-form submodule is not an ordinary checkout",
    fs.statSync(path.join(primary, "old/.git")).isDirectory() &&
      (await steering(path.join(primary, "old"), after[orchestration].text)) ===
        after[orchestration].text,
  );
  for (const [leaf, { agentId: id }] of Object.entries(facts).filter(
    ([, fact]) => fact.agentId,
  )) {
    const body = agentBody(after[leaf].text);
    // Only the registered ID and trimmed body differ for the planner.
    for (const [label, cwd, root] of leaf === "agents.workflow.planner"
      ? sessions.filter(([, cwd]) => cwd === braced)
      : sessions)
      expect(
        `${id}: ${label}`,
        (await agent(
          { id, prompt: body, supportsTemplating: true },
          undefined,
          workspace(cwd),
        )) === rendered(body, entries[`${leaf}-session`].match, root),
        "the prompt Kiro finally renders differs",
      );
  }
  // Without templating, inserted braces reach the prompt as written, unescaped.
  const bracedBody = agentBody(after["agents.workflow.creator"].text);
  const bracedMatch = entries["agents.workflow.creator-session"].match;
  for (const [label, definition, context] of [
    [
      "supportsTemplating false",
      { supportsTemplating: false },
      workspace(braced),
    ],
    [
      "no promptContext",
      { supportsTemplating: true },
      { ...workspace(braced), promptContext: undefined },
    ],
  ])
    expect(
      `untemplated braces: ${label}`,
      (await agent(
        { id: "wf-workflow-creator", prompt: bracedBody, ...definition },
        undefined,
        context,
      )) ===
        bracedBody.replace(
          bracedMatch,
          () => `<${path.basename(braced)}|${braced}>`,
        ),
      "inserted braces were escaped or rendered",
    );
  const stock = facts[orchestration].text;
  const base = after[orchestration].text;
  for (const [label, cwd, root] of sessions)
    ok(
      (await steering(cwd, base)) ===
        expected(base, entries[`${orchestration}-session`].match, root),
      `orchestration: ${label}: fill the exact token and preserve its spaced sibling`,
    );
  process.env.GIT_DIR = path.join(primary, ".git");
  const [, linked, linkedRoot] = sessions[1];
  expect(
    "inherited GIT_DIR is ignored",
    (await steering(linked, base)) ===
      expected(base, entries[`${orchestration}-session`].match, linkedRoot),
  );
  delete process.env.GIT_DIR;
  const savedPath = process.env.PATH;
  try {
    process.env.PATH = scratch;
    ok(
      (await steering(primary, base)) ===
        expected(base, entries[`${orchestration}-session`].match, primary),
      "managed fill ignores caller PATH",
    );
  } finally {
    process.env.PATH = savedPath;
  }
  expect(
    "literal siblings apply at build time",
    base.includes("LITERAL") && !stock.includes("LITERAL"),
  );

  // Each change either keeps its width or, like the second-caller rows, inserts
  // after the last extracted byte span, so every extracted span stays in place.
  // One moved caller must refuse even though the other caller (and unrelated
  // workspace reads) remain.
  const source = fs.readFileSync(pinned, "utf8");
  const drift = path.join(scratch, "drift.js");
  for (const [label, changed, reason] of [
    [
      "one agent caller lost its workspace",
      source.replace("defaultPromptWorkspace:", "renamedPromptWorkspace:"),
      "callers do not supply defaultPromptWorkspace",
    ],
    [
      "the workspace folder path changed",
      source.replace(
        ".listWorkspaceFolders().folders[0]?.uri.fsPath",
        ".listWorkspaceFolders().folders[0]?.uri.fsPatX",
      ),
      "workspace folder path read",
    ],
    [
      "the mode caller no longer reads workspacePaths on the same session",
      source.replace(
        /(async runAdmittedPrompt\([\s\S]*?)\.workspacePaths\.length/,
        "$1.workspacePathX.length",
      ),
      "caller does not supply a session with workspacePaths",
    ],
    [
      "the mode reader receives a different session",
      source.replace(
        /(this\.turnDefinitions\.createDefinitionForMode\()([\w$]+),/,
        (_, prefix, arg) => `${prefix}${"_".repeat(arg.length)},`,
      ),
      "caller does not supply a session with workspacePaths",
    ],
    [
      "the steering helper receives a different session",
      source.replace(
        /(this\.assembleSteeringBlocks\()([\w$]+),/,
        (_, prefix, arg) => `${prefix}${"_".repeat(arg.length)},`,
      ),
      "assembleSteeringBlocks is not called with the session",
    ],
    [
      "a second caller through another receiver would receive the promise",
      source.replace(
        "async createDefinitionForMode(",
        "async other(e){return this.turnDefinitions.assembleSteeringBlocks(e,e,e)}async createDefinitionForMode(",
      ),
      "expected exactly one assembleSteeringBlocks call",
    ],
    [
      "a second caller with an expression argument would receive the promise",
      source.replace(
        "async createDefinitionForMode(",
        "async other(e){return this.assembleSteeringBlocks(e.session,e,e)}async createDefinitionForMode(",
      ),
      "expected exactly one assembleSteeringBlocks call",
    ],
    [
      "the only caller is not on this",
      source.replace(
        "this.assembleSteeringBlocks(",
        "self.assembleSteeringBlocks(",
      ),
      "assembleSteeringBlocks is not called on this",
    ],
    [
      "the steering block moved into a neighbouring method",
      // Whichever of the helper's blocks is the orchestration one ends up
      // past a method boundary: every block in the helper's window moves.
      ((start) =>
        source.slice(0, start) +
        source
          .slice(start, start + 2048)
          .replace(
            /\{text:[\w$]+,kind:"kiro"\}/g,
            (block) => `}async relocated(x){return ${block}`,
          ) +
        source.slice(start + 2048))(source.indexOf("}assembleSteeringBlocks(")),
      "the orchestration steering block is not inside assembleSteeringBlocks",
    ],
  ]) {
    fs.writeFileSync(drift, changed);
    const { run } = patch(`drift-${label}`, entries, undefined, drift);
    expect(
      label,
      run.status === 1 && run.stderr.includes(reason),
      "build did not refuse the changed reader contract",
    );
  }
  const prohibition = " Do not create the worktree yourself.";
  const routing = { target: orchestration, match: prohibition, replace: "" };
  const baseSentenceLength = 214;
  const stockBaseSentence = stock
    .split("\n\n")[20]
    .slice(0, baseSentenceLength);
  // The first 17 words state the trigger and what to say in the brief.
  const briefInstruction = stockBaseSentence.split(" ").slice(0, 17).join(" ");
  const absolute = path.join(scratch, "absolute$&{{native}}");
  const variant = async (base, location, label = base) => {
    const { out, run } = patch(
      label,
      { ...entries, routing },
      { base, location },
    );
    if (run.status !== 0)
      throw new Error(`worktree patch failed: ${run.stderr}`);
    const { fillPrompt } = await import(path.join(out, "session-prompts.mjs"));
    const variantFile = parse(path.join(out, "acp-server.js"));
    const { text } = find(literalFor(orchestration), variantFile);
    expect(base, text === after[orchestration].text.replace(prohibition, ""));
    return (cwd) => steering(cwd, text, fillPrompt);
  };
  const upstreamMode = await variant("upstream", "../{{repo}}-worktrees");
  const newlineMode = await variant("upstream", "../line\nbreak", "newline");
  const remoteMode = await variant("remote-default", absolute);
  const oid = (cwd) => git(cwd, "rev-parse", "HEAD").toString().trim();
  const commit = (cwd, name) =>
    git(cwd, "commit", "-qm", name, "--allow-empty");
  const tracked = oid(odd);
  commit(odd, "remote tip");
  const remoteTip = oid(odd);
  commit(linked, "local tip");
  const local = oid(linked);
  const detached = path.join(scratch, "detached");
  git(odd, "worktree", "add", "-q", "--detach", detached, remoteTip);
  commit(detached, "detached tip");
  const initial = base.replace(prohibition, "");
  const consumerMatch = entries[`${orchestration}-session`].match;
  const sibling = path.join(scratch, "odd$&name-worktrees");
  const baseSentence = (hash) => `${briefInstruction} commit \`${hash}\`.`;
  const setupText = (body, sentence, parent) =>
    body
      .replace(stockBaseSentence, sentence)
      .replace(".worktrees/<name>", () => `${parent}/<name>`);
  const check = async (
    label,
    cwd,
    root,
    hash,
    parent,
    read = upstreamMode,
    reason,
  ) => {
    const body = expected(initial, consumerMatch, root);
    const sentence = reason
      ? `${briefInstruction} no base is available. Do not create a worktree this session: ${reason}.`
      : baseSentence(hash);
    expect(
      label,
      (await read(cwd)) === (root ? setupText(body, sentence, parent) : body),
      "base or refusal, location, or surrounding bytes differ",
    );
  };
  const tickRepo = repo("two``ticks");
  const tickBody = expected(initial, consumerMatch, tickRepo);
  expect(
    "backticks in the worktree parent cannot end the location span",
    (await upstreamMode(tickRepo)) ===
      tickBody
        .replace(stockBaseSentence, baseSentence(oid(tickRepo)))
        .replace(
          "`.worktrees/<name>`",
          () =>
            "```" + path.join(scratch, "two``ticks-worktrees/<name>") + "```",
        ),
  );
  await rejects(
    newlineMode(linked),
    /worktree location contains a newline/,
    "a multiline configured parent cannot split the location span",
  );
  await check("local tip", linked, odd, local, sibling);
  await check("detached tip", detached, odd, oid(detached), sibling);
  await check("primary tip", odd, odd, remoteTip, sibling);
  await check("no root", dir("nongit"));
  for (const name of ["origin", "upstream"])
    git(odd, "remote", "add", name, ".");
  const tracking = "refs/remotes/upstream/topic";
  git(odd, "update-ref", tracking, tracked);
  git(linked, "branch", "--set-upstream-to=upstream/topic");
  await check("upstream tip", linked, odd, tracked, sibling);
  const remoteHead = "refs/remotes/upstream/HEAD";
  const trunk = "refs/remotes/upstream/trunk";
  git(odd, "update-ref", trunk, remoteTip);
  git(odd, "symbolic-ref", remoteHead, trunk);
  await check("symbolic default", linked, odd, remoteTip, absolute, remoteMode);
  for (const [bundle, expectedText, label] of [
    [installed, stock, "worktrees-only"],
    [
      combined,
      stock.replace(prohibition, "").replace("\n", "\n" + marker + "\n"),
      "worktrees with routing and consumer edits",
    ],
  ]) {
    if (!bundle) continue;
    const { fillPrompt } = await import(
      path.join(path.dirname(bundle), "session-prompts.mjs")
    );
    const syntax = parse(bundle);
    const { text } = find(
      (n) => ts.isStringLiteral(n) && n.text.startsWith(stock.split("\n")[0]),
      syntax,
    );
    const read = steeringReader(syntax);
    if (bundle === installed)
      expect(
        "packaged worktrees-only build preserves the stock literal",
        text === stock,
      );
    expect(
      `packaged ${label} reader preserves the selected edits alongside the upstream commit and sibling location`,
      (await read(linked, text, fillPrompt)) ===
        setupText(expectedText, baseSentence(tracked), sibling),
    );
  }

  const withGitEnv = async (vars, run) => {
    const before = Object.fromEntries(
      Object.keys(vars).map((key) => [key, process.env[key]]),
    );
    try {
      Object.assign(process.env, vars);
      await run();
    } finally {
      for (const [key, value] of Object.entries(before)) {
        if (value === undefined) delete process.env[key];
        else process.env[key] = value;
      }
    }
  };
  const nested = path.join(odd, "under-ceiling", "nested");
  fs.mkdirSync(nested, { recursive: true });
  await withGitEnv({ GIT_CEILING_DIRECTORIES: path.dirname(nested) }, () =>
    check("repository discovery stops at the inherited ceiling", nested),
  );
  const { worktreeBase } = await import(path.join(out, "repo-root.mjs"));
  expect(
    "unknown base modes must not resolve HEAD",
    (await worktreeBase(odd, "unknown")).reason ===
      "unknown worktree base mode",
  );
  const branchRemote = `branch.${git(linked, "branch", "--show-current").toString().trim()}.remote`;
  for (const [label, override] of Object.entries({
    "a foreign config cannot redirect the upstream": {
      GIT_CONFIG_COUNT: "1",
      GIT_CONFIG_KEY_0: branchRemote,
      GIT_CONFIG_VALUE_0: "missing",
    },
    "a foreign object directory cannot hide the upstream commit": {
      GIT_OBJECT_DIRECTORY: path.join(primary, ".git", "objects"),
    },
  }))
    await withGitEnv(override, () =>
      check(label, linked, odd, tracked, sibling),
    );

  const refuses = (label, read, parent, reason) =>
    check(label, linked, odd, undefined, parent, read, reason);
  git(odd, "update-ref", "--no-deref", "-d", remoteHead);
  await refuses(
    "missing symbolic default",
    remoteMode,
    absolute,
    "missing local symbolic remote HEAD",
  );
  git(odd, "update-ref", "-d", tracking);
  await refuses(
    "stale upstream",
    upstreamMode,
    sibling,
    "@{upstream} does not resolve to a local commit",
  );
  git(linked, "config", branchRemote, "missing");
  await refuses(
    "configured remote is absent despite origin",
    remoteMode,
    absolute,
    "the configured branch remote does not exist",
  );
  git(linked, "config", "--unset", branchRemote);
  git(odd, "update-ref", "refs/remotes/origin/trunk", tracked);
  git(
    odd,
    "symbolic-ref",
    "refs/remotes/origin/HEAD",
    "refs/remotes/origin/trunk",
  );
  await check(
    "origin wins without a branch remote even among several remotes",
    linked,
    odd,
    tracked,
    absolute,
    remoteMode,
  );
  // A dangling symbolic target must not resolve to a same-named tag.
  const originTopic = "refs/remotes/origin/topic";
  git(odd, "symbolic-ref", "refs/remotes/origin/HEAD", originTopic);
  git(odd, "update-ref", `refs/tags/${originTopic}`, tracked);
  await refuses(
    "a dangling remote default is refused, not guessed",
    remoteMode,
    absolute,
    "the remote default branch does not resolve to a local commit",
  );
  git(odd, "update-ref", "-d", `refs/tags/${originTopic}`);
  git(odd, "update-ref", originTopic, String(git(odd, "write-tree")).trim());
  await refuses(
    "a remote default that is not a commit is refused by label, not name",
    remoteMode,
    absolute,
    "the remote default branch does not resolve to a local commit",
  );
  git(odd, "update-ref", "-d", originTopic);
  git(
    odd,
    "symbolic-ref",
    "refs/remotes/origin/HEAD",
    "refs/remotes/origin/trunk",
  );
  await check(
    "detached remote-default uses origin, not the detached tip",
    detached,
    odd,
    tracked,
    absolute,
    remoteMode,
  );
  git(odd, "remote", "remove", "origin");
  git(odd, "symbolic-ref", remoteHead, trunk);
  await check(
    "a sole non-origin remote supplies the base",
    linked,
    odd,
    remoteTip,
    absolute,
    remoteMode,
  );
  git(odd, "remote", "add", "mirror", ".");
  await refuses(
    "multiple remotes without origin",
    remoteMode,
    absolute,
    "no remote can be selected for remote-default",
  );

  const duplicate = entries[`${orchestration}-literal`].match;
  const boundary = stock.indexOf(duplicate);
  const creator = facts["agents.workflow.creator"].text;
  const afterBraces = creator.indexOf("{{") + 2;
  const refused = [
    [
      "delimiter change across an original session match and a literal sibling without a root",
      {
        x: {
          target: "agents.workflow.creator",
          match: creator.slice(afterBraces - 24, afterBraces),
          replace: "{{repo}}",
        },
        sibling: {
          target: "agents.workflow.creator",
          match: creator.slice(afterBraces, afterBraces + 24),
          replace: "=<% %>=}}",
        },
      },
      "prompts.x",
      "Mustache delimiters",
    ],
    [
      "delimiter change assembled across adjacent literal and session edits",
      {
        sibling: { ...entries[`${orchestration}-literal`], replace: "{" },
        x: {
          target: orchestration,
          match: stock.slice(
            boundary + duplicate.length,
            boundary + duplicate.length + 24,
          ),
          replace: "{=<% %>=}}{{repo}}",
        },
      },
      "prompts.x",
      "Mustache delimiters",
    ],
    [
      "literal sibling changes the reader delimiters",
      {
        x: entries[`${orchestration}-session`],
        sibling: {
          ...entries[`${orchestration}-literal`],
          replace: "{{=<% %>=}}",
        },
      },
      "prompts.x",
      "Mustache delimiters",
    ],
    [
      "literal sibling switches the agent to tagged YAML front matter",
      {
        x: entries["agents.workflow.creator-session"],
        sibling: {
          target: "agents.workflow.creator",
          match: facts["agents.workflow.creator"].text.slice(0, 10),
          replace:
            "---yaml\n" + facts["agents.workflow.creator"].text.slice(4, 10),
        },
      },
      "agents.workflow.creator",
      "unsupported front matter",
    ],
    [
      "front matter selection",
      {
        x: {
          target: "agents.workflow.creator",
          match: "name: wf-workflow-creator",
          replace: "{{repo}}",
        },
      },
      "prompts.x",
      "must select text that appears once",
    ],
    [
      "delimiter change beside a placeholder",
      {
        x: {
          target: orchestration,
          match: entries[`${orchestration}-session`].match,
          replace: "{{=<% %>=}}{{repo}}",
        },
      },
      "prompts.x",
      "Mustache delimiters",
    ],
    [
      "spaced delimiter change beside a placeholder",
      {
        x: {
          target: orchestration,
          match: entries[`${orchestration}-session`].match,
          replace: "{{ =<% %>=}}{{repo}}",
        },
      },
      "prompts.x",
      "Mustache delimiters",
    ],
    [
      "BOM-spaced delimiter change beside a placeholder",
      {
        x: {
          target: orchestration,
          match: entries[`${orchestration}-session`].match,
          replace: "{{\uFEFF=<% %>=}}{{repo}}",
        },
      },
      "prompts.x",
      "Mustache delimiters",
    ],
    [
      "match touching the trimmed end",
      {
        x: {
          target: "agents.workflow.planner",
          match: facts["agents.workflow.planner"].text.slice(-12),
          replace: "{{repo}}",
        },
      },
      "prompts.x",
      "must select text that appears once",
    ],
    [
      "duplicated match",
      {
        a: {
          target: orchestration,
          match: duplicate,
          replace: entries[`${orchestration}-session`].match,
        },
        b: entries[`${orchestration}-session`],
      },
      "prompts.b",
      "must select text that appears once",
    ],
  ];
  for (const [label, bad, name, reason] of refused) {
    const { run } = patch(`bad-${label.replace(/\W/g, "")}`, bad);
    expect(
      label,
      run.status === 1 &&
        run.stderr.includes(name) &&
        run.stderr.includes(reason) &&
        !run.stderr.includes(duplicate),
      run.stderr.slice(0, 200),
    );
  }
  for (const [label, name] of [
    ["a newline", "line\nbreak"],
    ["a Unicode line separator", "line\u2028break"],
    ["a Unicode paragraph separator", "line\u2029break"],
    ["a control character", "line\u0007break"],
  ])
    await rejects(
      steering(repo(name), base),
      /checkout path contains a line break or control character/,
      `${label} in the checkout path must not reach the prompt or disable session fill`,
    );
  fs.unlinkSync(path.join(out, "session-git"));
  await rejects(
    steering(primary, base),
    { code: "ENOENT" },
    "a missing managed git must not look like no checkout",
  );
} finally {
  fs.rmSync(scratch, { recursive: true, force: true });
}
if (failures.length) {
  console.error(failures.map((f) => `FAIL: session-prompts: ${f}`).join("\n"));
  process.exit(1);
}
console.log(
  "PASS: session-prompts fills both readers and worktree setup per session; unresolved bases refuse",
);
