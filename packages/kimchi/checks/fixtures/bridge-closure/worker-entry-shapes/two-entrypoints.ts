import { join } from "node:path";

export async function buildWorkerBundle() {
  await Bun.build({
    entrypoints: [
      join(import.meta.dir, "../src/worker/main.ts"),
      join(import.meta.dir, "../src/worker/extra.ts"),
    ],
  });
}
