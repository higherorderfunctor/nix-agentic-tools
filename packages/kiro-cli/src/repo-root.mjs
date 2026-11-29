// cspell:ignore superproject
import { execFile } from "node:child_process";
import { realpath } from "node:fs/promises";
import { basename, dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

// Local Git queries for the checkout and base used by `session-prompts.mjs`.
const gitPath = fileURLToPath(new URL("./session-git", import.meta.url));
const exec = promisify(execFile);
const timeout = 10000;
let localEnvNames;
const unsafePathMessage =
  "checkout path contains a line break or control character";

class UnsafeCheckoutPath extends Error {}

// The checkout path is inserted into prompt text verbatim, so it must contain
// no control characters and no Unicode line or paragraph separators.
const lineBreakOrControl = /[\p{Cc}\p{Zl}\p{Zp}]/u;

async function git(directory, ...args) {
  // Git can list these names without opening a repository or reading its config.
  localEnvNames ??= (
    await exec(gitPath, ["rev-parse", "--local-env-vars"], {
      timeout,
    })
  ).stdout
    .trim()
    .split("\n");
  const env = { ...process.env };
  // A parent namespace must not redirect refs in the session's repository.
  for (const name of [...localEnvNames, "GIT_NAMESPACE"]) delete env[name];
  const { stdout } = await exec(gitPath, ["-C", directory, ...args], {
    env: { ...env, GIT_NO_LAZY_FETCH: "1", LC_ALL: "C" },
    timeout,
  });
  return stdout.replace(/\n$/, "");
}

const revParse = async (cwd, ...args) =>
  (await git(cwd, "rev-parse", ...args)).split("\n");

// Finds the primary checkout a working directory belongs to, so `{{primary}}`
// and `{{repo}}` in prompt text mean the same thing from the primary checkout
// and from any linked worktree. Input: a directory. Output: `{ primary, repo }`
// or undefined when the directory is not inside one ordinary repository:
// non-git directories, bare repositories, separate Git directories and
// submodules have no primary checkout to name. A line break or control
// character in a checkout path throws "checkout path contains a line break or
// control character". Callers: `session-prompts.mjs`.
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

// A quiet lookup's exit status 1 means no value; other Git errors still fail.
function gitOptional(cwd, ...args) {
  return git(cwd, ...args).catch((error) => {
    if (error.code !== 1) throw error;
  });
}

// The remote names its default branch, and a reason reaches prompt text, so a
// reason never repeats that name.
const remoteDefaultLabel = "the remote default branch";
// Every unresolved-base reason. `label` is fixed text chosen by the caller,
// never a name Git or the remote supplies.
const unresolved = (label) => ({
  reason: `${label} does not resolve to a local commit`,
});

// Resolve the session directory's base for the given mode, without fetching.
// Returns a local `{ oid }` or `{ reason }` for an unresolvable ref.
export async function worktreeBase(cwd, mode) {
  if (mode !== "upstream" && mode !== "remote-default")
    return { reason: "unknown worktree base mode" };
  const head = await gitOptional(cwd, "symbolic-ref", "-q", "HEAD");
  const branch = head?.match(/^refs\/heads\/(.+)$/)?.[1];
  const config = (key) =>
    branch && gitOptional(cwd, "config", "--get", `branch.${branch}.${key}`);
  let ref = "HEAD";
  let target;
  if (mode === "remote-default") {
    const configured = await config("remote");
    const remotes = (await git(cwd, "remote")).split("\n");
    if (configured && configured !== "." && !remotes.includes(configured))
      return { reason: "the configured branch remote does not exist" };
    const fallback = remotes.includes("origin")
      ? "origin"
      : remotes.length === 1 && remotes[0];
    const remote = configured && configured !== "." ? configured : fallback;
    if (!remote)
      return { reason: "no remote can be selected for remote-default" };
    ref = await gitOptional(
      cwd,
      "symbolic-ref",
      "-q",
      `refs/remotes/${remote}/HEAD`,
    );
    if (!ref) return { reason: "missing local symbolic remote HEAD" };
    // Resolving the name with rev-parse would guess another ref (a same-named
    // tag) for a dangling target, so read the exact ref's object once and peel
    // that object instead of the name.
    const exact = (
      await git(cwd, "for-each-ref", "--format=%(refname) %(objectname)", ref)
    )
      .split("\n")
      .find((line) => line.startsWith(`${ref} `));
    if (!exact) return unresolved(remoteDefaultLabel);
    target = exact.slice(ref.length + 1);
  } else if ((await config("merge")) !== undefined) ref = "@{upstream}";
  const oid = await gitOptional(
    cwd,
    "rev-parse",
    "-q",
    "--verify",
    `${target ?? ref}^{commit}`,
  );
  if (oid) return { oid };
  return unresolved(mode === "remote-default" ? remoteDefaultLabel : ref);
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
