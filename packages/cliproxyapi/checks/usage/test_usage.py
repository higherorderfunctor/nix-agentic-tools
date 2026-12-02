"""Replay synthetic Manager+ replies against the checkout Reader, without reading credentials."""

from copy import deepcopy
from contextlib import redirect_stderr, redirect_stdout
from datetime import datetime
from io import StringIO
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Event, Thread
import unittest
from unittest.mock import patch
from urllib.parse import urlsplit

from urllib3.response import HTTPResponse

from pydantic import HttpUrl

from credential_usage.transport import HttpResponse, RequestFailure

HERE = Path(__file__).resolve().parent
OWNER = HERE.parents[1]
# Only the package check supplies an executable; local runs always use the checkout.
PACKAGED_READER = sys.argv.pop(1) if len(sys.argv) > 1 and Path(sys.argv[1]).is_absolute() else None
sys.path.insert(0, str(OWNER.parent))
from cliproxyapi.usage import accounting, cli, transport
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
        expected_cost = 5
        self.assertEqual(self.read().cost, expected_cost)
        for deleted, flags, ok in [(0, ["other"], True), (1, [], False), (None, [], False), (..., [], False), (0, ..., False), (0, None, False), (0, ["core_metrics_require_raw_events"], False), (0, ["extended_summary_metrics_require_raw_events"], False)]:
            with self.subTest(deleted=deleted, flags=flags):
                self.input["analytics"]["coverage"] = {k: v for k, v in (("raw_deleted_event_count", deleted), ("fidelity_limitations", flags)) if v is not ...}
                if ok:
                    self.assertEqual(self.read().cost, expected_cost)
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

    def test_invalid_analytics_fields(self):
        original = self.input["analytics"]
        for section, values in {
            "summary": {"total_cost": [-1, "5", None], "total_calls": [-1]},
            "model_stats": {"model": [0], "calls": ["many", -1], "total_tokens": ["lots", -1], "cost": ["free", -1]},
            "coverage": {"fidelity_limitations": ["flag"], "raw_deleted_event_count": [-1]},
        }.items():
            for field, invalid in values.items():
                for value in invalid:
                    with self.subTest(section=section, field=field, value=value):
                        analytics = self.input["analytics"] = deepcopy(original)
                        target = analytics[section][0] if section == "model_stats" else analytics.setdefault(section, {})
                        target[field] = value
                        with self.assertRaisesRegex(RequestFailure, "^invalid analytics response$"):
                            self.read()

    def test_model_stats_with_and_without_calls(self):
        analytics = self.input["analytics"]
        for calls, stats, valid in [(4, ..., False), (4, [], False), (0, ..., True), (0, [], True), (0, {}, False)]:
            with self.subTest(calls=calls, stats=stats):
                analytics["summary"] = {"total_calls": calls, "total_cost": 0}
                if stats is ...:
                    analytics.pop("model_stats", None)
                else:
                    analytics["model_stats"] = stats
                if valid:
                    self.assertEqual(self.read().cost, 0)
                else:
                    with self.assertRaisesRegex(RequestFailure, "^invalid analytics response$"):
                        self.read()


class Binding(unittest.TestCase):
    """Run the checkout CLI with a dummy key and intercept HTTP at the Manager+ wire boundary."""

    def setUp(self):
        self.assertEqual(Path(cli.__file__).resolve(), OWNER / "usage/cli.py")
        self.assertEqual(Path(transport.__file__).resolve(), OWNER / "usage/transport.py")
        fixture = json.loads((HERE / "input.json").read_text())
        self.replies = {"/status": fixture["status"], "/v0/management/monitoring/analytics": fixture["analytics"]}
        self.requests = []
        key = Path(self.enterContext(TemporaryDirectory())) / "fake-key"
        key.write_text("not-a-real-key\n\n")
        self.env = {"MANAGER_URL": "http://manager.invalid", "MANAGER_KEY_FILE": str(key)}
        if PACKAGED_READER is None:
            self.env["PYTHONPATH"] = str(OWNER.parent / "credential-usage/python")
        self.http_calls = self.enterContext(patch("urllib3.request", side_effect=self.http))

    def http(self, method, url, *, headers, body, **kwargs):
        self.assertEqual(headers["Authorization"], "Bearer not-a-real-key")
        path = urlsplit(url).path
        self.requests.append([method, path, json.loads(body) if body else None])
        return HTTPResponse(status=200, body=json.dumps(self.replies[path]).encode())

    def arguments(self, *selection, now_ms="1793707200000"):
        return ["--limit", "4", "--reset-day", "1", "--time-zone", "America/Denver", *(["--now-ms", now_ms] if now_ms is not None else []),
                "--pool", "fixture-pool", "--account-name", "fixture-account", *selection]

    def capture(self, *selection, **options):
        args = self.arguments(*selection, **options)
        with redirect_stdout(StringIO()) as out, redirect_stderr(StringIO()) as err:
            status = cli.main(args, self.env)
        self.assertNotIn("not-a-real-key", out.getvalue() + err.getvalue())
        return status, out.getvalue(), err.getvalue()

    def test_rotation_through_fall_back_and_over_limit(self):
        fixture = self

        class Manager(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
                fixture.requests.append([self.command, self.path, json.loads(body) if body else None])
                self.send_response(200 if self.headers.get("Authorization") == "Bearer not-a-real-key" else 401)
                self.end_headers()
                self.wfile.write(json.dumps(fixture.replies[self.path]).encode())

            do_POST = do_GET

        with HTTPServer(("127.0.0.1", 0), Manager) as server:
            url = f"http://127.0.0.1:{server.server_port}"
            Thread(target=server.serve_forever, daemon=True).start()
            try:
                command = ([PACKAGED_READER] if PACKAGED_READER is not None
                           else [sys.executable, "-B", "-m", "cliproxyapi.usage.cli"])
                args = self.arguments("--auth-index", " fixture-old\t", "--auth-index", "fixture-new", "--auth-index", "fixture-old")
                result = subprocess.run([*command, *args], cwd=OWNER.parent, env={**self.env, "MANAGER_URL": url},
                                        capture_output=True, text=True, timeout=10)
            finally:
                server.shutdown()
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        self.assertEqual(self.requests, json.loads((HERE / "expected-requests.json").read_text()))
        expected = json.loads((HERE / "expected-output.json").read_text())
        expected["binding"]["endpoint"] = url + "/"  # The OS assigns the fixture's port.
        self.assertEqual(json.loads(result.stdout), expected)

    def test_default_clock_sets_observation_and_query_interval(self):
        with patch.object(cli, "datetime", wraps=datetime) as clock:
            clock.now.side_effect = lambda zone: datetime(2026, 11, 4, 7, tzinfo=zone)
            status, output, error = self.capture("--auth-index", "fixture", now_ms=None)
        self.assertEqual((status, error), (0, ""))
        self.assertEqual(json.loads(output)["observedAt"], "2026-11-04T14:00:00Z")
        query = self.requests[-1][2]
        self.assertEqual((query["from_ms"], query["to_ms"]), (1793512800000, 1793800800000))

    def test_partial_budget(self):
        status, output, error = self.capture("--auth-index", "fixture", "--limit", "40")
        self.assertEqual((status, error), (0, ""))
        window = json.loads(output)["windows"]["monthly"]
        self.assertEqual((window["usedPercent"], window["remainingPercent"]), (12.5, 87.5))

    def test_request_budget(self):
        for runner_seconds in (None, "4"):
            with self.subTest(runner_seconds=runner_seconds):
                if runner_seconds is not None:
                    self.env["CREDENTIAL_USAGE_READER_TIMEOUT"] = runner_seconds
                self.assertEqual(self.capture("--auth-index", "fixture")[0], 0)
                timeout = self.http_calls.call_args.kwargs["timeout"]
                if runner_seconds is None:
                    self.assertTrue(74 < timeout <= 75)
                else:
                    self.assertTrue(0 < timeout <= float(runner_seconds))

    def test_standalone_deadline_bounds_a_blocked_call(self):
        release = Event()
        def blocked(*args, **kwargs):
            release.wait(1)
            return self.http(*args, **kwargs)

        self.http_calls.side_effect = blocked
        try:
            with patch.object(cli, "HttpPolicy", return_value=transport.HttpPolicy(timeout=0.1)):
                self.assertEqual(self.capture("--auth-index", "fixture"), (1, "", "usage: proxy HTTP request deadline passed\n"))
        finally:
            release.set()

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

    def test_calendar_month_lengths(self):
        for clock, day, zone, seconds, reset in [
            ("1796274000000", "15", "UTC", 2592000, "2026-12-15T00:00:00Z"),
            ("1800003600000", "1", "UTC", 2678400, "2027-02-01T00:00:00Z"),
            ("1802250000000", "1", "UTC", 2419200, "2027-03-01T00:00:00Z"),
            ("1803150000000", "15", "America/Denver", 2415600, "2027-03-15T06:00:00Z"),
        ]:
            with self.subTest(clock=clock):
                status, output, error = self.capture("--auth-index", "fixture", "--now-ms", clock, "--reset-day", day, "--time-zone", zone)
                self.assertEqual((status, error), (0, ""))
                window = json.loads(output)["windows"]["monthly"]
                self.assertEqual((window["windowSeconds"], window["resetsAt"]), (seconds, reset))

    def test_invalid_budget_or_selection_before_request(self):
        for flag, value in (("--limit", "0"), ("--limit", "NaN"), ("--limit", "1e999"), ("--reset-day", "29"),
                            ("--auth-index", "   "), ("--time-zone", "Mars/Olympus_Mons")):
            with self.subTest(flag=flag, value=value):
                self.assertEqual(self.capture("--auth-index", "fixture", flag, value), (1, "", "usage: proxy invalid configuration or clock\n"))
                self.assertEqual(self.requests, [])

    def test_rejects_non_integer_flags_before_request(self):
        for flag, value in (("--reset-day", "1.0"), ("--reset-day", "01"), ("--now-ms", "1000.0")):
            with self.subTest(flag=flag, value=value):
                self.assertEqual(self.capture("--auth-index", "fixture", flag, value), (1, "", "usage: proxy invalid proxy usage arguments\n"))
                self.assertEqual(self.requests, [])

    def test_missing_discovery_or_environment_reports_safe_diagnostic(self):
        # Neither an unselectable credential set nor an unset management binding may reach the network.
        for env, selection, expected in (
            ({}, ("--provider", "fixture"), "usage: proxy credential discovery requires --provider and --base-url\n"),
            ({}, ("--base-url", "https://upstream.invalid"), "usage: proxy credential discovery requires --provider and --base-url\n"),
            ({"MANAGER_URL": ""}, ("--auth-index", "fixture"), "usage: proxy requires MANAGER_URL and MANAGER_KEY_FILE\n"),
            ({"MANAGER_KEY_FILE": None}, ("--auth-index", "fixture"), "usage: proxy requires MANAGER_URL and MANAGER_KEY_FILE\n"),
        ):
            with self.subTest(expected=expected):
                with redirect_stdout(StringIO()) as out, redirect_stderr(StringIO()) as err:
                    # None omits the variable rather than setting it empty.
                    status = cli.main(self.arguments(*selection), {k: v for k, v in (self.env | env).items() if v is not None})
                self.assertEqual((status, out.getvalue(), err.getvalue()), (1, "", expected))
                self.assertEqual(self.requests, [])

    def test_missing_key_reports_safe_diagnostic(self):
        Path(self.env["MANAGER_KEY_FILE"]).unlink()
        self.assertEqual(self.capture("--auth-index", "fixture"), (1, "", "usage: proxy cannot read management key file\n"))
        self.assertEqual(self.requests, [])

    def test_discovery_uses_distinct_indices_at_the_exact_base(self):
        base = "https://upstream.invalid/v1"
        route = "/v8/management/config/api-keys/fixture"
        exact = {"base-url": base, "keys": [{"api-key": "private-upstream-key", "auth_index": "fixture-one"}] * 2}
        self.replies[route] = [exact, {"base-url": base + "/child", "keys": [{"auth_index": "fixture-other"}]}]
        args = ("--provider", "fixture", "--base-url", base)
        status, output, error = self.capture(*args)
        self.assertEqual((status, error), (0, ""))
        self.assertNotIn("private-upstream-key", output)
        capture = json.loads(output)
        self.assertEqual(capture["account"]["auth_index"], "fixture-one")
        self.assertEqual(capture["accountedSpend"]["authIndices"], ["fixture-one"])
        self.assertEqual([(method, path) for method, path, _ in self.requests], [
            ("GET", "/status"), ("GET", route), ("POST", "/v0/management/monitoring/analytics"),
        ])
        self.assertEqual(self.requests[-1][2]["filters"]["auth_indices"], ["fixture-one"])
        exact["keys"].append({"auth_index": "fixture-two"})
        self.assertEqual(self.capture(*args), (1, "", "usage: proxy credential discovery matched 2 credentials; pass --auth-index to pin\n"))

    def test_management_failures_hide_response_body(self):
        for status, reason in [(404, "credential discovery matched 0 credentials; pass --auth-index to pin"), (503, "management HTTP 503")]:
            with self.subTest(status=status):
                self.http_calls.side_effect = [HTTPResponse(status=200, body=b'{"collector":{"collector":"running"}}'),
                                               HTTPResponse(status=status, body=b"private-manager-response")]
                self.assertEqual(self.capture("--provider", "fixture", "--base-url", "https://upstream.invalid"),
                                 (1, "", f"usage: proxy {reason}\n"))

    def test_zero_cost_cli_reports_verified_zero_or_refuses_unverified_coverage(self):
        # A verified queried zero exits 0 with a capture; unverified coverage exits 1
        # with empty stdout and the coverage diagnostic. The accounting layer keeps the
        # full coverage matrix; the CLI pins the verified case and each way coverage is unverified.
        analytics = self.replies["/v0/management/monitoring/analytics"]
        analytics.update(summary={"total_calls": 0, "total_cost": 0}, model_stats=[])
        for coverage, status, expected in (
            ({"raw_deleted_event_count": 0, "fidelity_limitations": []}, 0, None),
            (None, 1, "usage: proxy cost coverage incomplete\n"),
            ({"raw_deleted_event_count": 0}, 1, "usage: proxy cost coverage incomplete\n"),
            ({"raw_deleted_event_count": 0, "fidelity_limitations": ["core_metrics_require_raw_events"]}, 1,
             "usage: proxy cost coverage incomplete\n"),
        ):
            with self.subTest(coverage=coverage):
                analytics["coverage"] = coverage
                status_, output, error = self.capture("--auth-index", "fixture")
                if status == 0:
                    self.assertEqual((status_, error), (0, ""))
                    self.assertEqual(json.loads(output)["accountedSpend"]["cost"], 0)
                else:
                    self.assertEqual((status_, output, error), (1, "", expected))

    def test_unpriced_diagnostic(self):
        self.replies["/v0/management/monitoring/analytics"]["model_stats"][0]["cost"] = 0
        status, output, error = self.capture("--auth-index", "fixture")
        self.assertEqual((status, json.loads(output), error),
                         (1, {"count": 1, "reason": "unpriced-models"}, "usage: proxy 1 models have no price in CPA Manager\n"))

    def test_two_analytics_documents_produce_no_capture(self):
        path = "/v0/management/monitoring/analytics"
        document = json.dumps(self.replies[path]).encode()
        self.http_calls.side_effect = [HTTPResponse(status=200, body=json.dumps(self.replies["/status"]).encode()),
                                       HTTPResponse(status=200, body=document + b"\n" + document)]
        self.assertEqual(self.capture("--auth-index", "fixture"), (1, "", "usage: proxy invalid analytics response\n"))

    def test_large_finite_percent_preserves_full_spend(self):
        self.replies["/v0/management/monitoring/analytics"]["summary"]["total_cost"] = 1e307
        status, output, error = self.capture("--auth-index", "fixture", "--limit", "1e10")
        self.assertEqual((status, error), (0, ""))
        capture = json.loads(output)
        self.assertEqual(capture["accountedSpend"]["cost"], 1e307)
        window = capture["windows"]["monthly"]
        self.assertEqual((window["usedPercent"], window["remainingPercent"]), (100, 0))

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
