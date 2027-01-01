import { join } from "node:path";

export async function buildWorkerBundle() {
  await Bun.build({
    entrypoints: [join(process.cwd(), "../src/worker/main.ts")],
  });
}
