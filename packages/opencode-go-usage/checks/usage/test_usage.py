"""Exercise the checkout Reader against offline OpenCode wire data and independent public output."""

from datetime import datetime
import json
from pathlib import Path
import sys
import unittest

from credential_usage.envelope import Account, Binding
from credential_usage.transport import HttpResponse
from pydantic import HttpUrl, ValidationError

FIXTURES = Path(__file__).resolve().parent
sys.path.insert(0, str(FIXTURES.parents[1]))
from usage import reader


class Reply:
    """Return the supplied wire body to the Reader without accessing a credential or network."""

    def __init__(self, body):
        self.body = body

    def request(self, request):
        return HttpResponse(status_code=200, body=json.dumps(self.body))


class Projection(unittest.TestCase):
    """Check vendor durations, status and strict input acceptance on the bound request path."""

    def setUp(self):
        self.body = json.loads((FIXTURES / "input.json").read_text())
        self.assertEqual(Path(reader.__file__).resolve(), FIXTURES.parents[1] / "usage/reader.py")

    def capture(self):
        return reader.read_usage(
            Reply(self.body), Binding(endpoint=HttpUrl("https://opencode.ai"), transport="direct"),
            Account(auth_index=None, name=None, plan=None), lambda: datetime.fromisoformat("2032-02-28T14:28:00Z"),
        ).model_dump(mode="json")

    def test_projection(self):
        self.assertEqual(self.capture(), json.loads((FIXTURES / "expected-output.json").read_text()))

    def test_duration_names_follow_measurements_not_source_labels(self):
        usage = self.body["usage"]
        del usage["rolling"]["windowSeconds"]
        usage["weekly"]["windowSeconds"] = 0.00001
        usage["monthly"]["windowSeconds"] = 604800
        self.assertEqual({k: v["status"] for k, v in self.capture()["windows"].items()},
                         {"5h": "paused", "0.00001s": "rate-limited", "7d": "ok"})

    def test_weekly_observation_wins_rolling_duration_collision(self):
        self.body["usage"]["rolling"]["windowSeconds"] = 604800
        expected = json.loads((FIXTURES / "expected-output.json").read_text())["windows"]["7d"]
        self.assertEqual(self.capture()["windows"]["7d"], expected)

    def test_wire_reset_forms(self):
        usage = self.body["usage"]
        usage["rolling"]["resetsAt"] = -0.25
        usage["weekly"]["percent"] = 0
        del usage["weekly"]["resetsAt"]
        usage["monthly"]["resetsAt"] = "2032-03-01T01:00:00.987+01:00"
        windows = self.capture()["windows"]
        self.assertEqual(windows["monthly"]["resetsAt"], "2032-03-01T00:00:00Z")
        self.assertEqual(windows["120s"]["resetsAt"], "1969-12-31T23:59:59Z")
        self.assertIsNone(windows["7d"]["resetsAt"])

    def test_unstarted_monthly_needs_duration(self):
        meter = self.body["usage"]["monthly"]
        meter.update(percent=0, resetsAt=None)
        with self.assertRaises(ValidationError) as failure:
            self.capture()
        self.assertEqual([e["loc"] for e in failure.exception.errors()], [("usage", "monthly")])
        meter["windowSeconds"] = 2505600
        self.assertIsNone(self.capture()["windows"]["monthly"]["resetsAt"])

    def test_supplied_monthly_duration_overrides_calendar_month(self):
        self.body["usage"]["monthly"]["windowSeconds"] = 28 * 86400
        self.assertEqual(self.capture()["windows"]["monthly"]["windowSeconds"], 28 * 86400)

    def test_calendar_month(self):
        for date, days in [("0001-01-01", 31), ("2030-03-01", 28), ("2030-05-01", 30), ("2030-01-01", 31), ("2030-03-31", 31)]:
            with self.subTest(date=date):
                self.body["usage"]["monthly"]["resetsAt"] = date + "T00:00:00Z"
                self.assertEqual(self.capture()["windows"]["monthly"]["windowSeconds"], days * 86400)

    def test_malformed_vendor_meter(self):
        for field, value in [("percent", "1"), ("percent", -1), ("percent", 101), ("percent", float("inf")),
                             ("resetsAt", "2030-03-01"), ("resetsAt", None), ("status", 1), ("windowSeconds", 0)]:
            with self.subTest(field=field, value=value):
                meter = self.body["usage"]["rolling"]
                old, meter[field] = meter[field], value
                with self.assertRaises(ValidationError) as failure:
                    self.capture()
                self.assertIn(("usage", "rolling", field) if value is not None else ("usage", "rolling"),
                              [error["loc"] for error in failure.exception.errors()])
                meter[field] = old


if __name__ == "__main__":
    unittest.main()
