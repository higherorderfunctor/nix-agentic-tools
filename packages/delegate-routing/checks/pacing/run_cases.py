"""Check saved Reader inputs and their normalized observations for the Nix check.

Capture and manifest cases check attribution and reach. Saved snapshots check the
allowance records used by the current ranker.
"""

from datetime import datetime
import json
from pathlib import Path
import sys
from typing import Any
import unittest

from pydantic import BaseModel, ValidationError

sys.path.insert(0, sys.argv[1])
from credential_usage.envelope import Envelope, InvalidWindow
from usage.config import UsageManifest
from usage.scope import Registration
from reader_fixture import read_cases
from usage_normalize import Capture, Snapshot, normalize, read_capture

GPT, CPA, MANIFEST, CASES = map(Path, sys.argv[2:6])


class Case(BaseModel):
    """Carry one saved snapshot to the normalizer."""

    now: int
    snapshot: Any


def shell_window(**changes):
    """Provide the legacy shell window shape still used by packaged usage techniques."""
    return {"remainingPercent": 50, "usedPercent": 50, "resetsAt": "2026-12-11T10:00:00Z",
            "status": None, "windowSeconds": 604800, **changes}


def shell_stdout(window):
    """Emit the shell envelope without a source clock or binding, as its producer does."""
    return json.dumps({"account": {"auth_index": None, "name": None, "plan": None}, "balances": [],
                       "bonuses": [], "pool": "shell", "windows": {"7d": window}})


class Observations(unittest.TestCase):
    """Check captured evidence before and after projection onto registered limits."""
    def test_capture_failures_remain_distinct(self):
        good = shell_stdout(shell_window())
        clock = datetime.fromisoformat("2026-12-08T09:59:59.25Z")
        for label, capture, reason, observed in [
            ("valid shell", Capture(exit=0, finishedAt=clock, stdout=good), None, clock),
            ("no capture", None, "missing-capture", None),
            ("failed command despite good stdout", Capture(exit=1, finishedAt=clock, stdout=good), "exit-nonzero", clock),
            ("invalid JSON", Capture(exit=0, stdout="{"), "invalid-json", None),
            ("missing required inventory fields", Capture(exit=0, stdout='{"windows":{}}'), "invalid-envelope", None),
            ("another pool", Capture(exit=0, stdout=good.replace('"shell"', '"other"')), "pool-mismatch", None),
        ]:
            with self.subTest(label):
                actual = read_capture(capture, Registration(readerPool="shell", pin=None))
                self.assertEqual((actual.reason, actual.observed_at, actual.envelope is not None),
                                 (reason, observed, reason is None))

    def test_bad_shell_timing_preserves_only_a_measured_zero(self):
        registration = Registration(readerPool="shell", pin=None)
        for patch, reason, zero in [
            ({"windowSeconds": 0, "remainingPercent": 0, "usedPercent": 100}, "invalid-duration", 0),
            ({"resetsAt": "bad"}, "invalid-reset", None),
            ({"usedPercent": 51}, "invalid-utilization", None),
        ]:
            with self.subTest(patch):
                actual = read_capture(Capture(exit=0, stdout=shell_stdout(shell_window(**patch))), registration)
                window = actual.envelope.windows["7d"]
                self.assertIsInstance(window, InvalidWindow)
                self.assertEqual((window.reason, window.model_dump().get("remainingPercent")), (reason, zero))

    def test_versioned_capture_keeps_native_evidence_and_source_clock(self):
        for path in (GPT, CPA):
            wire = json.loads(path.read_bytes())
            with self.subTest(pool=wire["pool"]):
                registration = Registration(readerPool=wire["pool"], pin=None)
                result = read_capture(Capture(exit=0, stdout=json.dumps(wire)), registration)
                self.assertIsInstance(result.envelope, Envelope)
                self.assertEqual(result.envelope.model_dump(mode="json"), wire)
                self.assertEqual(result.observed_at, datetime.fromisoformat(wire["observedAt"]))
                wire["windows"] = {}
                bad = read_capture(Capture(exit=0, stdout=json.dumps(wire)), registration)
                self.assertEqual((bad.reason, bad.envelope), ("invalid-envelope", None))

    def test_reach_keeps_only_layers_and_meters_offered_to_the_model(self):
        pacing = UsageManifest.model_validate_json(MANIFEST.read_bytes()).pacing
        limited = next(row for row in pacing.routes if row.id == "fable-limited")
        self.assertEqual(pacing.layer_readers(limited), {
            "held-resets": set(), "subscription": {("test/claude", "7d"), ("test/claude", "7d:fable")},
        })

    def test_manifest_rejects_distinct_wrong_bindings(self):
        raw = MANIFEST.read_bytes()
        UsageManifest.model_validate_json(raw)
        for failure in ("duplicate-model", "duplicate-window-registration", "unknown-meter-layer", "unknown-model"):
            manifest = json.loads(raw)
            pacing = manifest["pacing"]
            meters = pacing["readers"]["test/claude"]["meters"]
            match failure:
                case "duplicate-model":
                    pacing["routes"].append(pacing["routes"][0])
                case "duplicate-window-registration":
                    meters["copy"] = meters["7d"]
                case "unknown-meter-layer":
                    meters["7d"]["layer"] = "another-layer"
                case "unknown-model":
                    meters["7d"]["models"].append("served-spelling")
            with self.subTest(failure), self.assertRaisesRegex(ValidationError, failure):
                UsageManifest.model_validate_json(json.dumps(manifest))

    def test_handwritten_cases_match_the_complete_normalizer_result(self) -> None:
        regressions = {
            "duplicate-window-refuses-configuration": "two limits claim one Reader window",
            "exhausted-window-survives-broken-timing": "a malformed duration hides a recorded zero",
            "expired-reset-is-stale": "an expired reset erases a proven zero or implies a refill",
            "invalid-envelope-keeps-limit": "a structurally invalid Reader result loses the limit slot",
            "invalid-json-keeps-limit": "malformed JSON is mislabeled as an invalid envelope",
            "missing-reset-role-contrast": "gate and pace evidence with no reset are treated alike",
            "missing-window-keeps-limit": "a valid Reader missing the registered window loses the limit slot",
            "nonzero-exit-keeps-limit": "a failed Reader supplies allowance from its stdout",
            "pool-mismatch-keeps-limit": "another pool's Reader supplies evidence",
            "positive-broken-window-becomes-unknown": "an invalid reset still supplies positive allowance",
            "unknown-route-refuses-configuration": "a served model name stands in for the canonical route id",
            "unregistered-window-breaks-scope": "an unexplained extra window leaves scope resolved",
            "valid-window-enforced-states": "unknown or invalid enforcement becomes known and enforced",
        }
        cases = read_cases(CASES)
        self.assertEqual(cases.keys(), regressions.keys())
        for name, (input_path, expected_path) in cases.items():
            with self.subTest(case=name, regression=regressions[name]):
                case = Case.model_validate_json(input_path.read_text())
                expected = json.loads(expected_path.read_text())
                if expected_path.name == "expected-error.json":
                    with self.assertRaises(ValidationError) as failure:
                        Snapshot.model_validate(case.snapshot)
                    self.assertEqual(
                        [(issue["loc"], issue["type"], str(issue.get("ctx", {}).get("error")))
                         for issue in failure.exception.errors()],
                        [(tuple(expected["location"]), "value_error", expected["validationError"])],
                    )
                    limits = case.snapshot["pools"]["budget"]["limits"]
                    for limit, patch in expected["control"].items():
                        limits[limit].update(patch)
                    control = normalize(Snapshot.model_validate(case.snapshot), case.now)
                    self.assertEqual([item.id for item in control.pools["budget"].limits], sorted(limits))
                else:
                    actual = normalize(Snapshot.model_validate(case.snapshot), case.now)
                    self.assertEqual(actual.model_dump(mode="json"), expected)


if __name__ == "__main__":
    unittest.main(argv=[sys.argv[0]], verbosity=2)
