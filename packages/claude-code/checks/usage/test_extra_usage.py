"""Replay recorded vendor replies through the Reader and compare envelopes with independent literal expectations."""

from datetime import UTC, datetime
import json
from pathlib import Path
import unittest

from claude import VENDOR, read_usage
from credential_usage.envelope import Account, Binding
from credential_usage.transport import HttpResponse, RequestFailure

load = lambda name: json.loads(Path(__file__).with_name(name).read_text())
REPLIES, EXPECTED, REQUESTS = load("responses.json"), load("expected-output.json"), load("expected-requests.json")
UNAVAILABLE, BHD_CAP = {"state": "unknown", "reason": "spend-unavailable"}, {"amount": 100, "currency": "BHD"}


class Replay:
    """Serve each reply in order, raise a listed failure, and record the requests."""

    def __init__(self, *replies):
        self.replies, self.requests = iter(replies), []

    def request(self, request):
        self.requests.append(request.model_dump(mode="json"))
        reply = next(self.replies)
        if isinstance(reply, Exception):
            raise reply
        return HttpResponse(status_code=200, body=json.dumps(reply))


def read(usage, profile=REPLIES["profile"], prepaid=REPLIES["prepaid"]):
    """Return the replay and envelope read from a usage, profile and prepaid reply."""
    replay = Replay(usage, profile, prepaid)
    reader = read_usage(replay, Binding(endpoint=VENDOR, transport="direct"), Account(auth_index=None, name=None, plan=None), "test-reader", lambda: datetime(2026, 1, 1, tzinfo=UTC))
    return replay, reader.model_dump(mode="json")


def project(usage, want):
    """Pick the facts a row asserts from the envelope; `absent` marks a field the Reader left out."""
    env = read(usage)[1]
    env |= {"spendState": env["slotStates"]["accountedSpend"], "grantState": env["slotStates"]["grants"], "resetInventory": env["slotStates"]["resetInventory"],
            "lotUsable": [lot["usable"] for lot in env["balances"]]}
    return {key: env.get(key, "absent") for key in want}


class ExtraUsageTest(unittest.TestCase):
    def test_baseline_envelope_and_request_sequence(self):
        replay, env = read(REPLIES["usage"]["headroom"])
        self.assertEqual(env, EXPECTED["baseline"])
        self.assertEqual(replay.requests, [REQUESTS["request"] | {"url": url} for url in REQUESTS["urls"]])

    def test_each_reply_publishes_its_expected_facts(self):
        for name, want in EXPECTED["cases"].items():
            with self.subTest(name=name):
                self.assertEqual(project(REPLIES["usage"][name], want), want)

    def test_unrecognized_or_unreadable_replies_fail_the_read(self):
        for name, reply in REPLIES["invalid"].items():
            with self.subTest(name=name), self.assertRaisesRegex(RequestFailure, "invalid claude usage response"):
                read(reply)

    def test_failed_prepaid_keeps_explicit_off_and_zero_cap(self):
        for failed in ((RequestFailure("profile down"), REPLIES["prepaid"]), (REPLIES["profile"], RequestFailure("prepaid down"))):
            with self.subTest(failed=[str(part) for part in failed if isinstance(part, Exception)]):
                env = read(REPLIES["usage"]["zero-cap"], *failed)[1]
                self.assertEqual((env["creditsUsable"], env["spendLimit"], env["accountedSpend"], env["balances"]), (False, {"amount": 0, "currency": "BHD"}, None, []))
                self.assertEqual(env["slotStates"]["credits"]["state"], "unknown")

    def test_unrepresentable_spend_is_unknown_and_zero_stays_observed(self):
        observed = {"cost": 0, "currency": "BHD", "source": "claude-extra-usage"}, {"state": "observed"}
        rows = {"negative": ({"amount_minor": -1, "exponent": 3}, None, UNAVAILABLE), "overflow": ({"amount_minor": 10**320, "exponent": 2}, None, UNAVAILABLE),
                "underflow": ({"amount_minor": 1, "exponent": 400}, None, UNAVAILABLE), "zero": ({"amount_minor": 0, "exponent": 400}, *observed)}
        for name, (money, spend, state) in rows.items():
            with self.subTest(name=name):
                headroom = REPLIES["usage"]["headroom"]
                usage = headroom | {"spend": {"limit": headroom["spend"]["limit"], "used": {"currency": "BHD"} | money}}
                self.assertEqual(project(usage, ["accountedSpend", "spendState", "spendLimit", "creditsUsable", "windows"]),
                                 {"accountedSpend": spend, "spendState": state, "spendLimit": BHD_CAP, "creditsUsable": True, "windows": EXPECTED["baseline"]["windows"]})


if __name__ == "__main__":
    unittest.main()
