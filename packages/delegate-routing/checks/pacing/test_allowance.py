# cspell:ignore sitecustomize
"""Run the installed replay CLI against saved December windows and independent answers."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


HELPER, CASE, SCRIPTS, MANIFEST = sys.argv[1:5]
CASE = Path(CASE)
sys.path.insert(0, SCRIPTS)
from usage.config import UsageManifest
from usage.replay import Replay
# Audit subprocess calls independently of the commands that record their execution.
TRIPWIRE = '''
import os
from pathlib import Path
import sys

log = Path(os.environ["REPLAY_TRIPWIRE"])
log.write_text("armed\\n")

def record(event, _):
    if event == "subprocess.Popen":
        with log.open("a") as stream:
            print("subprocess", file=stream)

sys.addaudithook(record)
'''


def round_for_fixture(number):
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

    def test_missing_baseline_capture_keeps_known_subtotal(self):
        """A missing capture does not erase the registered baseline or the known supplement."""
        raw = json.loads((CASE / "input.json").read_bytes())
        del raw["readers"]["test/claude"]
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "input.json"
            path.write_text(json.dumps(raw))
            result = subprocess.run([HELPER, "--replay", str(path)], capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        card = json.loads(result.stdout)["pools"]["claude"]
        self.assertEqual((round_for_fixture(card["normalRate"]), round_for_fixture(card["pace"])), (0.005952380952, 0.5))
        self.assertEqual(card["omittedLayers"], {"held-resets": "no-meter", "subscription": "meter-rate-unknown"})

    def test_each_row_uses_its_reachable_baseline(self):
        """Disjoint rows can use different periods without assigning either one to the pool."""
        manifest = json.loads(Path(MANIFEST).read_bytes())
        pacing = manifest["pacing"]
        monthly = next(row for row in pacing["routes"] if row["id"] == "go")
        short = {**monthly, "id": "go-short", "offers": [{**monthly["offers"][0], "model": "go-short"}]}
        pacing["routes"] = [monthly, short]
        pacing["readers"] = {"test/go": pacing["readers"]["test/go"]}
        specs = pacing["readers"]["test/go"]["meters"]
        specs["monthly"]["models"] = ["go"]
        specs["5h"].update(baseline=True, models=["go-short"])
        raw = json.loads((CASE / "input.json").read_bytes())
        raw["readers"] = {"test/go": raw["readers"]["test/go"]}
        replay = Replay.model_validate_json(json.dumps(raw))
        actual = replay.envelope(UsageManifest.model_validate_json(json.dumps(manifest)))
        self.assertEqual([(row.id, round_for_fixture(row.pace)) for row in actual.ranked],
                         [("go", 0.31), ("go-short", 0.016666666667)])
        card = actual.pools["opencode-go"]
        self.assertEqual((card.normalRate, card.normalRateReason, card.pace), (None, "mixed-baselines", None))
        for spec in specs.values():
            spec["baseline"] = False
        card = replay.envelope(UsageManifest.model_validate_json(json.dumps(manifest))).pools["opencode-go"]
        self.assertEqual((card.normalRate, card.normalRateReason, card.pace, card.omittedLayers),
                         (None, "no-baseline", None, {}))
        self.assertGreater(card.rate, 0)

    def test_unusable_meter_evidence_keeps_layer_unknown(self):
        """Missing or invalid windows retain their diagnostic evidence without supplying pace."""
        manifest = UsageManifest.model_validate_json(Path(MANIFEST).read_bytes())
        raw = json.loads((CASE / "input.json").read_bytes())
        observed = json.loads(raw["readers"]["test/idle"]["stdout"])
        valid = {**observed["windows"]["7d"], "remainingPercent": 50, "usedPercent": 50,
                 "resetsAt": "2026-12-10T10:00:00Z"}
        overage = {"kind": "percent", "used": 105}
        for label, window, reason, share, reported in [
            ("enforced", {**valid, "enforced": True}, None, 0.5, None),
            ("enforcement unknown", valid, None, 0.5, None),
            ("not enforced", {**valid, "enforced": False}, "not-enforced", 0.5, None),
            ("expired reset", {**valid, "resetsAt": raw["asOf"]}, "expired-reset", 0.5, None),
            ("reset outside window", {**valid, "resetsAt": "2026-12-16T10:00:00Z"}, "invalid-reset", 0.5, None),
            ("missing reset", {**valid, "resetsAt": None}, "missing-reset", 0.5, None),
            ("zero with invalid timing", {"state": "invalid", "reason": "invalid-reset", "remainingPercent": 0},
             "invalid-reset", 0.0, None),
            ("overage", {"state": "invalid", "reason": "invalid-utilization", "reportedUsage": overage},
             "invalid-utilization", None, overage),
            ("declared missing", {"state": "missing", "reason": "meter-unreported"}, "meter-unreported", None, None),
        ]:
            with self.subTest(label=label):
                observed["windows"]["7d"] = window
                raw["readers"] = {"test/idle": {"exit": 0, "stdout": json.dumps(observed)}}
                layer, = Replay.model_validate_json(json.dumps(raw)).envelope(manifest).pools["idle"].layers
                meter, = layer.meters
                self.assertEqual((meter.reason, meter.remainingShare, meter.model_dump()["reportedUsage"]),
                                 (reason, share, reported))
                expected = 1 / 96 if reason is None else None
                self.assertEqual((meter.rate, layer.rate), (expected, expected))
                self.assertEqual(layer.remainingCapacity, share if reason is None else None)

    def test_december_windows_rank_models_without_live_calls(self):
        """Per-meter pace, repeated layers, nested raw rates, or idle refills would change these rows."""
        manifest = json.loads(Path(MANIFEST).read_bytes())
        reader, = manifest["readers"]
        picker, = manifest["pickerEntries"]
        self.assertIn("REPLAY_TRIPWIRE", reader["command"])
        self.assertIn("REPLAY_TRIPWIRE", picker["command"])
        self.assertEqual(len(manifest["pacing"]["readers"]), 8)
        for name, registration in manifest["pacing"]["readers"].items():
            with self.subTest(reader=name):
                self.assertIn("REPLAY_TRIPWIRE", registration["command"])
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "sitecustomize.py").write_text(TRIPWIRE)
            log = root / "calls"
            env = dict(os.environ, REPLAY_TRIPWIRE=str(log))
            env["PYTHONPATH"] = os.pathsep.join(filter(None, [directory, env.get("PYTHONPATH")]))
            launch_context = root / "context.json"
            launch_context.write_text(json.dumps({
                "nonInteractive": False, "proposerFamily": "sol", "roles": {"writer": {"effort": "medium"}},
                "taskSummary": "exercise live Reader and picker commands",
                "techniques": [{"efforts": ["medium"], "model": picker["model"], "runtime": picker["runtime"],
                                "technique": picker["technique"]}],
            }))
            live = ["--launch-context", str(launch_context)]
            replay = ["--replay", str(CASE / "input.json")]
            for label, argv, message in [
                ("live control", [*live, "--role", "writer"], None),
                ("replay with saved-plan validation", [*replay, "--check-plan", str(CASE / "expected.json")],
                 "--replay does not take live planning arguments"),
                ("replay with live cap", [*replay, "--max-concurrency", "2"],
                 "--replay does not take live planning arguments"),
                ("live without role", live, "the following arguments are required: --role"),
            ]:
                with self.subTest(label=label):
                    attempt = subprocess.run([HELPER, *argv], capture_output=True, env=env, text=True, timeout=10)
                    self.assertEqual(attempt.returncode, 0 if message is None else 2, attempt.stdout + attempt.stderr)
                    response = json.loads(attempt.stdout)
                    if message is None:
                        self.assertEqual(response["picker"]["provenance"]["model"], picker["model"])
                        self.assertEqual(log.read_text(), "armed\nsubprocess\nreader\nsubprocess\npicker\n")
                    else:
                        self.assertEqual(response, {"status": "invalid-request", "errors": [{"path": "argv", "message": message}]})
                        self.assertEqual(log.read_text(), "armed\n")
            result = subprocess.run([HELPER, *replay], capture_output=True, env=env, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual(log.read_text(), "armed\n", "replay entered the live Reader or picker path")
        self.assertEqual(result.stderr, "")
        envelope = json.loads(result.stdout)
        ranked, pools = envelope["ranked"], envelope["pools"]
        actual = {
            "ranked": [[row["id"], row["model"], row["pool"], row["layers"], round_for_fixture(row["rate"]),
                        round_for_fixture(row["pace"]), row["state"]] for row in ranked],
            "pools": {name: [round_for_fixture(card["rate"]), round_for_fixture(card["pace"]), card["omittedLayers"]]
                      for name, card in pools.items()},
        }
        self.assertEqual(actual, json.loads((CASE / "expected.json").read_bytes()))
        scores = {row["id"]: row["score"] for row in ranked}
        # Equal scores, including nulls, prefer pool order before model ID order.
        self.assertIsNotNone(scores["zz-standard"])
        self.assertEqual(scores["zz-standard"], scores["aa-glm"])
        self.assertIsNone(scores["zz-idle"])
        self.assertIsNone(scores["aa-missing"])
        self.assertEqual(set(envelope), {"pools", "ranked"})
        for row in ranked:
            self.assertEqual(row["score"], row["pace"])
            self.assertIsNone(row["costMultiplier"])
            self.assertIs(row["resetProposed"], False)
        claude = pools["claude"]
        self.assertEqual(claude["asOf"], "2026-12-08T10:00:00Z")
        self.assertEqual(claude["proposedResets"], [])
        self.assertEqual([layer["name"] for layer in claude["layers"]], ["held-resets", "subscription", "supplement"])
        go = pools["opencode-go"]
        self.assertAlmostEqual(go["normalRate"], 1 / 744)
        self.assertIsNone(go["layers"][0]["remainingCapacity"], "5h and monthly shares are not comparable")
        short, monthly = go["layers"][0]["meters"]
        self.assertEqual((short["name"], monthly["name"]), ("5h", "monthly"))
        self.assertEqual((monthly["remainingShare"], monthly["windowSeconds"], monthly["observedAt"]),
                         (0.24, 2678400, "2026-12-08T09:59:59.25Z"))
        self.assertEqual(monthly["source"], {"endpoint": "https://reader.invalid/", "transport": "cpa"})
        self.assertEqual(pools["missing"]["layers"][0]["meters"][0]["reason"], "missing-capture")


if __name__ == "__main__":
    unittest.main(argv=[sys.argv[0]], verbosity=2)
