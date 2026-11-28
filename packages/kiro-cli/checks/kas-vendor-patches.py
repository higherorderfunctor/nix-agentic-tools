"""Check the four tweak selections on the real release against expectations the patcher does not supply.

Each selection is patched in process, re-extracted by the real extractor, and compared with the
original prompts under rules written here: which lines may differ, what must disappear, and how
much text is removed. The selected edits themselves are never the oracle. Failure messages carry
no vendor text.
Usage: `kas-vendor-patches.py <patcher> <stock acp-server.js> <stock facts.json> <extractor> <stock kas> <patched kas> <custom marker>`.
"""

import copy
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile

patcher_path, stock_path, facts_path, extractor, stock_kas, patched_kas, marker = sys.argv[1:]
spec = importlib.util.spec_from_file_location("patcher", patcher_path)
patcher = importlib.util.module_from_spec(spec)
spec.loader.exec_module(patcher)
stock = Path(stock_path).read_bytes()
original_tree = json.loads(Path(facts_path).read_text(encoding="utf-8"))
original = patcher.prompt_leaves(original_tree)
server = "node_modules/@kiro/agent/dist/server/acp-server.js"
text = {name: fact.text for name, fact in original.items()}
planner, creator, orchestration = "agents.workflow.planner", "agents.workflow.creator", "workflow.orchestration"
gate, relative_gate = "/repo/.agents/tasks/fix-throttle/review.json", ".agents/tasks/fix-throttle/review.json"
paragraph_start, paragraph_end = "When a task should run in a worktree", "Do not create the worktree yourself.\n\n"
# Authored replacement instructions, written here so a weaker rewrite of either cannot pass.
GATE_SENTENCE = "names the gate file's workspace-relative path, the one `fileCheck.path` checks, in its prompt"
PATH_RULE = (
    "5. **Every path in a step prompt is absolute, except the stop-condition file.** "
    "Step agents run in the parent session's workspace, not in a worktree, so write every other file a step "
    "reads, writes, or commits as a literal absolute path, and tell worktree steps to use "
    "`git -C <absolute worktree>`. The file a `stopCondition` or `completion` checks is written by the step "
    "and checked by `fileCheck.path` at the same relative path: a plain path relative to the workflow "
    "workspace root (e.g. `.agents/tasks/review.json`), without templates or an absolute worktree prefix. "
    "Step agents' cwd is that root, so the writing step and the check agree. "
    "A `fileCheck.path` that never resolves spins the loop to `maxIterations`."
)
# Measured on the pinned release: gate-file sites and whole removed paragraph length.
GATE_SITE_COUNT, PARAGRAPH_LENGTH = 4, 663


def outside_literals(bundle, facts):
    """The bundle with the three prompt literals cut out."""
    pieces, cursor = [], 0
    for fact in sorted(facts.values(), key=lambda fact: fact.start):
        pieces.append(bundle[cursor : fact.start])
        cursor = fact.end
    return b"".join([*pieces, bundle[cursor:]])


assert text[creator].count(gate) == GATE_SITE_COUNT, "the creator no longer names the gate file at the expected sites"
# Keep all vendor bytes outside the two authored instructions and four example paths.
stock_rule, = (line for line in text[creator].split("\n") if line.startswith("5. **"))
stock_sentence = GATE_SENTENCE.replace("workspace-relative path, the one `fileCheck.path` checks,", "absolute path")
expected_creator = text[creator].replace(gate, relative_gate).replace(stock_rule, PATH_RULE).replace(stock_sentence, GATE_SENTENCE)
for kas in (stock_kas, patched_kas):
    for name, body in text.items():
        shipped = Path(kas, "share/kiro/vendorSteering", f"{name}.txt").read_bytes()
        assert shipped == body.encode(), f"{kas} does not ship the original {name}"
SELECTIONS = (
    ("no tweaks preserve the stock bundle", (), False, False),
    ("relative selection leaves vendor worktree guidance alone", ("relativeFileCheckPaths",), True, False),
    ("strip selection leaves vendor file-check guidance alone", ("stripVendorWorktreeSteering",), False, True),
    ("both selections compose rather than the last one winning",
     ("relativeFileCheckPaths", "stripVendorWorktreeSteering"), True, True),
)


def check_cli_anchor_drift(root):
    # Use the real prompt facts so each built-in match can fail independently.
    # Mutate the selected literal and its fact together; the other prompts stay stock.
    src, facts_file, dst = (root / name for name in ("in.js", "facts.json", "out.js"))
    command = [sys.executable, patcher_path, str(src), str(facts_file)]
    exports = root / "refused-exports"
    command += [str(dst), "--export-leaves", str(exports), *(arg for name in patcher.TWEAKS for arg in ("--replace", name))]
    for edits in patcher.TWEAKS.values():
        for edit in edits:
            selected = original[edit.leaf]
            text = selected.text
            rows = (
                ("missing anchor cannot be silently skipped", text.replace(edit.match, "[changed]", 1), 0),
                ("repeated anchor cannot be resolved by patching the first", text + "\n" + edit.match, 2),
            )
            for regression, replacement, count in rows:
                start, end = selected.start, selected.end
                literal = json.dumps(replacement).encode()
                delta = len(literal) - (end - start)
                data = stock[:start] + literal + stock[end:]
                tree = copy.deepcopy(original_tree)
                for leaf in original:
                    record = tree
                    for key in leaf.split("."):
                        record = record[key]
                    for key in ("start", "end"):
                        if record[key] >= end:
                            record[key] += delta
                    if leaf == edit.leaf:
                        record["text"] = replacement
                        record["kind"] = "StringLiteral"  # json.dumps uses double quotes
                src.write_bytes(data)
                facts_file.write_text(json.dumps(tree), encoding="utf-8")
                diagnostic = f"FAIL: kiro-bundle-patch: {edit.id}: expected exactly one match in {edit.leaf}, found {count}"
                label = (regression, edit.id)
                dst.write_bytes(b"untouched")
                result = subprocess.run(command, capture_output=True, text=True)
                assert result.returncode == 1, label
                assert diagnostic in result.stderr.splitlines(), label
                assert dst.read_bytes() == b"untouched", label
                assert src.read_bytes() == data, label
                assert not any(exports.glob("*")), (label, "a rejected selection exported prompt text")


with tempfile.TemporaryDirectory() as tmp:
    path = Path(tmp) / "server.js"
    for label, names, rewrite, strip in SELECTIONS:
        result, errors = patcher.patch(stock, original, [edit for name in names for edit in patcher.TWEAKS[name]])
        assert not errors, errors
        path.write_bytes(result)
        syntax = subprocess.run(["node", "--check", str(path)], capture_output=True)
        assert syntax.returncode == 0, f"{label}: node --check exited {syntax.returncode}"
        facts = patcher.prompt_leaves(json.loads(subprocess.run([extractor, str(path)], check=True, capture_output=True, text=True).stdout))
        now = {name: fact.text for name, fact in facts.items()}
        assert outside_literals(result, facts) == outside_literals(stock, original), f"{label}: bytes outside the prompts changed"
        assert now[planner] == text[planner], f"{label}: the planner changed"
        if rewrite:
            assert now[creator] == expected_creator, f"{label}: creator rewrite has extra, missing or changed text"
        else:
            assert now[creator] == text[creator], f"{label}: the creator changed"
        if strip:
            head, _, rest = text[orchestration].partition(paragraph_start)
            removed, _, tail = rest.partition(paragraph_end)
            assert len(paragraph_start) + len(removed) + len(paragraph_end) == PARAGRAPH_LENGTH, f"{label}: removed paragraph has another length"
            assert now[orchestration] == head + tail, f"{label}: the orchestration lost more than the paragraph"
        else:
            assert now[orchestration] == text[orchestration], f"{label}: the orchestration changed"
        assert (result == stock) == (not names), f"{label}: stock bytes must stay identical only with no tweaks"
        if rewrite and strip:
            # In the installed literal the authored line follows the orchestration heading.
            leaf = facts[orchestration]
            newline = result.index(b"\\n", leaf.start, leaf.end)
            expected = result[:newline] + b"\\n" + marker.encode() + result[newline:]
            assert Path(patched_kas, server).read_bytes() == expected, "packaged tweaks lost the authored orchestration edit or changed other bytes"
    check_cli_anchor_drift(Path(tmp))
print("PASS: four vendor selections match independent expectations; real patched package matches")
