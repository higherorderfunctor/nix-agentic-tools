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
"""

import argparse
from dataclasses import dataclass, replace
import hashlib
import itertools
import json
from pathlib import Path
import sys

CREATOR = "agents.workflow.creator"
ORCHESTRATION = "workflow.orchestration"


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

    def __post_init__(self):
        if bool(self.until) != bool(self.sha256):
            raise ValueError(f"{self.id}: until and sha256 must be supplied together")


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
        "stripVendorWorktreeSteering": (
            Edit(
                "worktree-paragraph",
                ORCHESTRATION,
                "When a task should run in a worktree, say so",
                "",
                until="Do not create the worktree yourself.\n\n",
                sha256="79084f434d7078db84ce489c5b06756effd0fffa5014dc8ddbe45e20e64467b6",
            ),
        ),
    }.items()
}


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
    if not edit.until:
        return start, start + len(edit.match)
    ends = occurrences(text, edit.until)
    if len(ends) != 1:
        raise miscount("end anchor", len(ends))
    end = ends[0] + len(edit.until)
    if ends[0] < start + len(edit.match):
        raise SelectionError(f"{edit.id}: the end anchor does not follow the match")
    if hashlib.sha256(text[start:end].encode()).hexdigest() != edit.sha256:
        raise SelectionError(f"{edit.id}: the selected text differs from its pinned digest")
    return start, end


@dataclass(frozen=True)
class PromptLeaf:
    end: int
    kind: str
    start: int
    text: str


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
            leaves[name] = PromptLeaf(**{key: node[key] for key in PromptLeaf.__annotations__})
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
    if errors:
        return None, errors
    texts = {}
    for edit, start, end in sorted(chosen, key=lambda item: item[1], reverse=True):
        text = texts.get(edit.leaf, facts[edit.leaf].text)
        texts[edit.leaf] = text[:start] + edit.replace + text[end:]
    patched = bundle
    for name in sorted(texts, key=lambda name: facts[name].start, reverse=True):
        fact = facts[name]
        patched = patched[: fact.start] + json.dumps(texts[name], ensure_ascii=True).encode() + patched[fact.end :]
    return patched, []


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
        result, errors = patch(args.source.read_bytes(), facts, [edit for name in names for edit in TWEAKS[name]] + custom)
        errors = field_errors + errors
        for error in errors:
            print(f"FAIL: kiro-bundle-patch: {error}", file=sys.stderr)
        if errors:
            return 1
        if args.export_leaves:
            export_leaves(facts, args.export_leaves)
        args.destination.write_bytes(result)
    except (KeyError, OSError, TypeError, ValueError) as exc:
        print(f"FAIL: kiro-bundle-patch: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
