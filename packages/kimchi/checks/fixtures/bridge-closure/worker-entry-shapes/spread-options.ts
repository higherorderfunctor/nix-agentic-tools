import { join } from "node:path";

export async function buildWorkerBundle(options: object) {
  await Bun.build({
    entrypoints: [join(import.meta.dir, "../src/worker/main.ts")],
    ...options,
  });
}
