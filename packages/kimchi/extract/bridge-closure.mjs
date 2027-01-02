#!/usr/bin/env node

// Lists the files of the kimchi-bridge tree that Kimchi can load: the
// transitive relative imports of two kinds of root. One is every entry point
// its package.json `exports` names. The other is the reconciliation worker,
// which Kimchi's build bundles from an entry the exports leave out; the
// bridge's packager, scripts/package.ts, names it in buildWorkerBundle. The
// bridge also ships a CLI, gateway and updater that Kimchi never loads, so
// scanning the whole tree would report their environment reads and hosts as
// Kimchi's.
//
// Usage: bridge-closure.mjs <typescript.js> <bridge tree> <out list>
// Output: one tree-relative path per line, sorted. Callers: the
// bridgeClosure build in packages/ai/kimchi/package.nix and the
// kimchi-bridge-closure check in checks/kimchi-codeql.nix.
// A relative import that resolves to no file, a `#` subpath import (resolved
// through package.json `imports`, which this walk does not read), a dynamic
// import whose specifier is not a literal, a `require` that is not a direct
// call, a reached file that is not JavaScript, TypeScript or JSON, or a worker
// entry the packager does not name as one literal path fails: each would leave
// the closure unknown. The walk reads syntax, so code a module builds at run
// time (`eval`, `new Function`) is outside it; the pin in sources.json, checked
// against Kimchi's lockfile, is what the bridge's contents are trusted on.

import { readFile, stat, writeFile } from "node:fs/promises";
import { dirname, join, relative, resolve } from "node:path";
import { pathToFileURL } from "node:url";

const [typescriptPath, treeRoot, outPath] = process.argv.slice(2);
if (!outPath)
  throw new Error(
    "usage: bridge-closure.mjs <typescript.js> <bridge tree> <out list>",
  );
const ts = (await import(pathToFileURL(typescriptPath).href)).default;

function exportTargets(exportsField) {
  if (typeof exportsField === "string") return [exportsField];
  if (exportsField && typeof exportsField === "object")
    return Object.values(exportsField).flatMap(exportTargets);
  throw new Error("package.json exports must hold only strings and objects");
}

async function isFile(path) {
  return (await stat(path).catch(() => null))?.isFile() ?? false;
}

// Every file Bun could load for a specifier; a `package.json` counts because
// Bun follows its `main` in an imported directory.
const LOADABLE = [
  ".ts",
  ".tsx",
  ".mts",
  ".cts",
  ".js",
  ".jsx",
  ".mjs",
  ".cjs",
  ".json",
];

// Specifiers write `.js` for the `.ts` file beside them. Refuses a specifier
// that could load more than one file: Bun's order and this resolver's may
// differ, so the closure could list a decoy while Bun loads the other file.
async function resolveRelative(from, specifier) {
  const base = resolve(dirname(from), specifier);
  if (await isFile(base)) return base;
  const stems = new Set([base.replace(/\.js$/, ""), base, join(base, "index")]);
  const loadable = [...stems].flatMap((stem) =>
    LOADABLE.map((ext) => stem + ext),
  );
  loadable.push(join(base, "package.json"));
  const found = [];
  for (const candidate of new Set(loadable))
    if (await isFile(candidate)) found.push(candidate);
  const where = relative(treeRoot, from);
  if (found.length === 1 && found[0].endsWith(".ts")) return found[0];
  if (found.length > 1)
    throw new Error(
      `${where}: ${specifier} could load ${found.map((file) => relative(treeRoot, file)).join(", ")}`,
    );
  throw new Error(`${where}: cannot resolve ${specifier} to a file`);
}

function importSpecifiers(path, text) {
  const specifiers = [];
  const visit = (node) => {
    if (
      (ts.isImportDeclaration(node) || ts.isExportDeclaration(node)) &&
      node.moduleSpecifier
    )
      specifiers.push(node.moduleSpecifier.text);
    if (
      ts.isImportEqualsDeclaration(node) &&
      ts.isExternalModuleReference(node.moduleReference) &&
      ts.isStringLiteralLike(node.moduleReference.expression)
    )
      specifiers.push(node.moduleReference.expression.text);
    const loader = !ts.isCallExpression(node)
      ? null
      : node.expression.kind === ts.SyntaxKind.ImportKeyword
        ? "dynamic import"
        : ts.isIdentifier(node.expression) && node.expression.text === "require"
          ? "require"
          : null;
    if (loader) {
      const [argument] = node.arguments;
      if (!argument || !ts.isStringLiteralLike(argument))
        throw new Error(
          `${relative(treeRoot, path)}: ${loader} with a non-literal specifier`,
        );
      specifiers.push(argument.text);
    }
    // A loader reached any other way, `(require)("./x")` or `module.require`,
    // would hide its file from the closure, so only a direct call passes.
    if (
      ts.isIdentifier(node) &&
      node.text === "require" &&
      !(ts.isCallExpression(node.parent) && node.parent.expression === node)
    )
      throw new Error(
        `${relative(treeRoot, path)}: require used other than as a direct call`,
      );
    ts.forEachChild(node, visit);
  };
  visit(ts.createSourceFile(path, text, ts.ScriptTarget.Latest, true));
  return specifiers;
}

// The worker entry, read from the packager's syntax tree: running the packager
// would execute bridge code. The packager's own imports are build-time code
// and are not roots. This trusts the pinned packager to build the entry it
// declares; one whose executed code writes a different worker goes unseen.
async function workerEntry() {
  const packager = join(treeRoot, "scripts", "package.ts");
  const shapeError = new Error(
    `${relative(treeRoot, packager)}: buildWorkerBundle must pass Bun.build one entrypoint, join(import.meta.dir, "<string literal>")`,
  );
  const text = await readFile(packager, "utf8").catch(() => {
    throw shapeError;
  });
  const source = ts.createSourceFile(
    packager,
    text,
    ts.ScriptTarget.Latest,
    true,
  );
  const argumentsOf = (node, callee) =>
    ts.isCallExpression(node) && node.expression.getText(source) === callee
      ? node.arguments
      : undefined;
  const builds = [];
  const visit = (node) => {
    if (argumentsOf(node, "Bun.build")) builds.push(node);
    ts.forEachChild(node, visit);
  };
  source.statements
    .filter(
      (node) =>
        ts.isFunctionDeclaration(node) &&
        node.name?.text === "buildWorkerBundle",
    )
    .forEach(visit);
  const [options] = builds.length === 1 ? builds[0].arguments : [];
  // A spread, a computed key or a second `entrypoints` can override the one
  // read here, so any of them refuses the options.
  const properties =
    options && ts.isObjectLiteralExpression(options) ? options.properties : [];
  const plain = properties.every(
    (property) =>
      ts.isPropertyAssignment(property) &&
      !ts.isComputedPropertyName(property.name),
  );
  const entrypointsProperties = properties.filter(
    (property) => property.name?.text === "entrypoints",
  );
  const entrypoints =
    plain && entrypointsProperties.length === 1
      ? entrypointsProperties[0].initializer
      : undefined;
  const [entry, ...otherEntries] =
    entrypoints && ts.isArrayLiteralExpression(entrypoints)
      ? entrypoints.elements
      : [];
  const [directory, path, ...rest] =
    (!otherEntries.length && entry && argumentsOf(entry, "join")) || [];
  if (
    directory?.getText(source) !== "import.meta.dir" ||
    !path ||
    !ts.isStringLiteralLike(path) ||
    rest.length
  )
    throw shapeError;
  return resolveRelative(packager, path.text);
}

const closure = new Set();
// JavaScript and TypeScript modules (.js .mjs .cjs .jsx .ts .mts .cts .tsx);
// any other reachable file, such as JSON, is listed but has no imports.
const MODULE_SOURCE = /\.[cm]?[jt]sx?$/;

// Adds the transitive relative imports of `roots` to `closure`.
async function walk(roots) {
  const pending = [...roots];
  while (pending.length) {
    const path = pending.pop();
    if (closure.has(path)) continue;
    closure.add(path);
    if (path.endsWith(".json")) continue;
    // A native addon or other binary runs code neither scanner reads.
    if (!MODULE_SOURCE.test(path))
      throw new Error(
        `${relative(treeRoot, path)}: not a JavaScript, TypeScript or JSON module`,
      );
    const text = await readFile(path, "utf8");
    for (const specifier of importSpecifiers(path, text)) {
      if (specifier.startsWith("#"))
        throw new Error(
          `${relative(treeRoot, path)}: subpath import ${specifier} is not followed`,
        );
      if (specifier.startsWith("."))
        pending.push(await resolveRelative(path, specifier));
    }
  }
}

const manifest = JSON.parse(await readFile(join(treeRoot, "package.json")));
const exportRoots = exportTargets(manifest.exports).map((target) =>
  resolveRelative(join(treeRoot, "package.json"), target),
);
await walk(await Promise.all(exportRoots));
await walk([await workerEntry()]);

const files = [...closure].map((path) => relative(treeRoot, path)).sort();
// The list is one path per line, so a control character would split a path
// into decoy records that the copy and scan.mjs then read.
const framed = files.find((file) =>
  [...file].some((char) => char.charCodeAt(0) < 0x20),
);
if (framed !== undefined)
  throw new Error(
    `${JSON.stringify(framed)}: a file name holds a control character`,
  );
await writeFile(outPath, files.map((file) => `${file}\n`).join(""));
