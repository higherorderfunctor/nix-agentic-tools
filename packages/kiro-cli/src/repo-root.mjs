// cspell:ignore superproject
import { execFile } from "node:child_process";
import { realpath } from "node:fs/promises";
import { basename, dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

const gitPath = fileURLToPath(new URL("./session-git", import.meta.url));
const exec = promisify(execFile);
const unsafePathMessage =
  "checkout path contains a line break or control character";

class UnsafeCheckoutPath extends Error {}

// A control character or Unicode line or paragraph separator in the checkout
// path would start a new line inside the prompt text the path is inserted into.
const lineBreakOrControl = /[\p{Cc}\p{Zl}\p{Zp}]/u;

async function revParse(directory, ...args) {
  const env = { ...process.env, LC_ALL: "C" };
  for (const name of ["GIT_COMMON_DIR", "GIT_DIR", "GIT_WORK_TREE"])
    delete env[name];
  const { stdout } = await exec(
    gitPath,
    ["-C", directory, "rev-parse", ...args],
    { env, timeout: 10000 },
  );
  return stdout.replace(/\n$/, "").split("\n");
}

// Finds the primary checkout a working directory belongs to, so `{{primary}}`
// and `{{repo}}` in prompt text mean the same thing from the primary checkout
// and from any linked worktree. Input: a directory. Output: `{ primary, repo }`
// or undefined when the directory is not inside one ordinary repository:
// non-git directories, bare repositories, separate Git directories and
// submodules have no primary checkout to name. A line break or control
// character in a checkout path throws "checkout path contains a line break or
// control character". Caller: `session-prompts.mjs`.
export async function repoRoot(cwd) {
  try {
    const [common, gitDir, top, unexpectedLine] = await revParse(
      cwd,
      "--path-format=absolute",
      "--git-common-dir",
      "--absolute-git-dir",
      "--show-toplevel",
    );
    if (unexpectedLine !== undefined)
      throw new UnsafeCheckoutPath(unsafePathMessage);
    if (basename(common) !== ".git") return undefined;
    const commonDir = await realpath(common);
    const primary = dirname(commonDir);
    if (lineBreakOrControl.test(primary))
      throw new UnsafeCheckoutPath(unsafePathMessage);
    const [primaryTop, unexpectedPrimaryLine] = await revParse(
      primary,
      "--show-toplevel",
      "--show-superproject-working-tree",
    );
    const [realGit, realTop, realPrimaryTop] = await Promise.all(
      [gitDir, top, primaryTop].map((path) => realpath(path)),
    );
    const isPrimary = realGit === commonDir && realTop === primary;
    const isLinked = dirname(realGit) === join(commonDir, "worktrees");
    return unexpectedPrimaryLine === undefined &&
      (isPrimary || isLinked) &&
      realPrimaryTop === primary
      ? { primary, repo: basename(primary) }
      : undefined;
  } catch (error) {
    if (error instanceof UnsafeCheckoutPath || error.path === gitPath)
      throw error;
    return undefined;
  }
}

// Mustache has no escape for `{{`, so each inserted `{` is printed by swapping
// the delimiters around it: `{{=<% %>=}}` then the brace then `<%={{ }}=%>`.
const literalBrace = "{{=<% %>=}}{<%={{ }}=%>";

// One pass over authored text: inserted values are never scanned again. With
// `templated`, values stay literal through Kiro's Mustache render of the text.
export const fillPlaceholders = (text, { primary, repo }, templated = false) =>
  text.replace(/\{\{(primary|repo)\}\}/g, (_, name) => {
    const value = name === "repo" ? repo : primary;
    return templated ? value.replaceAll("{", literalBrace) : value;
  });
