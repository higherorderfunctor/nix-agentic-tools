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


def expand(value, parts):
    """Replace each `$name` with its shared part and merge a `from` part with its named overrides."""
    if isinstance(value, str) and value.startswith("$"):
        return expand(parts[value[1:]], parts)
    if isinstance(value, list):
        return [expand(item, parts) for item in value]
    if isinstance(value, dict):
        value = {key: expand(item, parts) for key, item in value.items()}
        return value if "from" not in value else value.pop("from") | value
    return value


def read(usage, *replies):
    """Read one envelope from a usage reply followed by the profile and prepaid replies."""
    transport = Replay(usage, *replies)
    result = read_usage(transport, Binding(endpoint=VENDOR, transport="direct"), Account(auth_index=None, name=None, plan=None),
                        "test-reader", lambda: datetime(2026, 1, 1, tzinfo=UTC))
    return transport, result.model_dump(mode="json")


class ExtraUsageTest(unittest.TestCase):
    def setUp(self):
        self.responses, self.expected = fixture("responses.json"), fixture("expected-output.json")
        self.profile, self.prepaid = self.responses["profile"], self.responses["prepaid"]

    def reply(self, section, name):
        return expand(self.responses[section][name], self.responses["parts"])

    def usage(self, name):
        return self.responses["usage"] | self.reply("cases", name)

    def want(self, value):
        return expand(value, self.expected["parts"])

    def read_wallet(self, usage):
        return read(usage, self.profile, self.prepaid)[1]

    def test_request_shape_and_order(self):
        transport, _ = read(self.usage("headroom"), self.profile, self.prepaid)
        expected = fixture("expected-requests.json")
        self.assertEqual(transport.requests, [expected["request"] | {"url": url} for url in expected["urls"]])

    def test_spend_cap_and_credit_usability(self):
        common = self.want(self.expected["common"])
        for name, fields in self.expected["cases"].items():
            with self.subTest(name=name):
                fields = self.expected["defaults"] | fields
                usable = fields["usable"]
                want = common | {
                    "accountedSpend": self.want(fields["spend"]),
                    "balances": [lot | {"usable": usable} for lot in common["balances"]],
                    "slotStates": common["slotStates"] | {"accountedSpend": self.want(fields["state"])},
                } | ({} if usable is None else {"creditsUsable": usable}) | (
                    {"spendLimit": self.want(fields["cap"])} if "cap" in fields else {}
                )
                self.assertEqual(self.read_wallet(self.usage(name)), want)

    def test_failed_prepaid_keeps_explicit_off_and_zero_cap(self):
        for failure in (RequestFailure("profile down"), self.profile):
            with self.subTest(failure=str(failure)):
                replies = [failure] if isinstance(failure, Exception) else [failure, RequestFailure("prepaid down")]
                _, result = read(self.usage("zero-cap"), *replies)
                self.assertEqual((result["creditsUsable"], result["spendLimit"], result["accountedSpend"], result["balances"]),
                                 (False, self.want("$cap-zero-bhd"), None, []))
                self.assertEqual(result["slotStates"]["credits"]["state"], "unknown")

    def test_only_weekly_and_named_fable_windows(self):
        for name, windows in self.expected["windows"].items():
            with self.subTest(name=name):
                result = self.read_wallet(self.reply("windows", name))
                self.assertEqual(result["windows"], expand(windows, self.expected["parts"]))

    def test_sparse_reply_keeps_wallet_facts(self):
        result = self.read_wallet(self.reply("windows", "wallet-only"))
        self.assertEqual((result["creditsUsable"], result["spendLimit"]), (False, self.want("$cap-zero-bhd")))

    def test_unreadable_limits_without_weekly_are_a_failed_read(self):
        with self.assertRaisesRegex(RequestFailure, "invalid claude usage response"):
            self.read_wallet(self.reply("windows", "unreadable-limits-without-weekly"))

    def test_malformed_spend_is_unknown_and_keeps_cap_and_weekly(self):
        malformed = {
            "negative": {"amount_minor": -1, "exponent": 3},
            "overflow": {"amount_minor": 10**320, "exponent": 2},
            "underflow": {"amount_minor": 1, "exponent": 400},
        }
        for name, money in malformed.items():
            with self.subTest(name=name):
                spend = self.responses["parts"]["cap-bhd"] | {"currency": "BHD"} | money
                result = self.read_wallet(self.usage("headroom") | {"spend": {"limit": self.responses["parts"]["cap-bhd"], "used": spend}})
                self.assertEqual((result["accountedSpend"], result["spendLimit"], result["windows"], result["creditsUsable"]),
                                 (None, self.want("$cap-bhd"), self.want(self.expected["common"]["windows"]), True))
                self.assertEqual(result["slotStates"]["accountedSpend"], self.want("$unavailable"))

    def test_reported_zero_spend_stays_observed(self):
        spend = {"limit": self.responses["parts"]["cap-bhd"], "used": {"amount_minor": 0, "currency": "BHD", "exponent": 400}}
        result = self.read_wallet(self.usage("headroom") | {"spend": spend})
        self.assertEqual(result["accountedSpend"], self.want("$spend-bhd") | {"cost": 0})
        self.assertEqual(result["slotStates"]["accountedSpend"], self.want("$observed"))

    def test_grant_count_is_not_a_restoration_amount(self):
        result = self.read_wallet(self.usage("headroom") | self.responses["grants"])
        grants = self.expected["grants"]
        self.assertEqual(result["bonuses"], grants["bonuses"])
        self.assertEqual({key: result["slotStates"][key] for key in grants["slotStates"]}, grants["slotStates"])


if __name__ == "__main__":
    unittest.main()
