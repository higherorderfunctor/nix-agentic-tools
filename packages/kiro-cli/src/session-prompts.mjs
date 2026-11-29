import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { fillPlaceholders, repoRoot, worktreeBase } from "./repo-root.mjs";

// Applies checkout-dependent prompt edits for one session.
// `lib/kiro-bundle-patch.py` installs this module beside the KAS bundle with
// `prompt-fragments.json` (`{ key: [fragment, ...] }`) and calls
// it where Kiro reads the three workflow prompts, before Kiro renders them. The
// fill is per call, from the session's own directory, so no checkout is
// remembered across sessions. Literal consumer edits were applied at build time.
const fragments = new Map(
  Object.entries(
    JSON.parse(
      readFileSync(new URL("./prompt-fragments.json", import.meta.url), "utf8"),
    ),
  ),
);

// Render the resolved path as one Markdown code span, even with literal backticks.
function worktreeLocation(location, root) {
  const path = resolve(
    root.primary,
    fillPlaceholders(location, root),
    "<name>",
  );
  if (/[\r\n]/.test(path))
    throw new Error("worktree location contains a newline");
  const fence = "`".repeat(
    1 + Math.max(0, ...Array.from(path.matchAll(/`+/g), ([run]) => run.length)),
  );
  return `${fence}${path}${fence}`;
}

// The prompt with each fragment's original swapped for its filled replacement.
// A session without a repository root keeps the original text for every
// fragment. Fragments are located first and spliced from the end, so a
// replacement is never searched for the next original.
export async function fillPrompt(key, text, cwd, templated = false) {
  const entries = fragments.get(key) ?? [];
  const root = cwd && entries.length ? await repoRoot(cwd) : undefined;
  if (!root) return text;
  const spans = entries
    .map((fragment) => ({
      ...fragment,
      at: text.indexOf(fragment.original),
    }))
    .filter(({ original, at }) => at >= 0 && at === text.lastIndexOf(original))
    .sort((a, b) => b.at - a.at);
  for (const { original, kind, mode, location, replace, at } of spans) {
    let replacement;
    if (kind === "worktree-base") {
      const { oid, reason } = await worktreeBase(cwd, mode).catch((error) => ({
        reason: error.killed
          ? "the Git lookup timed out"
          : "the Git lookup failed",
      }));
      // Retain the pinned sentence's trigger and brief instruction through its colon.
      const instruction = original.slice(0, original.indexOf(":") + 1);
      replacement =
        instruction +
        (oid
          ? ` commit \`${oid}\`.`
          : ` no base is available. Do not create a worktree this session: ${reason}.`);
    } else if (kind === "worktree-location") {
      replacement = worktreeLocation(location, root);
    } else {
      replacement = fillPlaceholders(replace, root, templated);
    }
    text = text.slice(0, at) + replacement + text.slice(at + original.length);
  }
  return text;
}

// An agent definition whose prompt is filled for the session behind `context`
// (Kiro's `subagentPrompt` argument, which names the session workspace). Kiro
// then renders the prompt as a template only when the agent supports it.
export async function fillAgentDefinition(definition, context) {
  if (!fragments.has(definition.id)) return definition;
  const cwd = context.defaultPromptWorkspace().listWorkspaceFolders().folders[0]
    ?.uri.fsPath;
  const templated = Boolean(
    definition.supportsTemplating && context.promptContext,
  );
  const prompt = await fillPrompt(
    definition.id,
    definition.prompt,
    cwd,
    templated,
  );
  return { ...definition, prompt };
}
