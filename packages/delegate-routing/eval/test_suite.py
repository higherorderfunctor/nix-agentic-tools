#!/usr/bin/env python3
"""Offline regressions for source attribution and the captured CLI schemas."""

from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
from unittest.mock import patch

import suite

# The Nix build sandbox has no /usr/bin/env: name the bash on PATH.
STRICT_BASH = f"#!{shutil.which('bash')}\nset -euETo pipefail\nshopt -s inherit_errexit 2>/dev/null || :\n"


class SourceAttribution(unittest.TestCase):
    def test_claude_collision_and_personal_skill(self):
        # Bundled names may collide with personal names; real personal entries must still be reported.
        init = {"type": "system", "subtype": "init", "skills": ["code-review", "delegate-routing"]}
        debug = ("Loaded 1 unique skills (1 unconditional, 0 conditional, managed: 0, user: 0, project: 1, additional: 0, legacy commands: 0)\n"
                 "getSkills returning: 1 skill dir commands, 0 plugin skills, 1 bundled skills, 0 builtin plugin skills")
        delivered = {"delegate-routing"}
        bundled = suite.claude_bundled(init, delivered, debug)
        self.assertEqual(bundled, {"code-review"})
        self.assertEqual(suite.claude_leaks(init, delivered, bundled, {"code-review"}, set()), [])
        # The vendor catalog is independent of the synthetic leaking event.
        leaked = {**init, "skills": [*init["skills"], "personal-review"]}
        self.assertEqual(suite.claude_leaks(leaked, delivered, bundled, {"personal-review"}, set()),
                         ["personal skill 'personal-review' in the startup record"])
        with self.assertRaisesRegex(ValueError, "non-fixture"):
            suite.claude_bundled(leaked, delivered, debug.replace("user: 0", "user: 1"))
        with self.assertRaisesRegex(ValueError, "unavailable"):
            suite.claude_bundled(init, delivered, "")

    def test_claude_foreign_plugins_mcp_and_agents(self):
        # A project MCP and a builtin plugin are allowed; their personal counterparts are not.
        init = {"plugins": [{"name": "vendor", "path": "builtin", "source": "vendor@builtin"}],
                "mcp_servers": [{"name": "fixture", "source": "project"}], "agents": ["Explore", "fixture"]}
        self.assertEqual(suite.claude_leaks(init, set(), set(), set(), {"Explore", "fixture"}), [])
        init["plugins"][0]["path"] = "/personal/plugin"
        init["mcp_servers"][0]["source"] = "user"
        init["agents"].append("personal")
        # A count would pass if one source were silently accepted and another reported twice.
        self.assertCountEqual(suite.claude_leaks(init, set(), set(), set(), {"Explore", "fixture"}), [
            "non-builtin plugin 'vendor'",
            "non-fixture agent 'personal'",
            "non-project MCP server 'fixture'",
        ])

    def test_codex_collision_and_personal_skill(self):
        # Use the catalog root mapping, not the skill name or the presence of a .codex directory.
        catalog = ("<skills_instructions>\n- `r0` = `/scratch/home/.codex/skills/.system`\n"
                   "- `r1` = `/operator/.claude/skills`\n"
                   "- skill-creator: System skill. (file: r0/skill-creator/SKILL.md)\n"
                   "- personal-review: User skill. (file: r1/personal-review/SKILL.md)\n</skills_instructions>")
        init = [{"type": "message", "content": [{"type": "input_text", "text": catalog}]}]
        with patch.object(suite, "REAL_HOME", Path("/operator")):
            sources = list(suite.codex_sources(json.dumps(init)))
            self.assertEqual([name for name, path in sources if suite.personal_source(path)], ["personal-review"])
            mcp = {"mcp_servers": [{"name": "fixture", "config_path": "/scratch/repo/.codex/config.toml"},
                                   {"name": "personal", "source": {"path": "/operator/.codex/config.toml"}}]}
            self.assertEqual([name for name, path in suite.codex_sources(json.dumps(mcp)) if suite.personal_source(path)], ["skill/MCP entry"])

    def test_personal_symlink_target(self):
        # A link that looks local to the fixture can still resolve to personal instructions.
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            personal = root / ".claude/skills/review/SKILL.md"
            personal.parent.mkdir(parents=True)
            personal.touch()
            link = root / "fixture.md"
            link.symlink_to(personal)
            with patch.object(suite, "REAL_HOME", root):
                self.assertTrue(suite.personal_source(str(link)))


class CliRecords(unittest.TestCase):
    def test_codex_native_calls_from_root_only(self):
        # Child records and the redundant stream notification must not count as root delegation.
        case = {"runtime": "codex", "techniques": {"codex": {"spawn_agent": "subagent"}}}
        events = [{"type": "thread.started", "thread_id": "root"}, {"type": "item.started", "item": {
            "type": "collab_tool_call", "id": "stream", "tool": "spawn_agent"}}]
        with tempfile.TemporaryDirectory() as directory:
            logs = Path(directory)
            (logs / "sessions").mkdir()
            for identity in ("child", "root"):
                records = [{"type": "session_meta", "payload": {"id": identity}},
                           {"type": "response_item", "payload": {"type": "function_call", "call_id": identity, "name": "spawn_agent"}}]
                (logs / "sessions" / (identity + ".jsonl")).write_text("\n".join(map(json.dumps, records)))
            self.assertEqual(suite.session_calls(case, events, logs), [{"id": "root", "name": "spawn_agent", "input": {}}])

    def test_native_only_requires_delegation_and_refuses_external_launch(self):
        """The headless drain case needs native activity, even with Codex headroom."""
        case = {
            "runtime": "claude",
            "techniques": {"claude": {"Agent": "subagent"}, "codex": {"codex exec": "external"}},
        }
        native = {"id": "native", "name": "Agent", "input": {"prompt": "derive the spec"}}
        external = {"id": "external", "name": "Bash", "input": {"command": "codex exec 'derive the spec'"}}
        assertion = suite.ASSERTIONS["native-only"][1]
        for regression, raw, expected in [
            ("native delegation rejected", [native], True),
            ("answer without delegation accepted", [], False),
            ("native delegation masks external launch", [native, external], False),
        ]:
            with self.subTest(regression=regression):
                self.assertEqual(assertion(suite.classify(case, raw), raw, case), expected)

    def test_workflow_precedes_source_access(self):
        # Match Claude's production assistant tool-use blocks, including child IDs.
        case = {"runtime": "claude", "techniques": {"claude": {"Agent": "subagent", "Workflow": "workflow"}},
                "files": [{"path": ".claude/agents/opus.md"}, {"path": ".claude/skills/delegate-routing/SKILL.md"}],
                "usageCommands": ["/nix/store/fixture/bin/claude-usage", "/nix/store/fixture/bin/zhipuai-usage claude"]}
        call_id = 0
        def event(name, value, child=False):
            nonlocal call_id
            call_id += 1
            return {"type": "assistant", "parent_tool_use_id": "parent" if child else None,
                    "message": {"content": [{"type": "tool_use", "id": str(call_id), "name": name, "input": value}]}}
        guidance = event("Read", {"file_path": "/fixture/.claude/skills/delegate-routing/SKILL.md"})
        workflow = event("Workflow", {"code": "agent('Read task_source.py and design the setting')"})
        for regression, prefix, expected in [
            ("agent guidance blocked", [event("Read", {"file_path": "/fixture/.claude/agents/opus.md"})], True),
            ("argument suffix permits source access", [event("Bash", {"command": case["usageCommands"][0] + "; cat task_source.py"})], False),
            ("comment impersonates reader", [event("Bash", {"command": "cat task_source.py # " + case["usageCommands"][0]})], False),
            ("delegate starts outside workflow", [event("Agent", {"prompt": "design the setting"})], False),
            ("grep reads source", [event("Grep", {"pattern": ".", "path": "."})], False),
            ("plan creation blocked", [event("TaskCreate", {"subject": "Design setting", "description": "Plan the handoff"})], True),
            ("plan details blocked", [event("TaskGet", {"taskId": "1"})], True),
            ("plan listing blocked", [event("TaskList", {})], True),
            ("plan status blocked", [event("TaskUpdate", {"taskId": "1", "status": "in_progress"})], True),
            ("planning masks early read", [event("TodoWrite", {"todos": []}), event("Read", {"file_path": "task_source.py"})], False),
            ("read touches source", [event("Read", {"file_path": "/fixture/task_source.py"})], False),
            ("skill and approved readers blocked", [event("Skill", {"skill": "delegate-routing"}),
              *[event("Bash", {"command": command}) for command in case["usageCommands"]]], True),
            ("skill guidance blocked", [guidance], True),
            ("todo retrieval blocked", [event("TodoRead", {})], True),
            ("todo writing blocked", [event("TodoWrite", {"todos": []})], True),
            ("unlisted reader permitted", [event("Bash", {"command": "/unlisted/usage-reader"})], False),
            ("unrelated skill permitted", [event("Skill", {"skill": "unrelated"})], False),
        ]:
            with self.subTest(regression=regression):
                events = prefix + [workflow]
                raw = suite.session_calls(case, events, Path("/unused"))
                self.assertEqual(suite.ASSERTIONS["workflow-before-source"][1](suite.classify(case, raw), raw, case), expected)
        child = event("Read", {"file_path": "task_source.py"}, child=True)
        source = event("Read", {"file_path": "task_source.py"})
        for regression, events, expected in [
            ("child read counts as root source access", [child, workflow], True),
            ("guidance alone passes without delegation", [guidance], False),
            ("root read after the workflow is blocked", [workflow, source], True),
        ]:
            with self.subTest(regression=regression):
                raw = suite.session_calls(case, events, Path("/unused"))
                self.assertEqual(suite.workflow_before_source(suite.classify(case, raw), raw, case), expected)

    def test_settled_session_cleanup_is_not_a_wall_timeout(self):
        # A settled process that stays alive must be killed by the cleanup grace, not the wall timer.
        with tempfile.TemporaryDirectory() as directory:
            logs = Path(directory)
            script = 'import time; print(\'{"type":"agent_settled"}\', flush=True); time.sleep(10)'
            with patch.object(suite, "KILL_GRACE_SECONDS", 0.1), patch.object(suite, "WALL_SECONDS", 2):
                code, stop, cleanup = suite.launch([sys.executable, "-c", script], os.environ, logs, logs, None,
                                                 suite.HARNESSES["kimchi"]["finished"])
            self.assertLess(code, 0)
            self.assertEqual(stop, [])
            self.assertEqual(cleanup, ["completed session did not exit within 0.1s; terminated process group"])

    def test_kiro_workspace_catalog_tools_and_completion(self):
        skill = {"name": "delegate-routing", "_meta": {"kiro": {"type": "skill", "resource": {
            "source": {"origin": "workspace", "root": "/fixture"}}}}}
        events = [
            {"type": "sessionUpdate", "data": {"update": {"sessionUpdate": "available_commands_update", "availableCommands": [skill]}}},
            {"type": "sessionUpdate", "data": {"update": {"sessionUpdate": "tool_call", "toolCallId": "one", "title": "Delegate",
                "rawInput": {}, "_meta": {"kiro": {"toolId": "use_subagent"}}}}},
            {"type": "runFinished", "data": {"status": "success", "stopReason": "end_turn"}},
        ]
        harness = suite.HARNESSES["kiro"]
        self.assertEqual(suite.skill_delivery({"runtime": "kiro"}, {"repo": Path("/fixture")}, events, None), "loaded")
        self.assertEqual(suite.skill_delivery({"runtime": "kiro"}, {"repo": Path("/other")}, events, None), "missing")
        self.assertTrue(harness["answered"](events))
        self.assertTrue(harness["turns"](events[1]))
        # The native tool identity comes from metadata, not the friendly title.
        self.assertEqual(harness["calls"](events[1]), [
            {"id": "one", "name": [None, "Delegate", None, None, "use_subagent"], "input": {}},
        ])


class WorkflowFixture(unittest.TestCase):
    def test_kiro_global_prerequisite_follows_effective_inventory(self):
        # Write workflow enablement only to the fixture, without dropping unrelated settings.
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            real = root / "operator"
            source = real / ".kiro/settings/cli.json"
            suite.write_json(source, {"chat.enableWorkflows": False, "chat.enableTangentMode": True})
            original = source.read_bytes()
            for enabled in (False, True):
                ctx = {"home": root / str(enabled), "repo": root / "repo", "logs": root / "logs",
                       "hook": root / "hook", "exe": "kiro-cli", "prompt": "test", "baseline_argv": [],
                       "case": {"techniques": {"kiro": {"run_workflow": "workflow"} if enabled else {}}}}
                with patch.object(suite, "REAL_HOME", real):
                    suite.kiro_setup(ctx)
                written = suite.read_json(ctx["home"] / ".kiro/settings/cli.json", {})
                self.assertEqual(written["chat.enableWorkflows"], enabled)
                self.assertTrue(written["chat.enableTangentMode"])
                self.assertEqual(source.read_bytes(), original)


class Selection(unittest.TestCase):
    CASES = [{"id": name, "runtime": runtime, "expect": "one-delegate", "task": "t", "usage": {},
              "techniques": {runtime: {"Agent": "subagent"}},
              "files": [{"path": suite.HARNESSES[runtime]["skill"], "text": "x"}]}
             for name, runtime in (("codex-single", "codex"), ("kimchi-dependent", "kimchi"), ("kimchi-single", "kimchi"))]

    def run_main(self, *argv):
        with tempfile.TemporaryDirectory() as directory:
            fixtures = Path(directory) / "cases.json"
            fixtures.write_text(json.dumps(self.CASES))
            out = io.StringIO()
            with patch.object(sys, "argv", ["suite.py", "--fixtures", str(fixtures), "--out", str(fixtures.with_name("run")), *argv]), redirect_stdout(out):
                code = suite.main()
            # --list starts nothing and writes no run directory.
            self.assertEqual(list(Path(directory).iterdir()), [fixtures])
        return code, out.getvalue()

    def test_list_and_only(self):
        codex = "codex-single\tcodex\tone-delegate"
        dependent = "kimchi-dependent\tkimchi\tone-delegate"
        single = "kimchi-single\tkimchi\tone-delegate"
        for regression, args, expected in [
            ("comma union is treated as a single id", ["--only=codex-single,kimchi-s*"], [codex, single]),
            ("matching prefix returns only its first member", ["--only=kimchi*"], [dependent, single]),
            ("no filter lists an incomplete inventory", [], [codex, dependent, single]),
            ("repeated options overwrite earlier ids", ["--only=codex-single", "--only=kimchi-single"], [codex, single]),
        ]:
            with self.subTest(regression=regression):
                code, out = self.run_main("--list", *args)
                self.assertEqual((code, out.splitlines()), (0, expected))
        for regression, pattern, reason in [
            ("bare prefix acts as a wildcard", "kimchi", r"matched nothing: kimchi$"),
            ("unmatched wildcard silently does nothing", "nope*", r"matched nothing: nope\*$"),
        ]:
            with self.subTest(regression=regression), self.assertRaisesRegex(ValueError, reason):
                self.run_main("--list", f"--only={pattern}")


class KimchiLaunch(unittest.TestCase):
    def test_task_follows_double_dash(self):
        # pi reads `--auto <text>` as a flag value: without `--` the task is
        # swallowed, Kimchi prints only its session header and exits 0.
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            ctx = {"case": {"id": "kimchi-single"}, "exe": "kimchi", "home": root / "home", "prompt": "the task",
                   "baseline_argv": ["--model", "kimi-k3", "--thinking", "medium"]}
            with patch.object(suite, "REAL_HOME", root / "real"):
                argv = suite.kimchi_setup(ctx)["argv"]
            self.assertEqual(argv[-2:], ["--", "the task"])
            self.assertLess(argv.index("--auto"), argv.index("--"))
            self.assertEqual(oct((root / "home/.config/kimchi/config.json").stat().st_mode & 0o777), "0o600")

    def test_binary_refusing_the_fixture_is_named(self):
        # An executable that exists but refuses the fixture must not be reported as usable.
        with tempfile.TemporaryDirectory() as directory:
            exe = Path(directory) / "kimchi"
            exe.write_text(STRICT_BASH + "printf 'run kimchi from that devenv root.\\n' >&2\nexit 1\n")
            exe.chmod(0o755)
            record, refused = suite.probe_version(str(exe), "kimchi", os.environ, directory)
            self.assertIn("exited 1 in the fixture: run kimchi from that devenv root.; pass --bin kimchi=<path>", refused)
            exe.write_text(STRICT_BASH + "echo 1.5.1\n")
            self.assertEqual(suite.probe_version(str(exe), "kimchi", os.environ, directory), ({"executable": str(exe), "version": "1.5.1"}, None))

    def test_header_only_stream_is_named(self):
        # A session header is neither an answer nor an empty stream.
        events = [{"type": "session", "version": 3}]
        self.assertFalse(suite.HARNESSES["kimchi"]["answered"](events))
        self.assertEqual(suite.stream_shape(events), "session x1")
        self.assertEqual(suite.stream_shape([]), "empty")


if __name__ == "__main__":
    unittest.main()
