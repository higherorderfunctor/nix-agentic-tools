"""Feed recorded analytics to the checkout Reader and compare its public observation."""

from datetime import datetime
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock

from credential_usage.envelope import Binding
from credential_usage.transport import HttpResponse, RequestFailure
from pydantic import HttpUrl, ValidationError

HERE = Path(__file__).resolve().parent
OWNER = HERE.parents[1]
sys.path.insert(0, str(OWNER))
from usage import reader

assert Path(reader.__file__).resolve() == OWNER / "usage/reader.py"
ACCOUNT = "0123456789abcdef0123456789abcdef"
SNAPSHOT = datetime.fromisoformat("2027-01-01T01:59:59+02:00")


class Projection(unittest.TestCase):
    """Measure the fixture at a UTC year boundary; malformed replies must not imply capacity."""

    def measure(self, body):
        transport = Mock()
        transport.request.return_value = HttpResponse(status_code=200, body=json.dumps(body))
        result = reader.read_usage(transport, Binding(endpoint=HttpUrl("http://localhost"), transport="cpa"),
                                   "cf-one", reader.DailyAllowance(account_id=ACCOUNT, daily_limit=200), SNAPSHOT)
        query = json.loads(transport.request.call_args.args[0].body)
        self.assertEqual(query["variables"], {"account": ACCOUNT, "date": "2026-12-31"})
        return result.model_dump(mode="json")

    def test_daily_projection(self):
        body = json.loads((HERE / "input.json").read_text())
        self.assertEqual(self.measure(body), json.loads((HERE / "expected-output.json").read_text()))
        account = body["data"]["viewer"]["accounts"][0]
        account["aiInferenceAdaptiveGroups"][0]["sum"]["totalNeurons"] = 201
        self.assertEqual(self.measure(body)["windows"]["daily"], {"state": "invalid", "reason": "invalid-utilization"})
        groups = account["aiInferenceAdaptiveGroups"]
        account["aiInferenceAdaptiveGroups"] = []
        self.assertEqual(self.measure(body)["windows"]["daily"]["usedPercent"], 0)
        wrong_account = account | {"accountTag": "f" * 32}
        for reason, accounts, errors in [
            ("empty groups for wrong account", [wrong_account], []),
            ("missing groups for requested account", [{"accountTag": ACCOUNT}], []),
            ("multiple accounts, requested account first", [account, wrong_account], []),
            ("multiple groups for requested account", [account | {"aiInferenceAdaptiveGroups": groups * 2}], []),
            ("partial reply with errors", [account], [{"message": "fake error"}]),
        ]:
            with self.subTest(reason=reason), self.assertRaisesRegex(RequestFailure, "invalid vendor usage response"):
                self.measure({"errors": errors, "data": {"viewer": {"accounts": accounts}}})

    def test_invalid_aggregates(self):
        body = json.loads((HERE / "input.json").read_text())
        account = body["data"]["viewer"]["accounts"][0]
        for total in (None, -1, float("inf"), True, "25"):
            with self.subTest(total=total), self.assertRaisesRegex(RequestFailure, "invalid vendor usage response"):
                account["aiInferenceAdaptiveGroups"] = [{"sum": {"totalNeurons": total}}]
                self.measure(body)

    def test_invalid_allowance(self):
        for account, limit, field in [("f" * 31, 200, "account_id"), ("z" * 32, 200, "account_id"),
                                      (ACCOUNT, 0, "daily_limit"), (ACCOUNT, "inf", "daily_limit")]:
            with self.subTest(field=field, limit=limit), self.assertRaisesRegex(ValidationError, field):
                reader.DailyAllowance.model_validate_strings({"account_id": account, "daily_limit": str(limit)})


if __name__ == "__main__":
    unittest.main()
