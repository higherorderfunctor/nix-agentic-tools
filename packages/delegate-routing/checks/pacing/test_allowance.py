# cspell:ignore sitecustomize
"""Run the installed replay CLI against saved December windows and independent answers."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


HELPER, CASE = sys.argv[1], Path(sys.argv[2])
# Record entry even if a live function returns before launching its subprocess.
TRIPWIRE = '''
import os
from pathlib import Path
import sys

log = Path(os.environ["REPLAY_TRIPWIRE"])
log.write_text("armed\\n")

def record(frame, event, _):
    if event == "call" and frame.f_code.co_name in {
        "collect", "collect_credential", "pick", "plan", "run_picker", "run_reader",
    } and frame.f_globals.get("__name__") in {
        "__main__", "credential_usage.runner", "usage.config",
    }:
        with log.open("a") as stream:
            print(frame.f_code.co_name, file=stream)

sys.setprofile(record)
'''


def display(number):
    """Compare fixture decimals without making rounding part of the ranking."""
    return round(number, 12) if number is not None else None


class SavedReplay(unittest.TestCase):
    maxDiff = None

    def test_replay_rejects_bad_boundary_inputs(self):
        """A numeric clock or an unregistered capture is not an observation for this manifest."""
        raw = json.loads((CASE / "input.json").read_bytes())
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "input.json"
            for bad, field, message in [
                ({**raw, "asOf": 1796724000}, "replay.asOf", "timestamp needs a UTC offset"),
                ({**raw, "readers": {"unregistered": {"exit": 0, "stdout": "private payload"}}},
                 "replay", "capture names an unregistered Reader"),
            ]:
                with self.subTest(field=field):
                    path.write_text(json.dumps(bad))
                    result = subprocess.run([HELPER, "--replay", str(path)], capture_output=True, text=True, timeout=10)
                    self.assertEqual(result.returncode, 2)
                    error = json.loads(result.stdout)
                    self.assertEqual(error["status"], "invalid-request")
                    self.assertEqual([item["path"] for item in error["errors"]], [field])
                    self.assertIn(message, error["errors"][0]["message"])
                    self.assertNotIn("private payload", result.stdout + result.stderr)

    def test_december_windows_rank_models_without_live_calls(self):
        """Per-meter pace, repeated layers, nested raw rates, or idle refills would change these rows."""
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "sitecustomize.py").write_text(TRIPWIRE)
            log = root / "calls"
            env = dict(os.environ, REPLAY_TRIPWIRE=str(log))
            env["PYTHONPATH"] = os.pathsep.join(filter(None, [directory, env.get("PYTHONPATH")]))
            result = subprocess.run(
                [HELPER, "--replay", str(CASE / "input.json")],
                capture_output=True, env=env, text=True, timeout=10,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual(log.read_text(), "armed\n", "replay entered the live Reader or picker path")
        self.assertEqual(result.stderr, "")
        envelope = json.loads(result.stdout)
        ranked, pools = envelope["ranked"], envelope["pools"]
        actual = {
            "ranked": [[row["id"], row["model"], row["pool"], row["layers"], display(row["rate"]),
                        display(row["pace"]), row["state"]] for row in ranked],
            "pools": {name: [display(card["rate"]), display(card["pace"]), card["omittedLayers"]]
                      for name, card in pools.items()},
        }
        self.assertEqual(actual, json.loads((CASE / "expected.json").read_bytes()))
        self.assertEqual(set(envelope), {"pools", "ranked"})
        for row in ranked:
            self.assertEqual(row["score"], row["pace"])
            self.assertIsNone(row["costMultiplier"])
            self.assertIs(row["resetProposed"], False)
        claude = pools["claude"]
        self.assertEqual(claude["asOf"], "2026-12-08T10:00:00Z")
        self.assertEqual(claude["proposedResets"], [])
        self.assertEqual([(layer["name"], layer["drainWithin"]) for layer in claude["layers"]],
                         [("held-resets", "never"), ("subscription", None), ("supplement", None)])
        go = pools["opencode-go"]
        self.assertAlmostEqual(go["normalRate"], 1 / 744)
        short, monthly = go["layers"][0]["meters"]
        self.assertEqual((short["name"], monthly["name"]), ("5h", "monthly"))
        self.assertEqual((monthly["remainingShare"], monthly["windowSeconds"], monthly["observedAt"]),
                         (0.24, 2678400, "2026-12-08T09:59:59.25Z"))
        self.assertEqual(monthly["source"], {"endpoint": "https://reader.invalid/", "transport": "cpa"})
        for pool, reason in [("idle", "expired-reset"), ("missing", "missing-capture")]:
            self.assertEqual(pools[pool]["layers"][0]["meters"][0]["reason"], reason)


if __name__ == "__main__":
    unittest.main(argv=[sys.argv[0]], verbosity=2)
