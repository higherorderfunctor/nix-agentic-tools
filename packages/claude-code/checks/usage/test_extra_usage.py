"""Replay vendor replies through the Reader and compare each request and whole envelope."""

from datetime import UTC, datetime
import json
from pathlib import Path
import unittest

from claude import VENDOR, read_usage
from credential_usage.envelope import Account, Binding
from credential_usage.transport import HttpRequest, HttpResponse


def fixture(name):
    """Load the recorded shape or its independent expected projection beside this check."""
    return json.loads(Path(__file__).with_name(name).read_text())


class Replay:
    """Serve each synthetic response in order and record the requests for comparison."""

    def __init__(self, *responses):
        self.responses = iter(responses)
        self.requests = []

    def request(self, request: HttpRequest) -> HttpResponse:
        self.requests.append(request.model_dump(mode="json"))
        return HttpResponse(status_code=200, body=json.dumps(next(self.responses)))


class ExtraUsageTest(unittest.TestCase):
    def test_spend_and_credit_usability(self):
        responses = fixture("responses.json")
        expected = fixture("expected-output.json")
        for name, fields in expected["cases"].items():
            with self.subTest(name=name):
                transport = Replay(responses["usage"] | responses["cases"][name], responses["profile"], responses["prepaid"])
                result = read_usage(transport, Binding(endpoint=VENDOR, transport="direct"),
                                    Account(auth_index=None, name=None, plan=None), "test-reader",
                                    lambda: datetime(2026, 1, 1, tzinfo=UTC))
                common = expected["common"]
                self.assertEqual(transport.requests, fixture("expected-requests.json"))
                self.assertEqual(result.model_dump(mode="json"), common | {
                    "accountedSpend": fields["accountedSpend"],
                    "balances": [lot | {"usable": fields["usable"]} for lot in common["balances"]],
                    "slotStates": common["slotStates"] | {"accountedSpend": fields["spendState"]},
                })


if __name__ == "__main__":
    unittest.main()
