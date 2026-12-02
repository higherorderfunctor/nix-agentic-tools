"""Replay vendor replies through the Reader and compare each request and whole envelope."""

from datetime import UTC, datetime
import json
from pathlib import Path
import unittest

from claude import VENDOR, read_usage
from credential_usage.envelope import Account, Binding
from credential_usage.transport import HttpRequest, HttpResponse, RequestFailure


def fixture(name):
    """Load the recorded shape or its independent expected projection beside this check."""
    return json.loads(Path(__file__).with_name(name).read_text())


class Replay:
    """Serve each synthetic response in order, raise a listed failure, and record the requests for comparison."""

    def __init__(self, *responses):
        self.responses = iter(responses)
        self.requests = []

    def request(self, request: HttpRequest) -> HttpResponse:
        self.requests.append(request.model_dump(mode="json"))
        response = next(self.responses)
        if isinstance(response, Exception):
            raise response
        return HttpResponse(status_code=200, body=json.dumps(response))


def read(usage, *replies):
    """Read one envelope from a usage reply followed by the profile and prepaid replies."""
    transport = Replay(usage, *replies)
    result = read_usage(transport, Binding(endpoint=VENDOR, transport="direct"), Account(auth_index=None, name=None, plan=None),
                        "test-reader", lambda: datetime(2026, 1, 1, tzinfo=UTC))
    return transport, result.model_dump(mode="json")


class ExtraUsageTest(unittest.TestCase):
    def setUp(self):
        self.responses, self.expected = fixture("responses.json"), fixture("expected-output.json")

    def usage(self, case):
        return self.responses["usage"] | self.responses["cases"][case]

    def test_spend_cap_and_credit_usability(self):
        for name, fields in self.expected["cases"].items():
            with self.subTest(name=name):
                transport, result = read(self.usage(name), self.responses["profile"], self.responses["prepaid"])
                common = self.expected["common"]
                self.assertEqual(transport.requests, fixture("expected-requests.json"))
                self.assertEqual(result, common | {
                    "accountedSpend": fields["accountedSpend"],
                    "balances": [lot | {"usable": fields["usable"]} for lot in common["balances"]],
                    "slotStates": common["slotStates"] | {"accountedSpend": fields["spendState"]},
                } | {key: fields[key] for key in ("creditsUsable", "spendLimit") if key in fields})

    def test_failed_prepaid_keeps_explicit_off_and_zero_cap(self):
        for failure in (RequestFailure("profile down"), self.responses["profile"]):
            with self.subTest(failure=str(failure)):
                replies = [failure] if isinstance(failure, Exception) else [failure, RequestFailure("prepaid down")]
                _, result = read(self.usage("zero-cap"), *replies)
                fields = self.expected["cases"]["zero-cap"]
                self.assertEqual((result["creditsUsable"], result["spendLimit"], result["accountedSpend"], result["balances"]),
                                 (False, fields["spendLimit"], None, []))
                self.assertEqual(result["slotStates"]["credits"]["state"], "unknown")

    def test_only_weekly_and_named_fable_windows(self):
        for name, windows in self.expected["windows"].items():
            with self.subTest(name=name):
                _, result = read(self.responses["windows"][name], self.responses["profile"], self.responses["prepaid"])
                self.assertEqual(result["windows"], windows)

    def test_grant_count_is_not_a_restoration_amount(self):
        _, result = read(self.usage("headroom") | self.responses["grants"], self.responses["profile"], self.responses["prepaid"])
        grants = self.expected["grants"]
        self.assertEqual(result["bonuses"], grants["bonuses"])
        self.assertEqual({key: result["slotStates"][key] for key in grants["slotStates"]}, grants["slotStates"])


if __name__ == "__main__":
    unittest.main()
