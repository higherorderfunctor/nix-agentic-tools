import { join } from "node:path";

export async function buildWorkerBundle() {
  await Bun.build({
    // biome-ignore lint/suspicious/noDuplicateObjectKeys: the closure must refuse a later entrypoints that overrides this one
    entrypoints: [join(import.meta.dir, "../src/worker/main.ts")],
    entrypoints: [join(import.meta.dir, "../src/worker/extra.ts")],
  });
}
