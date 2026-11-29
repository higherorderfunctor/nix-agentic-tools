"""Check the stock, creator-only and delegate-routing selections on the real release against expectations the patcher does not supply.

The extractor reads the stock and creator-only bundles. It does not recognize the routed
session reader, so compare the installed server bytes and fragment records instead.
The selected edits themselves are never the oracle. Failure messages carry no vendor text.
Usage: `kas-vendor-patches.py <patcher> <stock acp-server.js> <stock facts.json> <extractor> <stock kas> <patched kas> <worktrees-only server> <custom marker>`.
"""

import copy
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile

patcher_path, stock_path, facts_path, extractor, stock_kas, patched_kas, worktree_server, marker = sys.argv[1:]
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
# Measured on the pinned release: creator gate-file sites.
GATE_SITE_COUNT = 4
WORKTREE_PROHIBITION = " Do not create the worktree yourself."


def outside_literals(bundle, facts):
    """The bundle with the three prompt literals cut out."""
    pieces, cursor = [], 0
    for fact in sorted(facts.values(), key=lambda fact: fact.start):
        pieces.append(bundle[cursor : fact.start])
        cursor = fact.end
    return b"".join([*pieces, bundle[cursor:]])


# Keep all vendor bytes outside the two authored instructions and four example paths.
stock_rule, = (line for line in text[creator].split("\n") if line.startswith("5. **"))
stock_sentence = GATE_SENTENCE.replace("workspace-relative path, the one `fileCheck.path` checks,", "absolute path")
creator_only_text = text[creator].replace(gate, relative_gate).replace(stock_rule, PATH_RULE).replace(stock_sentence, GATE_SENTENCE)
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


assert text[creator].count(gate) == GATE_SITE_COUNT, "the creator no longer names the gate file at the expected sites"
for kas in (stock_kas, patched_kas):
    for name, body in text.items():
        shipped = Path(kas, "share/kiro/vendorSteering", f"{name}.txt").read_bytes()
        assert shipped == body.encode(), f"{kas} does not ship the original {name}"
with tempfile.TemporaryDirectory() as tmp:
    path = Path(tmp) / "server.js"
    unedited, errors = patcher.patch(stock, original, [])
    assert not errors, errors
    creator_only, errors = patcher.patch(stock, original, patcher.TWEAKS["relativeFileCheckPaths"])
    assert not errors, errors
    # Routed KAS has the same session reader as worktrees-only. The extractor
    # recognizes the stock reader, not that hook, so compare its installed bytes
    # with the worktrees-only server plus the two expected JSON string literals.
    routed = Path(patched_kas, server).read_bytes()
    expected = Path(worktree_server).read_bytes()
    def fragments(server_path):
        return json.loads(Path(server_path).with_name("prompt-fragments.json").read_text(encoding="utf-8"))

    assert fragments(Path(patched_kas, server)) == fragments(worktree_server), "delegate-routing: worktree fragments differ from worktrees-only"
    for leaf, body in (
        (creator, creator_only_text),
        (orchestration, text[orchestration].replace(WORKTREE_PROHIBITION, "", 1).replace("\n", "\n" + marker + "\n", 1)),
    ):
        token = stock[original[leaf].start : original[leaf].end]
        assert expected.count(token) == 1, f"worktrees-only: expected one unchanged {leaf} literal"
        expected = expected.replace(token, json.dumps(body).encode(), 1)
    assert routed == expected, "delegate-routing: expected worktree reader plus routing, creator and consumer edits"
    for label, result, expected_creator, expected_orchestration in (
        ("stock", unedited, text[creator], text[orchestration]),
        ("creator-only", creator_only, creator_only_text, text[orchestration]),
    ):
        path.write_bytes(result)
        syntax = subprocess.run(["node", "--check", str(path)], capture_output=True)
        assert syntax.returncode == 0, f"{label}: node --check exited {syntax.returncode}"
        facts = patcher.prompt_leaves(json.loads(subprocess.run([extractor, str(path)], check=True, capture_output=True, text=True).stdout))
        now = {name: fact.text for name, fact in facts.items()}
        assert outside_literals(result, facts) == outside_literals(stock, original), f"{label}: bytes outside the prompts changed"
        assert now[planner] == text[planner], f"{label}: the planner changed"
        assert now[creator] == expected_creator, f"{label}: the creator changed"
        assert now[orchestration] == expected_orchestration, f"{label}: orchestration does not match the expected edit"
        assert (result == stock) == (label == "stock"), f"{label}: stock bytes must stay identical only with no edits"
    check_cli_anchor_drift(Path(tmp))
print("PASS: stock, creator-only and delegate-routing selections match independent expectations")
