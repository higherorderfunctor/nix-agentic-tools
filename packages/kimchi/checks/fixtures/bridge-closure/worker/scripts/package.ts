import { join } from "node:path";
import { writeAssets } from "./gen-assets.ts";

export async function buildBundle() {
  await Bun.build({
    entrypoints: [join(import.meta.dir, "../src/cli.ts")],
    target: "bun",
  });
}

export async function buildWorkerBundle() {
  await Bun.build({
    entrypoints: [join(import.meta.dir, "../src/worker/main.ts")],
    target: "bun",
  });
}
