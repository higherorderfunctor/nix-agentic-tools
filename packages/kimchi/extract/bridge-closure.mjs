#!/usr/bin/env node

// Lists the files of the kimchi-bridge tree that Kimchi can load: the
// transitive relative imports of the entry points its package.json `exports`
// names. The bridge also ships a CLI, gateway and updater that Kimchi never
// imports, so scanning the whole tree would report their environment reads
// and hosts as Kimchi's.
//
// Usage: bridge-closure.mjs <typescript.js> <bridge tree> <out list>
// Output: one tree-relative path per line, sorted. Callers: package.nix, which
// copies those files for the CodeQL database, and scan.mjs, which scans them.
// A relative import that resolves to no file, or a dynamic import whose
// specifier is not a literal, fails: either would leave the closure unknown.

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

// Specifiers write `.js` for the `.ts` file beside them.
async function resolveRelative(from, specifier) {
  const base = resolve(dirname(from), specifier);
  const stem = base.replace(/\.js$/, "");
  const candidates = [base, `${stem}.ts`, `${base}.ts`, join(base, "index.ts")];
  for (const candidate of candidates)
    if (await isFile(candidate)) return candidate;
  throw new Error(
    `${relative(treeRoot, from)}: cannot resolve ${specifier} to a file`,
  );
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
      ts.isCallExpression(node) &&
      node.expression.kind === ts.SyntaxKind.ImportKeyword
    ) {
      const [argument] = node.arguments;
      if (!argument || !ts.isStringLiteralLike(argument))
        throw new Error(
          `${relative(treeRoot, path)}: dynamic import with a non-literal specifier`,
        );
      specifiers.push(argument.text);
    }
    ts.forEachChild(node, visit);
  };
  visit(ts.createSourceFile(path, text, ts.ScriptTarget.Latest, true));
  return specifiers;
}

const manifest = JSON.parse(await readFile(join(treeRoot, "package.json")));
const pending = await Promise.all(
  exportTargets(manifest.exports).map((target) =>
    resolveRelative(join(treeRoot, "package.json"), target),
  ),
);
const closure = new Set();
while (pending.length) {
  const path = pending.pop();
  if (closure.has(path)) continue;
  closure.add(path);
  if (!/\.tsx?$/.test(path)) continue;
  for (const specifier of importSpecifiers(path, await readFile(path, "utf8")))
    if (specifier.startsWith("."))
      pending.push(await resolveRelative(path, specifier));
}

const files = [...closure].map((path) => relative(treeRoot, path)).sort();
await writeFile(outPath, files.map((file) => `${file}\n`).join(""));
