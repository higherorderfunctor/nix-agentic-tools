"""Compile named edits to Kiro's workflow prompts and splice them into the KAS bundle.

Input: the bundle, the extractor's text-mode facts (`extract/prompts.mjs`, run once on
the ORIGINAL bytes), the selected tweak names, and optionally a consumer's `prompts`
entries (`{key: {target, match, replace}}`, edit id `prompts.<key>`). Output: the bundle with each
edited prompt's literal replaced, and optionally the three original prompts as
plain text files. `lib/kas.nix` calls it at build time.

An edit selects text in ONE prompt's decoded body, so equal text in another
prompt never satisfies it. Every edit is validated first (one non-empty match, no
digest drift, no two edits intersecting); any failure refuses the whole build and
names the edits, never the vendor text. An edited prompt's whole literal is then
rewritten as a double-quoted JSON string, which JavaScript reads as the same
value; unedited prompts and every byte outside the literals stay as they were.

A replacement that names `{{primary}}` or `{{repo}}` cannot be settled at build
time, because those come from each session's checkout. Its edit is validated like
the rest, but instead of being spliced it becomes a fragment in
`prompt-fragments.json`, as do the tagged worktree setup edits. The two prompt
readers call `src/session-prompts.mjs` to apply these edits before rendering.
"""

import argparse
from dataclasses import dataclass, replace
import hashlib
import itertools
import json
from pathlib import Path
import re
import shutil
import sys

CREATOR = "agents.workflow.creator"
ORCHESTRATION = "workflow.orchestration"
PLACEHOLDER = re.compile(r"\{\{(?:primary|repo)\}\}")
def install_runtime(bundle, src, destination, entry, bindings, dependencies=()):
    """Install a runtime module and import it immediately after the shebang."""
    for module in (*dependencies, entry):
        shutil.copy(src / module, destination.parent / module)
    top = bundle.index(b"\n") + 1 if bundle.startswith(b"#!") else 0
    return bundle[:top] + f'import{bindings}from"./{entry}";\n'.encode() + bundle[top:]



@dataclass(frozen=True)
class Edit:
    """Replace the one `match` in `leaf`, or with `until` the text from `match` through `until`.

    A span edit pins the SHA-256 of the whole selected text, so vendor wording
    changing inside two short anchors still refuses the build.
    """

    id: str
    leaf: str
    match: str
    replace: str
    until: str = ""
    sha256: str = ""
    session_kind: str = ""

    def __post_init__(self):
        if bool(self.until or self.session_kind == "worktree-base") != bool(self.sha256):
            raise ValueError(f"{self.id}: until and sha256 must be supplied together")

    @property
    def per_session(self):
        """True when the replacement can only be completed from a session's checkout."""
        return bool(self.session_kind) or PLACEHOLDER.search(self.replace) is not None


GATE_FILE = "/repo/.agents/tasks/fix-throttle/review.json"
RELATIVE_GATE_FILE = ".agents/tasks/fix-throttle/review.json"
# The creator's worked example names its gate file at each site; the tweak moves
# all four so the example obeys the rule above it.
GATE_SITES = {
    "artifact-map": '"artifacts": { "review": "%s" }',
    "exists-sentence": "If %s exists",
    "stop-condition": '"stopCondition": { "fileCheck": { "path": "%s"',
    "then-sentence": "then %s as",
}
# Our authored text; the stop-condition file is the one path that stays relative.
RELATIVE_PARAGRAPH = (
    "5. **Every path in a step prompt is absolute, except the stop-condition file.** "
    "Step agents run in the parent session's workspace, not in a worktree, so write every other file a step "
    "reads, writes, or commits as a literal absolute path, and tell worktree steps to use "
    "`git -C <absolute worktree>`. The file a `stopCondition` or `completion` checks is written by the step "
    "and checked by `fileCheck.path` at the same relative path: a plain path relative to the workflow "
    "workspace root (e.g. `.agents/tasks/review.json`), without templates or an absolute worktree prefix. "
    "Step agents' cwd is that root, so the writing step and the check agree. "
    "A `fileCheck.path` that never resolves spins the loop to `maxIterations`."
)
# Built-in edits keyed by their `ai.kiro.cli.tweaks` option name; each id is `<tweak>.<edit>`.
TWEAKS = {
    name: tuple(replace(edit, id=f"{name}.{edit.id}") for edit in sorted(edits, key=lambda edit: edit.id))
    for name, edits in {
        "relativeFileCheckPaths": (
            Edit(
                "gate-sentence",
                CREATOR,
                "names the gate file's absolute path in its prompt",
                "names the gate file's workspace-relative path, the one `fileCheck.path` checks, in its prompt",
            ),
            Edit(
                "paragraph",
                CREATOR,
                "5. **Every path is absolute**",
                RELATIVE_PARAGRAPH,
                until="Tell worktree steps to use `git -C <absolute worktree>`.",
                sha256="c4db123d14e3eeb577edcc007c45d69fcc04ecd225534abd119db4b6ce703719",
            ),
            *(
                Edit(name, CREATOR, site % GATE_FILE, site % RELATIVE_GATE_FILE)
                for name, site in GATE_SITES.items()
            ),
        ),
    }.items()
}

WORKTREE_PATH = "`.worktrees/<name>`"


def worktree_edits(text, base, location):
    """Select only the base sentence and location in the pinned setup paragraph."""
    if base not in ("upstream", "remote-default") or not isinstance(location, str) or not location:
        raise ValueError("worktrees requires base (upstream or remote-default) and a nonempty location")
    paragraphs = [p for p in text.split("\n\n") if WORKTREE_PATH in p]
    if len(paragraphs) != 1:
        raise ValueError("worktrees: expected one orchestration paragraph with a worktree location")
    sentence, stop, _ = paragraphs[0].partition(". ")
    return [
        Edit("worktrees.base", ORCHESTRATION, sentence + stop[:1], base,
             sha256="642b3b6cc37b1e8bc3bc4eaea889e9ddf7c21b90e2c2390e9764f355ea55257d", session_kind="worktree-base"),
        Edit("worktrees.location", ORCHESTRATION, WORKTREE_PATH, location, session_kind="worktree-location"),
    ]


def occurrences(text, needle):
    """Start offsets of every occurrence of a non-empty needle, overlapping ones included."""
    found, at = [], text.find(needle) if needle else -1
    while at >= 0:
        found.append(at)
        at = text.find(needle, at + 1)
    return found


class SelectionError(ValueError):
    pass


def select(edit, text) -> tuple[int, int]:
    """Return the edit's (start, end) in the decoded text, or raise an error naming the edit."""
    def miscount(what, found):
        return SelectionError(f"{edit.id}: expected exactly one {what} in {edit.leaf}, found {found}")

    starts = occurrences(text, edit.match)
    if len(starts) != 1:
        raise miscount("match", len(starts))
    start = starts[0]
    end = start + len(edit.match)
    if edit.until:
        ends = occurrences(text, edit.until)
        if len(ends) != 1:
            raise miscount("end anchor", len(ends))
        if ends[0] < end:
            raise SelectionError(f"{edit.id}: the end anchor does not follow the match")
        end = ends[0] + len(edit.until)
    if edit.sha256 and hashlib.sha256(text[start:end].encode()).hexdigest() != edit.sha256:
        raise SelectionError(f"{edit.id}: the selected text differs from its pinned digest")
    return start, end


@dataclass(frozen=True)
class PromptLeaf:
    end: int
    kind: str
    start: int
    text: str


@dataclass(frozen=True)
class AgentLeaf(PromptLeaf):
    agentId: str


def prompt_leaves(tree) -> dict[str, PromptLeaf]:
    """Index the extractor's text-mode records by their dotted paths."""
    leaves = {}

    def visit(node, path):
        name = ".".join(path) or "<root>"
        if not isinstance(node, dict) or not node:
            raise ValueError(f"leaf {name}: expected text-mode prompt facts")
        if any(key in node for key in PromptLeaf.__annotations__):
            for key, typ in PromptLeaf.__annotations__.items():
                if type(node.get(key)) is not typ:
                    raise ValueError(f"leaf {name}: missing or invalid {key}")
            if not path:
                raise ValueError("expected nested text-mode prompt facts")
            fields = {key: node[key] for key in PromptLeaf.__annotations__}
            leaves[name] = AgentLeaf(**fields, agentId=node["agentId"]) if isinstance(node.get("agentId"), str) else PromptLeaf(**fields)
        else:
            for key, child in node.items():
                if not key.isidentifier():
                    raise ValueError("invalid prompt fact key")
                visit(child, (*path, key))

    visit(tree, ())
    return leaves


def patch(bundle, facts, edits):
    """Return (patched bytes, []) or (None, errors); validation completes before any splice."""
    errors = []
    for name, fact in facts.items():
        literal = bundle[fact.start : fact.end]
        quotes = {"StringLiteral": (b'"', b"'"), "NoSubstitutionTemplateLiteral": (b"`",)}.get(fact.kind, ())
        if not 0 <= fact.start < fact.end - 1 < len(bundle) or literal[:1] not in quotes or literal[-1:] != literal[:1]:
            errors.append(f"leaf {name}: the extracted fact does not match the bundle")
    for (a, left), (b, right) in itertools.combinations(facts.items(), 2):
        if left.start < right.end and right.start < left.end:
            errors.append(f"leaves {a} and {b}: literal spans overlap")
    if errors:
        return None, errors
    ids = [edit.id for edit in edits]
    errors += [f"{name}: named by more than one edit" for name in sorted(set(ids)) if ids.count(name) > 1]
    chosen = []
    for edit in edits:
        fact = facts.get(edit.leaf)
        if fact is None:
            errors.append(f"{edit.id}: unknown leaf {edit.leaf}")
            continue
        try:
            chosen.append((edit, *select(edit, fact.text)))
        except SelectionError as exc:
            errors.append(str(exc))
    for (a, a_start, a_end), (b, b_start, b_end) in itertools.combinations(chosen, 2):
        if a.leaf == b.leaf and a_start < b_end and b_start < a_end:
            errors.append(f"{a.id} and {b.id}: selections intersect in {a.leaf}")
    texts = {}
    for edit, start, end in sorted(chosen, key=lambda item: item[1], reverse=True):
        if not edit.per_session:
            text = texts.get(edit.leaf, facts[edit.leaf].text)
            texts[edit.leaf] = text[:start] + edit.replace + text[end:]
    sessions = {}
    for edit, start, end in chosen:
        if edit.per_session:
            original = facts[edit.leaf].text
            sessions.setdefault(edit.leaf, []).append((edit, original[start:end]))
    for leaf, selections in sessions.items():
        errors += session_refusals(leaf, selections, texts.get(leaf, facts[leaf].text))
    if errors:
        return None, errors
    patched = bundle
    for name in sorted(texts, key=lambda name: facts[name].start, reverse=True):
        fact = facts[name]
        patched = patched[: fact.start] + json.dumps(texts[name], ensure_ascii=True).encode() + patched[fact.end :]
    return patched, []


# What JavaScript's `String.prototype.trim` strips; Python's `str.strip()` differs at the margins.
JS_SPACE = "".join(map(chr, (*range(9, 14), 32, 0xA0, 0x1680, *range(0x2000, 0x200B), 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF)))


# Mustache skips JavaScript whitespace after `{{`, so `{{ =<% %>=}}` changes delimiters too.
SET_DELIMITERS = re.compile(r"\{\{[" + re.escape(JS_SPACE) + "]*=")


def session_refusals(leaf, selections, text):
    """Check the reader's literal-edited body and its composition with all session replacements."""
    body = text
    if leaf != ORCHESTRATION:
        end = text.find("\n---", 4)
        if not text.startswith("---\n") or end < 0 or not text.startswith("\n---\n", end):
            return [f"{edit.id}: unsupported front matter in {leaf}; expected a plain YAML block" for edit, _ in selections]
        body = text[end + 5 :].strip(JS_SPACE)
    errors = []
    spans = []
    for edit, selected in selections:
        starts = occurrences(body, selected)
        if len(starts) != 1:
            errors.append(f"{edit.id}: a per-session edit must select text that appears once in what Kiro reads of {leaf} (an agent's trimmed body, after the other edits)")
        else:
            spans.append((starts[0], starts[0] + len(selected), edit.replace))
    filled = body
    for start, end, replacement in sorted(spans, reverse=True):
        filled = filled[:start] + replacement + filled[end:]
    if SET_DELIMITERS.search(body) or SET_DELIMITERS.search(filled):
        errors.extend(f"{edit.id}: a {{{{primary}}}} or {{{{repo}}}} entry cannot share its reader text with a change to Mustache delimiters ({{{{=)" for edit, _ in selections)
    return errors


def session_fragments(facts, edits):
    """`{reader key: [named fragments, ...]}` for the per-session edits `patch` validated."""
    table = {}
    for edit in sorted((edit for edit in edits if edit.per_session), key=lambda edit: edit.id):
        start, end = select(edit, facts[edit.leaf].text)
        leaf = facts[edit.leaf]
        if edit.leaf != ORCHESTRATION and not isinstance(leaf, AgentLeaf):
            raise ValueError(f"{edit.id}: missing registered agent id for {edit.leaf}")
        kind = edit.session_kind or "prompt"
        field = {"prompt": "replace", "worktree-base": "mode", "worktree-location": "location"}[kind]
        fragment = {"original": leaf.text[start:end], "kind": kind, field: edit.replace}
        table.setdefault(leaf.agentId if isinstance(leaf, AgentLeaf) else edit.leaf, []).append(fragment)
    return table


def once(bundle, pattern, what):
    """The only match of `pattern` in the bundle; a Kiro release that moved it refuses the build."""
    found = list(re.finditer(pattern, bundle))
    if len(found) != 1:
        raise ValueError(f"expected exactly one {what} in the bundle, found {len(found)}")
    return found[0]


def body_end(bundle, start):
    """The offset of the brace closing the block whose `{` ends just before `start`.

    Braces inside string and template literals do not count. Regular
    expression literals are not parsed: one holding a brace or quote can
    misplace the end, so a helper that gains one needs this scanner revisited.
    """
    depth, quote, templates, i = 1, None, [], start
    while i < len(bundle):
        c = bundle[i:i + 1]
        if quote:
            if c == b"\\":
                i += 1
            elif c == quote:
                quote = None
            elif quote == b"`" and bundle[i:i + 2] == b"${":
                templates.append(depth)
                depth, quote, i = depth + 1, None, i + 1
        elif c in (b'"', b"'", b"`"):
            quote = c
        elif c == b"{":
            depth += 1
        elif c == b"}":
            depth -= 1
            if templates and depth == templates[-1]:
                templates.pop()
                quote = b"`"
            elif depth == 0:
                return i
        i += 1
    raise ValueError("a block is not closed in the bundle")


def hook_readers(bundle, orchestration_binding, table):
    """Route the readers of the prompts through `src/session-prompts.mjs`; return the new bundle.

    Agent prompts are read by Kiro's `subagentPrompt`, which the session and the
    subagent paths both call with the session's workspace. The orchestration
    steering is read where the conversation's blocks are assembled
    (`assembleSteeringBlocks`, made async for the fill and awaited by its one
    caller in `createDefinitionForMode`), with the session state in hand.
    Variable names are minified and change per release; the registered
    function, method and field names do not, so they locate the sites.
    """
    splices = []
    if any(key != ORCHESTRATION for key in table):
        registered = once(bundle, rb'[\w$]+\(([\w$]+),"subagentPrompt"\)', "subagentPrompt registration")
        header = once(bundle, rb"async function " + re.escape(registered[1]) + rb"\(([\w$]+),[\w$]+,([\w$]+)\)\{", "subagentPrompt function")
        calls = list(re.finditer(rb"await " + re.escape(registered[1]) + rb"\(", bundle))
        context = rb"[\w$]+,(?:[\w$]+|void 0),\{registry:[\w$.]+,defaultPromptWorkspace:[\w$]+\(\(\)=>[\w$]+\.workspace\b"
        if len(calls) != 2 or not all(re.match(context, bundle[call.end():call.end() + 256]) for call in calls):
            raise ValueError("subagentPrompt callers do not supply defaultPromptWorkspace")
        once(bundle, rb"\.listWorkspaceFolders\(\)\.folders\[0\]\?\.uri\.fsPath", "workspace folder path read")
        splices.append((header.end(), header.end(), b"%s=await __kiroFillAgent(%s,%s);" % (header[1], header[1], header[2])))
    if ORCHESTRATION in table:
        site = once(bundle, rb"\{text:" + re.escape(orchestration_binding) + rb',kind:"kiro"\}', "orchestration steering block")
        helper = once(bundle, rb"\}assembleSteeringBlocks\(([\w$]+),[\w$]+,[\w$]+\)\{", "assembleSteeringBlocks definition")
        if not helper.end() <= site.start() < body_end(bundle, helper.end()):
            raise ValueError("the orchestration steering block is not inside assembleSteeringBlocks")
        method = once(bundle, rb"async createDefinitionForMode\(([\w$]+)[,)]", "createDefinitionForMode")
        # Every call counts, whatever its receiver or first argument.
        use = once(bundle, rb"\.assembleSteeringBlocks\(", "assembleSteeringBlocks call")
        if not re.search(rb"(?<![\w$.])this$", bundle[max(0, use.start() - 5):use.start()]):
            raise ValueError("assembleSteeringBlocks is not called on this")
        if not 0 < use.start() - method.end() < 2048:
            raise ValueError("assembleSteeringBlocks is not called inside createDefinitionForMode")
        argument = re.match(rb"([\w$]+),", bundle[use.end():use.end() + 256])
        if not argument or argument[1] != method[1]:
            raise ValueError("assembleSteeringBlocks is not called with the session createDefinitionForMode receives")
        call = once(bundle, rb"this\.turnDefinitions\.createDefinitionForMode\(([\w$]+),", "createDefinitionForMode call")
        caller = once(bundle, rb"async runAdmittedPrompt\([\w$]+,[\w$]+,([\w$]+),", "runAdmittedPrompt caller")
        if caller[1] != call[1] or not re.search(rb"(?<![\w$.])" + re.escape(call[1]) + rb"\.workspacePaths\.length\b", bundle[caller.end():call.start()]):
            raise ValueError("createDefinitionForMode caller does not supply a session with workspacePaths")
        code = b'{text:await __kiroFillPrompt("%s",%s,%s.workspacePaths[0]),kind:"kiro"}'
        splices.append((site.start(), site.end(), code % (ORCHESTRATION.encode(), orchestration_binding, helper[1])))
        # The fill is async, so the helper becomes async and its one caller awaits it.
        splices.append((helper.start() + 1, helper.start() + 1, b"async "))
        receiver = use.start() - len(b"this")  # the guard above pins the receiver to `this`
        splices.append((receiver, receiver, b"await "))
    for start, end, code in sorted(splices, reverse=True):
        bundle = bundle[:start] + code + bundle[end:]
    return bundle


def binding_name(bundle, fact):
    """The variable a leaf's literal is assigned to, read from the bytes before it."""
    return once(bundle[max(0, fact.start - 64) : fact.start], rb"([\w$]+)=$", "assignment of a prompt literal")[1]


def export_leaves(facts, directory):
    """Write each original prompt, unescaped, to `<directory>/<leaf>.txt`."""
    directory.mkdir(parents=True, exist_ok=True)
    for name, fact in facts.items():
        (directory / f"{name}.txt").write_text(fact.text, encoding="utf-8")


def custom_edit(key, entry):
    """Parse one public manifest entry without exposing its text in diagnostics."""
    fields = {"match", "replace", "target"}
    if not isinstance(entry, dict) or entry.keys() != fields or not all(isinstance(value, str) for value in entry.values()):
        raise ValueError(f"prompts.{key}: expected string fields match, replace, target")
    return Edit(f"prompts.{key}", entry["target"], entry["match"], entry["replace"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("facts", type=Path, help="text-mode output of extract/prompts.mjs for the source")
    parser.add_argument("destination", type=Path)
    parser.add_argument("--export-leaves", type=Path, help="directory for the original prompts as text")
    parser.add_argument("--prompts", type=Path, help="JSON object of consumer edits: {key: {target, match, replace}}")
    parser.add_argument("--replace", action="append", choices=TWEAKS, default=[])
    parser.add_argument("--session-fill", type=Path, help="directory of the session fill modules, installed beside the destination when an entry needs them")
    parser.add_argument("--roots-runtime", type=Path, help="directory containing the configured-roots runtime")
    parser.add_argument("--worktrees", type=Path, help="JSON worktree setup selection with base and location")
    args = parser.parse_args()
    names = sorted(set(args.replace))
    try:
        facts = prompt_leaves(json.loads(args.facts.read_text(encoding="utf-8")))
        entries = json.loads(args.prompts.read_text(encoding="utf-8")) if args.prompts else {}
        if not isinstance(entries, dict):
            raise ValueError("--prompts: expected a manifest object")
        custom, field_errors = [], []
        for key, entry in sorted(entries.items()):
            try:
                custom.append(custom_edit(key, entry))
            except ValueError as exc:
                field_errors.append(str(exc))
        source = args.source.read_bytes()
        edits = [edit for name in names for edit in TWEAKS[name]] + custom
        if args.worktrees:
            selection = json.loads(args.worktrees.read_text(encoding="utf-8"))
            edits += worktree_edits(facts[ORCHESTRATION].text, **selection)
        result, errors = patch(source, facts, edits)
        errors = field_errors + errors
        table = {} if errors else session_fragments(facts, edits)
        if table and args.session_fill is None:
            errors.append("--session-fill is required for per-session edits")
        for error in errors:
            print(f"FAIL: kiro-bundle-patch: {error}", file=sys.stderr)
        if errors:
            return 1
        if args.export_leaves:
            export_leaves(facts, args.export_leaves)
        if table:
            binding = binding_name(source, facts[ORCHESTRATION]) if ORCHESTRATION in table else None
            result = hook_readers(result, binding, table)
            git = shutil.which("git")
            if not git:
                raise ValueError("session prompt fill requires git")
            (args.destination.parent / "session-git").symlink_to(Path(git).resolve())
            result = install_runtime(result, args.session_fill, args.destination, "session-prompts.mjs", "{fillAgentDefinition as __kiroFillAgent,fillPrompt as __kiroFillPrompt}", ("repo-root.mjs",))
            (args.destination.parent / "prompt-fragments.json").write_text(json.dumps(table), encoding="utf-8")
        if args.roots_runtime:
            result = install_runtime(result, args.roots_runtime, args.destination, "additional-roots.mjs", "*as __nixRoots ")
        args.destination.write_bytes(result)
    except (KeyError, OSError, TypeError, ValueError) as exc:
        print(f"FAIL: kiro-bundle-patch: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
