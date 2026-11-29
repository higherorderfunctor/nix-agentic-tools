import fs from "node:fs";
import { createRequire } from "node:module";

// Parse the bundle and TypeScript paths passed to each extractor. A partial
// syntax tree is not evidence about a release, so reject parse errors here.
export function parseBundle(name) {
  const ts = createRequire(import.meta.url)(process.argv[3]);
  const source = fs.readFileSync(process.argv[2], "utf8");
  const file = ts.createSourceFile(
    name,
    source,
    ts.ScriptTarget.Latest,
    true,
    ts.ScriptKind.JS,
  );
  if (file.parseDiagnostics.length)
    throw new Error("kiro-extract: bundle: not valid JavaScript");
  return { file, ts };
}
