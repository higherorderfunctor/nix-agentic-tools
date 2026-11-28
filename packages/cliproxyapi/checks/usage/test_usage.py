"""Replay synthetic Manager+ replies against the checkout Reader, without reading credentials."""

from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
from urllib.parse import urlsplit

from urllib3.response import HTTPResponse

from pydantic import HttpUrl

from credential_usage.transport import HttpResponse, RequestFailure

HERE = Path(__file__).resolve().parent
OWNER = HERE.parents[1]
sys.path.insert(0, str(OWNER.parent))
from cliproxyapi.usage import accounting, cli
from cliproxyapi.usage.transport import CpaInstance


class Projection(unittest.TestCase):
    """Drive the real request path with compact replies matching the Manager+ wire fields."""

    def setUp(self):
        self.assertEqual(Path(accounting.__file__).resolve(), OWNER / "usage/accounting.py")
        self.requests = []
        self.input = json.loads((HERE / "input.json").read_text())
        self.instance = CpaInstance(HttpUrl("http://manager.invalid"), self)
        self.query = accounting.AccountingQuery(from_ms=1, to_ms=2, time_zone="UTC", filters=accounting.CredentialFilter(auth_indices=("fixture-index",)))

    def request(self, request):
        self.requests.append((request.method, request.url.path, json.loads(request.body) if request.body else None))
        replies = {("GET", "/status"): "status", ("POST", "/v0/management/monitoring/analytics"): "analytics"}
        return HttpResponse(status_code=200, body=json.dumps(self.input[replies[request.method, request.url.path]]))

    def read(self):
        return accounting.read_accounted_spend(accounting.RunningCollector(self.instance), self.query)

    def test_credential_and_interval_reach_manager(self):
        self.read()
        self.assertEqual(self.requests, [
            ("GET", "/status", None),
            ("POST", "/v0/management/monitoring/analytics", {
                "from_ms": 1, "to_ms": 2, "time_zone": "UTC",
                "filters": {"auth_indices": ["fixture-index"], "include_failed": True},
                "include": {"summary": True, "summary_profile": "compact", "model_stats": True},
            }),
        ])

    def test_stopped_collector(self):
        self.input["status"]["collector"]["collector"] = "fixture-stopped"
        with self.assertRaisesRegex(RequestFailure, "^collector is not running$"):
            self.read()
        self.assertEqual(self.requests, [("GET", "/status", None)])

    def test_coverage(self):
        expected = json.loads((HERE / "expected-output.json").read_text())["accountedSpend"]
        self.assertEqual(self.read().model_dump(), expected)
        for deleted, flags, ok in [(0, ["other"], True), (1, [], False), (None, [], False), (..., [], False), (0, ..., False), (0, None, False), (0, ["core_metrics_require_raw_events"], False), (0, ["extended_summary_metrics_require_raw_events"], False)]:
            with self.subTest(deleted=deleted, flags=flags):
                self.input["analytics"]["coverage"] = {k: v for k, v in (("raw_deleted_event_count", deleted), ("fidelity_limitations", flags)) if v is not ...}
                if ok:
                    self.assertEqual(self.read().model_dump(), expected)
                else:
                    with self.assertRaisesRegex(RequestFailure, "^cost coverage incomplete$"):
                        self.read()

    def test_unpriced_precedence(self):
        analytics = self.input["analytics"]
        analytics["coverage"] = None
        with self.assertRaisesRegex(RequestFailure, "^cost coverage incomplete$"):
            self.read()
        analytics["summary"]["total_cost"] = 0
        analytics["model_stats"][0].update(cost=0, calls=0)
        analytics["model_stats"][1]["total_tokens"] = 3
        with self.assertRaises(accounting.UnpricedModels) as failure:
            self.read()
        self.assertEqual(failure.exception.count, 2)
        analytics["coverage"] = {"raw_deleted_event_count": "private value"}
        with self.assertRaisesRegex(RequestFailure, "^invalid analytics response$"):
            self.read()

    def test_missing_stats_with_calls(self):
        del self.input["analytics"]["model_stats"]
        with self.assertRaisesRegex(RequestFailure, "^invalid analytics response$"):
            self.read()
        self.input["analytics"]["summary"] = {"total_calls": 0, "total_cost": 0}
        self.assertEqual(self.read().cost, 0)


class Binding(unittest.TestCase):
    """Run the checkout CLI with a dummy key and intercept HTTP at the Manager+ wire boundary."""

    def setUp(self):
        self.assertEqual(Path(cli.__file__).resolve(), OWNER / "usage/cli.py")
        fixture = json.loads((HERE / "input.json").read_text())
        self.replies = {"/status": fixture["status"], "/v0/management/monitoring/analytics": fixture["analytics"]}
        self.requests = []
        key = Path(self.enterContext(TemporaryDirectory())) / "fake-key"
        key.write_text("not-a-real-key\n")
        self.env = {"MANAGER_URL": "http://manager.invalid", "MANAGER_KEY_FILE": str(key)}
        self.http_calls = self.enterContext(patch("urllib3.request", side_effect=self.http))

    def http(self, method, url, *, headers, body, **kwargs):
        self.assertEqual(headers["Authorization"], "Bearer not-a-real-key")
        path = urlsplit(url).path
        self.requests.append([method, path, json.loads(body) if body else None])
        return HTTPResponse(status=200, body=json.dumps(self.replies[path]).encode())

    def capture(self, *selection):
        args = ["--limit", "4", "--reset-day", "1", "--time-zone", "America/Denver", "--now-ms", "1793707200000",
                "--pool", "fixture-pool", "--account-name", "fixture-account", *selection]
        with redirect_stdout(StringIO()) as out, redirect_stderr(StringIO()) as err:
            status = cli.main(args, self.env)
        self.assertNotIn("not-a-real-key", out.getvalue() + err.getvalue())
        return status, out.getvalue(), err.getvalue()

    def test_rotation_through_fall_back_and_over_limit(self):
        status, output, error = self.capture("--auth-index", " fixture-old\t", "--auth-index", "fixture-new", "--auth-index", "fixture-old")
        self.assertEqual((status, error), (0, ""))
        self.assertEqual(self.requests, json.loads((HERE / "expected-requests.json").read_text()))
        self.assertEqual(json.loads(output), json.loads((HERE / "expected-output.json").read_text()))

    def test_request_budget(self):
        for runner_seconds in (None, "4"):
            with self.subTest(runner_seconds=runner_seconds):
                if runner_seconds is not None:
                    self.env["CREDENTIAL_USAGE_READER_TIMEOUT"] = runner_seconds
                self.assertEqual(self.capture("--auth-index", "fixture")[0], 0)
                timeout = self.http_calls.call_args.kwargs["timeout"]
                if runner_seconds is None:
                    self.assertEqual(timeout, 75)
                else:
                    self.assertTrue(0 < timeout <= float(runner_seconds))

    def test_midnight_reset_survives_date_rollback(self):
        # Newfoundland reached November 1, then rolled back into October one minute later.
        start = 1257042600000
        for clock, cost in ((start, 0), (1257043500000, 5)):
            with self.subTest(clock=clock):
                self.requests.clear()
                status, output, error = self.capture("--auth-index", "fixture", "--time-zone", "America/St_Johns", "--now-ms", str(clock))
                self.assertEqual((status, error), (0, ""))
                capture = json.loads(output)
                self.assertEqual(capture["accountedSpend"]["cost"], cost)
                self.assertEqual(capture["windows"]["monthly"]["resetsAt"], "2009-12-01T03:30:00Z")
                if clock == start:
                    self.assertEqual(self.requests, [["GET", "/status", None]])
                else:
                    query = self.requests[-1][2]
                    self.assertEqual((query["from_ms"], query["to_ms"]), (start, clock))

    def test_rejects_non_integer_flags_before_request(self):
        for flag, value in (("--reset-day", "1.0"), ("--reset-day", "01"), ("--now-ms", "1000.0")):
            with self.subTest(flag=flag, value=value):
                self.assertEqual(self.capture("--auth-index", "fixture", flag, value), (1, "", "usage: proxy invalid proxy usage arguments\n"))
                self.assertEqual(self.requests, [])

    def test_missing_key_reports_safe_diagnostic(self):
        Path(self.env["MANAGER_KEY_FILE"]).unlink()
        self.assertEqual(self.capture("--auth-index", "fixture"), (1, "", "usage: proxy cannot read management key file\n"))
        self.assertEqual(self.requests, [])

    def test_discovery_uses_distinct_indices_at_the_exact_base(self):
        base = "https://upstream.invalid/v1"
        route = "/v8/management/config/api-keys/fixture"
        exact = {"base-url": base, "keys": [{"auth_index": "fixture-one"}] * 2}
        self.replies[route] = [exact, {"base-url": base + "/child", "keys": [{"auth_index": "fixture-other"}]}]
        args = ("--provider", "fixture", "--base-url", base)
        status, output, error = self.capture(*args)
        self.assertEqual((status, error), (0, ""))
        self.assertEqual(json.loads(output)["account"]["auth_index"], "fixture-one")
        self.assertEqual(self.requests[-1][2]["filters"]["auth_indices"], ["fixture-one"])
        exact["keys"].append({"auth_index": "fixture-two"})
        self.assertEqual(self.capture(*args), (1, "", "usage: proxy credential discovery matched 2 credentials; pass --auth-index to pin\n"))

    def test_unpriced_diagnostic(self):
        self.replies["/v0/management/monitoring/analytics"]["model_stats"][0]["cost"] = 0
        status, output, error = self.capture("--auth-index", "fixture")
        self.assertEqual((status, json.loads(output), error),
                         (1, {"count": 1, "reason": "unpriced-models"}, "usage: proxy 1 models have no price in CPA Manager\n"))

    def test_computed_percent_overflow(self):
        self.replies["/v0/management/monitoring/analytics"]["summary"]["total_cost"] = 1e308
        self.assertEqual(self.capture("--auth-index", "fixture", "--limit", "1e-10"),
                         (1, "", "usage: proxy used percent is not finite\n"))

    def test_private_or_non_finite_cost_is_not_reported(self):
        for cost in (float("inf"), "private-manager-response"):
            with self.subTest(cost=cost):
                self.replies["/v0/management/monitoring/analytics"]["summary"]["total_cost"] = cost
                self.assertEqual(self.capture("--auth-index", "fixture"), (1, "", "usage: proxy invalid analytics response\n"))


if __name__ == "__main__":
    unittest.main()
