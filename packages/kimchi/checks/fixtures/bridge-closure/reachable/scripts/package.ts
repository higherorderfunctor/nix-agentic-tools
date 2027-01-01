import { join } from "node:path";

export async function buildWorkerBundle() {
  await Bun.build({
    entrypoints: [join(import.meta.dir, "../src/reconcile/index.ts")],
  });
}
