# cspell:ignore héllo nined Ahéllo
"""Check scoped edits on a synthetic bundle: matching, splicing, re-encoding, and refusal.

The bundle carries a non-ASCII prefix and three prompts (a single-quoted string with escapes, a
backtick template, a double-quoted string) whose raw bytes and decoded text are written out here
independently of the patcher. Usage: `kiro-bundle-patch.py <patcher>`.
"""

import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("patcher", sys.argv.pop(1))
patcher = importlib.util.module_from_spec(spec)
spec.loader.exec_module(patcher)
Edit = patcher.Edit

# name, quote, raw literal body, decoded text
PROMPTS = {
    "s": ("'", "héllo \\u00e9 \\x41\\n\\'q\\' jo\\\nined aaa end", "héllo é A\n'q' joined aaa end"),
    "t": ("`", "top\nmid \\` and \\${ kept $ tail\r\nend", "top\nmid ` and ${ kept $ tail\nend"),
    "u": ('"', 'joined \\"u\\" only-u', 'joined "u" only-u'),
}
BUNDLE = "var prefix='é😀';\n".encode()
RAW_FACTS = {}
for name, (quote, raw, text) in PROMPTS.items():
    BUNDLE += f"var {name}=".encode()
    RAW_FACTS[name] = {"start": len(BUNDLE), "kind": "NoSubstitutionTemplateLiteral" if quote == "`" else "StringLiteral", "text": text}
    BUNDLE += f"{quote}{raw}{quote}".encode()
    RAW_FACTS[name]["end"] = len(BUNDLE)
    BUNDLE += b";\n"
FACTS = patcher.prompt_leaves(RAW_FACTS)
TEXTS = {name: text for name, (_, _, text) in PROMPTS.items()}
OUTPUT = "console.log(JSON.stringify([s,t,u]))"
SPAN = "héllo é A\n"
# Replacement text that must survive as the same JavaScript string value in every literal kind.
NASTY = "é😀 it's \"new\" `b` ${c} $ {y} \\n\n\r\u2028"
EDITS = (
    ("match spanning an escape and a continuation", Edit("x", "s", "joined", NASTY), None),
    ("template backtick, dollar and brace", Edit("x", "t", "` and ${ kept", NASTY), None),
    ("template text after an unchanged dollar", Edit("x", "t", " tail", "{y"), None),
    ("match across a template CRLF", Edit("x", "t", "tail\nend", "T"), None),
    ("exact encoding beside unselected CRLF and NUL", Edit("x", "u", "only", "new"), br'"joined \"u\" new-u"'),
    ("double-quoted string", Edit("x", "u", "only", NASTY), None),
    ("match after a non-ASCII prefix", Edit("x", "s", "é A", "E"), None),
    ("span edit with its pinned digest", Edit("x", "s", "héllo", "H", "A\n", hashlib.sha256(SPAN.encode()).hexdigest()), None),
)


def run(edits, facts=FACTS):
    return patcher.patch(BUNDLE, facts, edits)


class PatchTests(unittest.TestCase):
    def evaluate(self, bundle):
        return json.loads(subprocess.check_output(["node", "-e", bundle.decode() + OUTPUT]))

    def test_edits_round_trip_through_node_and_leave_other_bytes(self):
        for label, edit, expected_literal in EDITS:
            with self.subTest(label):
                leaf = edit.leaf
                trailer = b"\r\n\x00sibling" if expected_literal is not None else b""
                result, errors = patcher.patch(BUNDLE + trailer, FACTS, [edit])
                self.assertEqual(errors, [])
                if expected_literal is not None:
                    self.assertEqual(result, BUNDLE[: FACTS[leaf].start] + expected_literal + BUNDLE[FACTS[leaf].end :] + trailer)
                    continue
                expected = {**TEXTS, leaf: TEXTS[leaf].replace(SPAN if edit.until else edit.match, edit.replace, 1)}
                self.assertEqual(self.evaluate(result), [expected[name] for name in "stu"])
                fact = FACTS[leaf]
                self.assertEqual(result[: fact.start], BUNDLE[: fact.start])
                tail = len(BUNDLE) - fact.end
                self.assertEqual(result[len(result) - tail :], BUNDLE[fact.end :])

    def test_adjacent_edits_apply_once_by_original_offsets(self):
        result, errors = run([Edit("b", "s", "é A", "héllo "), Edit("a", "s", "héllo ", "é A")])
        self.assertEqual(errors, [])
        self.assertEqual(self.evaluate(result)[0], "é Ahéllo \n'q' joined aaa end")

    def test_refusals_name_edits_never_content(self):
        digest = hashlib.sha256(SPAN.encode()).hexdigest()
        rows = {
            "overlapping occurrences": ([Edit("e", "s", "aa", "x")], ["e: expected exactly one match in s, found 2"]),
            "empty match": ([Edit("e", "s", "", "x")], ["e: expected exactly one match in s, found 0"]),
            "absent": ([Edit("e", "s", "zzz", "x")], ["e: expected exactly one match in s, found 0"]),
            "text only in another prompt": ([Edit("e", "t", "only-u", "x")], ["e: expected exactly one match in t, found 0"]),
            "unknown prompt": ([Edit("e", "v", "x", "y")], ["e: unknown leaf v"]),
            "duplicate id": ([Edit("e", "s", "héllo", "x"), Edit("e", "u", "only", "y")], ["e: named by more than one edit"]),
            "intersection": (
                [Edit("a", "s", "héllo é", "x"), Edit("b", "s", "é A", "y"), Edit("c", "u", "only", "z")],
                ["a and b: selections intersect in s"],
            ),
            "digest drift": ([Edit("e", "s", "héllo", "x", "A\n", "0" * 64)], ["e: the selected text differs from its pinned digest"]),
            "end anchor ambiguous": ([Edit("e", "s", "héllo", "x", "a", digest)], ["e: expected exactly one end anchor in s, found 3"]),
            "end anchor first": ([Edit("e", "s", "end", "x", "héllo", digest)], ["e: the end anchor does not follow the match"]),
            "missing and repeated anchors are both reported": (
                [Edit("absent", "s", "missing", "new"), Edit("repeated", "s", "aa", "new")],
                ["absent: expected exactly one match in s, found 0", "repeated: expected exactly one match in s, found 2"],
            ),
            "single anchor digest drift": ([Edit("e", "s", "héllo", "x", sha256="0" * 64, session_kind="worktree-base")], ["e: the selected text differs from its pinned digest"]),
            "valid edit beside a bad one": ([Edit("ok", "s", "héllo", "x"), Edit("bad", "t", "zzz", "y")], ["bad: expected exactly one match in t, found 0"]),
        }
        for label, (edits, expected) in rows.items():
            with self.subTest(label):
                result, errors = run(edits)
                self.assertIsNone(result)
                self.assertEqual(errors, expected)
        for label, change in {
            "truncated literal": {"end": FACTS["s"].end - 1},
            "template kind on quoted string": {"kind": "NoSubstitutionTemplateLiteral"},
        }.items():
            with self.subTest(label):
                drifted = patcher.prompt_leaves({**RAW_FACTS, "s": {**RAW_FACTS["s"], **change}})
                self.assertEqual(run([], drifted), (None, ["leaf s: the extracted fact does not match the bundle"]))

    def test_edit_cannot_change_an_unselected_leaf_sharing_its_literal(self):
        aliased = {**FACTS, "u": FACTS["s"]}
        self.assertEqual(run([Edit("e", "s", "héllo", "new")], aliased), (None, ["leaves s and u: literal spans overlap"]))

    def test_missing_kind_names_the_leaf_instead_of_descending_into_fields(self):
        with self.assertRaisesRegex(ValueError, "leaf nested.s: missing or invalid kind"):
            patcher.prompt_leaves({"nested": {"s": {k: v for k, v in RAW_FACTS["s"].items() if k != "kind"}}})

    def test_worktrees_manifest_requires_a_known_base_and_nonempty_location(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            text = "Synthetic base. Put it at .worktrees/<name>"
            literal = json.dumps(text).encode()
            (root / "in.js").write_bytes(literal)
            fact = {"start": 0, "end": len(literal), "text": text, "kind": "StringLiteral"}
            (root / "facts").write_text(json.dumps({"workflow": {"orchestration": fact}}))
            invalid = "worktrees requires base (upstream or remote-default) and a nonempty location"
            for regression, base, location, diagnostic in (
                ("unknown mode cannot reach span selection", "typo", "../worktrees", invalid),
                ("empty location cannot resolve against the primary checkout", "upstream", "", invalid),
                ("valid manifest reaches the pinned base digest", "upstream", "../worktrees", "worktrees.base: the selected text differs from its pinned digest"),
            ):
                with self.subTest(regression=regression):
                    (root / "manifest").write_text(json.dumps({"base": base, "location": location}))
                    result = subprocess.run([sys.executable, patcher.__file__, root / "in.js", root / "facts", root / "out", "--worktrees", root / "manifest"], capture_output=True, text=True)
                    self.assertEqual(result.returncode, 1)
                    self.assertIn(diagnostic, result.stderr)

    def test_span_edits_cannot_ignore_or_omit_a_digest(self):
        for until, sha256 in (("end", ""), ("", "digest")):
            with self.subTest(until=until), self.assertRaisesRegex(ValueError, "x: until and sha256"):
                Edit("x", "s", "start", "new", until, sha256)

    def test_cli_keeps_stock_bytes_exports_leaves_and_never_half_writes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "in.js").write_bytes(BUNDLE)
            (root / "facts.json").write_text(json.dumps({"nested": {"group": RAW_FACTS}}), encoding="utf-8")

            def cli(*args):
                return subprocess.run([sys.executable, patcher.__file__, str(root / "in.js"), str(root / "facts.json"), *args], capture_output=True, text=True)

            self.assertEqual(cli(str(root / "stock.js"), "--export-leaves", str(root / "out")).returncode, 0)
            self.assertEqual((root / "stock.js").read_bytes(), BUNDLE)
            self.assertEqual({p.name: p.read_text(encoding="utf-8") for p in (root / "out").iterdir()}, {f"nested.group.{n}.txt": t for n, t in TEXTS.items()})
            (root / "kept.js").write_bytes(b"untouched")
            result = cli(str(root / "kept.js"), "--replace", "relativeFileCheckPaths")
            self.assertEqual(result.returncode, 1)
            self.assertIn("relativeFileCheckPaths.paragraph: unknown leaf agents.workflow.creator", result.stderr)
            self.assertEqual((root / "kept.js").read_bytes(), b"untouched")
            entries = root / "prompts.json"
            entries.write_text(json.dumps({"mine": {"target": "nested.group.u", "match": "only", "replace": ""}}), encoding="utf-8")
            self.assertEqual(cli(str(root / "custom.js"), "--prompts", str(entries)).returncode, 0)
            self.assertEqual(self.evaluate((root / "custom.js").read_bytes())[2], 'joined "u" -u')
            entries.write_text(json.dumps({"bad": {"target": "none", "match": "x", "replace": ""}}), encoding="utf-8")
            result = cli(str(root / "kept.js"), "--prompts", str(entries))
            self.assertEqual((result.returncode, (root / "kept.js").read_bytes()), (1, b"untouched"))
            self.assertIn("prompts.bad: unknown leaf none", result.stderr)
            valid = {"target": "nested.group.u", "match": "only", "replace": ""}
            for regression, entry in (
                ("a malformed entry is named instead of raising a bare field lookup", {k: v for k, v in valid.items() if k != "target"}),
                ("an unknown entry field cannot be silently ignored", {**valid, "typo": ""}),
                ("a non-string replacement is refused before splicing", {**valid, "replace": 7}),
            ):
                with self.subTest(regression=regression):
                    entries.write_text(json.dumps({"bad": entry}), encoding="utf-8")
                    result = cli(str(root / "kept.js"), "--prompts", str(entries))
                    self.assertEqual(result.returncode, 1)
                    self.assertIn("prompts.bad: expected string fields match, replace, target", result.stderr)
                    self.assertEqual((root / "kept.js").read_bytes(), b"untouched")

            with self.subTest(regression="a malformed entry must not mask an unmatched sibling"):
                entries.write_text(json.dumps({"broken": {}, "missing": {**valid, "match": "absent"}}), encoding="utf-8")
                result = cli(str(root / "kept.js"), "--prompts", str(entries), "--export-leaves", str(root / "refused"))
                self.assertEqual(result.returncode, 1)
                self.assertIn("prompts.broken: expected string fields match, replace, target", result.stderr)
                self.assertIn("prompts.missing: expected exactly one match in nested.group.u, found 0", result.stderr)
                self.assertEqual((root / "kept.js").read_bytes(), b"untouched")
                self.assertFalse((root / "refused").exists())
            with self.subTest(regression="a list is not an empty prompts manifest"):
                entries.write_text("[]", encoding="utf-8")
                result = cli(str(root / "kept.js"), "--prompts", str(entries))
                self.assertEqual(result.returncode, 1)
                self.assertIn("--prompts: expected a manifest object", result.stderr)
            with self.subTest(regression="a custom edit intersecting a built-in is not discarded"):
                # Exercise the public CLI with one built-in anchor and a nested custom match.
                tweak = "relativeFileCheckPaths"
                site = next(edit for edit in patcher.TWEAKS[tweak] if edit.id.endswith(".gate-sentence"))
                literal = json.dumps(site.match).encode()
                (root / "in.js").write_bytes(literal)
                fact = {"start": 0, "end": len(literal), "text": site.match, "kind": "StringLiteral"}
                (root / "facts.json").write_text(json.dumps({"agents": {"workflow": {"creator": fact}}}), encoding="utf-8")
                entries.write_text(json.dumps({"inside": {"target": site.leaf, "match": site.match[1:], "replace": "new"}}), encoding="utf-8")
                result = cli(str(root / "kept.js"), "--replace", tweak, "--prompts", str(entries))
                self.assertEqual(result.returncode, 1)
                self.assertIn(f"{site.id} and prompts.inside: selections intersect in {site.leaf}", result.stderr)
                self.assertEqual((root / "kept.js").read_bytes(), b"untouched")

if __name__ == "__main__":
    unittest.main()
