"""Check published envelope facts and retry timing at the runner's process boundary.

The Nix check imports the installed package. Local runs use its checkout path.
"""

from datetime import UTC, datetime, timedelta
import json
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch

PACKAGE = Path(__file__).resolve().parents[2] / "python"
if PACKAGE.is_dir():
    sys.path.insert(0, str(PACKAGE))

from pydantic import ValidationError

from credential_usage import runner
from credential_usage.envelope import Envelope, InvalidWindow, Unknown


class TestRunner(unittest.TestCase):
    def test_shared_commands_retain_final_attempt_time_and_safe_outcome(self) -> None:
        start = datetime(2026, 1, 1, tzinfo=UTC)
        attempts = {"fails": iter((2, 1, 3)), "late": iter((7, 2, 0)), "sibling": iter((0,))}
        registrations = [
            runner.ReaderRegistration(name=name, command=command)
            for name, command in (
                ("late-success", "late"),
                ("shared-command", "late"),
                ("repeated-failure", "fails"),
                ("absent-command", None),
                ("healthy-sibling", "sibling"),
            )
        ]
        trace: list[tuple[str, float]] = []
        calls = 0

        def run(argv: list[str], *, timeout: float) -> subprocess.CompletedProcess[str]:
            """Advance the fake clock by one second per process, not per sleep."""
            nonlocal calls
            command = argv[-1].split("\n", 1)[1]
            status = next(attempts.get(command, iter(())), None)
            if status is None:
                self.fail(f"unexpected invocation of {command!r}")
            calls += 1
            trace.append((command, timeout))
            return subprocess.CompletedProcess(argv, status, f"{command} stdout {status}", "private stderr")

        policy = runner.ReaderPolicy(retries=2, retry_delay=0.75, timeout=3.5)
        with patch("time.sleep", side_effect=lambda delay: trace.append(("sleep", delay))):
            captures = runner.capture_readers(
                registrations,
                "bash",
                policy,
                run=run,
                clock=lambda: start + timedelta(seconds=calls),
            )

        expected = {
            # Exhaustion must not lose or mistime a later, unrelated command.
            "healthy-sibling": runner.ReaderSuccess(start.replace(second=7), "sibling stdout 0"),
            # A success after two retries must not use an earlier attempt's output or time.
            "late-success": runner.ReaderSuccess(start.replace(second=3), "late stdout 0"),
            # Exhaustion must report the final exit status without leaking process output.
            "repeated-failure": runner.ReaderFailure(start.replace(second=6), "Reader exited 3"),
        }
        for name, want in expected.items():
            with self.subTest(reader=name):
                self.assertIs(type(captures[name]), type(want))
                self.assertEqual(vars(captures[name]), vars(want))

        # Neither an alias nor a registration without a command should start a process.
        # Catch extra attempts, a budget shared across commands, a sleep outside
        # the retry gap, or a timeout applied only to the initial attempt.
        self.assertEqual(trace, [
            ("late", 3.5), ("sleep", 0.75), ("late", 3.5), ("sleep", 0.75), ("late", 3.5),
            ("fails", 3.5), ("sleep", 0.75), ("fails", 3.5), ("sleep", 0.75), ("fails", 3.5),
            ("sibling", 3.5),
        ])


def empty_envelope(**slot_states: dict[str, str]) -> dict[str, object]:
    """Start wire cases with no measurements; each case declares the slots it reads."""
    slots = dict.fromkeys(("accountedSpend", "credits", "grants", "resetInventory"), {"state": "unsupported"})
    return {
        "schemaVersion": 1, "account": dict.fromkeys(("auth_index", "name", "plan")),
        "binding": {"endpoint": "https://usage.test/", "transport": "direct"},
        "observedAt": "2026-01-01T00:00:00Z", "pool": "test",
        "windows": {"monthly": {"state": "missing", "reason": "meter-unreported"}},
        "accountedSpend": None, "balances": [], "bonuses": [], "slotStates": slots | slot_states,
    }


class TestEnvelope(unittest.TestCase):
    def test_reported_usage_is_evidence_not_a_pacing_share(self) -> None:
        window = {"state": "invalid", "reason": "invalid-utilization"}
        percent = {"kind": "percent", "used": 101}
        quantity = {"kind": "quantity", "used": 201, "limit": 200, "unit": "neurons"}
        self.assertEqual(InvalidWindow.model_validate(window).model_dump(), window)
        rounded_together = quantity | {"limit": 2**55 - 1, "used": 2**55 + 1}
        for meter in (percent, percent | {"used": -1}, quantity, rounded_together):
            with self.subTest(meter=meter):
                wire = window | {"reportedUsage": meter}
                self.assertEqual(InvalidWindow.model_validate(wire).model_dump(), wire)
        for meter, reason, message in (
            (percent, "invalid-reset", "requires invalid utilization"),
            (percent | {"used": 0}, window["reason"], "less than 0"),
            (percent | {"used": 100}, window["reason"], "greater than 100"),
            (percent | {"used": float("inf")}, window["reason"], "finite number"),
            (quantity | {"limit": 0}, window["reason"], "greater than 0"),
            (quantity | {"used": float("inf")}, window["reason"], "finite number"),
            (quantity | {"used": 200}, window["reason"], "must exceed its limit"),
        ):
            with self.subTest(meter=meter, reason=reason), self.assertRaisesRegex(ValidationError, message):
                InvalidWindow.model_validate(window | {"reason": reason, "reportedUsage": meter})

    def test_independent_money_facts_survive_json_boundary(self) -> None:
        """Round-trip independent money facts through the same JSON boundary as a Reader capture."""
        observed = {"state": "observed"}
        measured = empty_envelope(accountedSpend=observed)
        missing = empty_envelope(accountedSpend={"state": "unknown", "reason": "spend-unavailable"},
                                 credits={"state": "unknown", "reason": "prepaid-unavailable"})
        start, end, refill = "2026-01-01T00:00:00Z", "2026-01-02T00:00:00Z", "2026-02-01T00:00:00Z"
        spend = {"cost": 12, "currency": "USD", "source": "claude-extra-usage"}
        scoped = spend | {"source": "cpa-manager-plus", "authIndices": ["current", "rotated"]}
        interval = {"startsAt": start, "endsAt": end}
        limit = {"amount": 10, "currency": "USD", "resetsAt": refill}
        balance = {"kind": "credit", "amount": 36, "unit": "USD", "scope": "account", "expiresAt": None,
                   "funding": "purchased", "resetsAt": refill, "usable": None}
        for case, wire in (
            ("cost above cap", measured | {"accountedSpend": spend | {"interval": interval}, "spendLimit": limit}),
            ("cost above cap, scoped to two credentials", measured | {"accountedSpend": scoped | {"interval": interval}, "spendLimit": limit}),
            ("measured zero without a cap", measured | {"accountedSpend": spend | {"cost": 0}}),
            ("known cap only", missing | {"spendLimit": limit}),
            ("zero cap only", missing | {"spendLimit": limit | {"amount": 0}}),
            ("off without a balance", missing | {"creditsUsable": False}),
            ("scoped balance and refill", empty_envelope(credits=observed) | {"balances": [balance]}),
            ("disabled with balance", empty_envelope(credits=observed) | {"balances": [balance], "creditsUsable": False}),
        ):
            with self.subTest(case=case):
                self.assertEqual(json.loads(Envelope.model_validate_json(json.dumps(wire)).model_dump_json()), wire)
        for indices, message in (([], "at least 1 item"), ([" "], "match pattern"), (["current", "current"], "must be distinct")):
            with self.subTest(indices=indices), self.assertRaisesRegex(ValidationError, message):
                Envelope.model_validate_json(json.dumps(measured | {"accountedSpend": scoped | {"authIndices": indices}}))
        empty_range = {"startsAt": "2026-01-01T01:00:00+01:00", "endsAt": start}
        wire = measured | {"accountedSpend": spend | {"interval": empty_range}}
        actual = Envelope.model_validate_json(json.dumps(wire)).model_dump(mode="json")
        self.assertEqual(actual["accountedSpend"]["interval"], {"startsAt": start, "endsAt": start})
        for wire, message in (
            (measured | {"accountedSpend": spend | {"interval": {"startsAt": end, "endsAt": start}}}, "ends before it starts"),
            (measured | {"accountedSpend": spend, "spendLimit": limit | {"currency": "EUR"}}, "currencies must match"),
            (missing | {"spendLimit": limit | {"amount": -1}}, "greater than or equal to 0"),
            (missing | {"spendLimit": limit | {"amount": float("inf")}}, "finite number"),
            (measured | {"spendLimit": limit}, "requires a measurement"),
            (missing | {"accountedSpend": spend}, "only this state permits one"),
            (missing | {"balances": [balance], "creditsUsable": True}, "credit lots require observed credits"),
        ):
            with self.subTest(wire=wire), self.assertRaisesRegex(ValidationError, message):
                Envelope.model_validate_json(json.dumps(wire))

    def test_reset_lots_keep_sourced_terms_exact_expiry_and_fact_ids(self) -> None:
        """Round-trip reset lots through the capture's JSON boundary; an anonymous lot's ID follows only its facts."""
        lot = {"kind": "anonymous-reset", "expiresAt": None, "quantity": 1, "usable": None}
        # Later than observedAt within the same microsecond, so the GPT Reader counts it as usable.
        terms = {"expiresAt": "2026-01-01T00:00:00.0000001Z", "usable": True,
                 "restoredPercent": {"basis": "declared", "value": 100}, "target": {"basis": "documented", "value": "7d"}}
        dated = lot | terms | {"quantity": 2**55 + 1}
        partial = dated | {"restoredPercent": {"basis": "reported", "value": 50}}
        handled = lot | terms | {"kind": "reset", "handle": "vendor"}
        observed = empty_envelope(resetInventory={"state": "observed"})

        def printed(bonuses: list[dict[str, object]]) -> list[dict[str, object]]:
            return json.loads(Envelope.model_validate_json(json.dumps(observed | {"bonuses": bonuses})).model_dump_json())["bonuses"]

        rows = printed([dated, partial, lot, handled])
        ids = [row["id"] for row in rows[:3]]
        self.assertEqual(rows, [dated | {"id": ids[0]}, partial | {"id": ids[1]}, lot | {"id": ids[2]}, handled])
        # A per-process hash would pass every other assertion but break IDs across runs.
        self.assertEqual(ids[2], "anonymous-reset:104715855f5851c7")
        self.assertEqual(len(set(ids)), 3)
        self.assertEqual([row["id"] for row in printed([partial, dated])], ids[1::-1])
        self.assertEqual(printed(rows), rows)
        for fact, change in (
            ("target", {"target": {"basis": "documented", "value": "7d:fable"}}),
            ("target basis", {"target": {"basis": "declared", "value": "7d"}}),
            ("restored amount", {"restoredPercent": {"basis": "declared", "value": 50}}),
            ("restored basis", {"restoredPercent": {"basis": "reported", "value": 100}}),
            ("usability", {"usable": False}),
            ("finer expiry", {"expiresAt": "2026-01-01T00:00:00.0000002Z"}),
        ):
            with self.subTest(fact=fact):
                self.assertNotEqual(printed([dated | change])[0]["id"], ids[0])
        # The GPT Reader hands over its parsed expiry as this pair.
        typed = {"expiresAt": (datetime(2026, 1, 1, tzinfo=UTC), "1")}
        bonuses = Envelope.model_validate(observed | {"bonuses": [dated | typed, handled | typed]}).model_dump(mode="json")["bonuses"]
        self.assertEqual([bonus["expiresAt"] for bonus in bonuses], [terms["expiresAt"]] * 2)
        # A numeric offset is the same instant as its Z spelling, so it prints and hashes the same.
        offset = printed([dated | {"expiresAt": "2025-12-31T23:30:00.0000001-00:30"}])[0]
        self.assertEqual(offset, rows[0])
        zero = {"basis": "reported", "value": 0}
        for bonuses, message in (
            ([dated, dated | {"quantity": 1}], "must share one quantity"),
            ([dated | {"restoredPercent": zero}, dated | {"restoredPercent": zero | {"value": -0.0}}], "must share one quantity"),
            ([dated | {"expiresAt": "2026-01-01T00:00:00,0000001Z"}], "expiry needs"),
            ([dated | {"expiresAt": "2026-01-01T01:00:00+01:00:00.0000001"}], "expiry needs"),
            ([dated | {"expiresAt": [terms["expiresAt"], ""]}], "expiry needs"),
            ([dated | {"id": ids[2]}], "ID does not match its facts"),
            ([dated | {"target": {"basis": "inferred", "value": "7d"}}], "'declared', 'documented' or 'reported'"),
        ):
            with self.subTest(bonuses=bonuses), self.assertRaisesRegex(ValidationError, message):
                printed(bonuses)
        for reason in ("reset-applicability-unknown", "reset-details-unavailable", "reset-eligibility-unknown"):
            state = {"state": "unknown", "reason": reason}
            with self.subTest(reason=reason):
                self.assertEqual(Unknown.model_validate(state).model_dump(), state)
        with self.assertRaisesRegex(ValidationError, "bonus requires an observed inventory"):
            Envelope.model_validate(empty_envelope(resetInventory=state) | {"bonuses": [lot]})

if __name__ == "__main__":
    unittest.main()
