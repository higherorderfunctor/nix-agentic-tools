"""Exercise the checkout Reader against offline OpenCode wire data and independent public output."""

from contextlib import redirect_stderr, redirect_stdout
from datetime import datetime
from http.server import BaseHTTPRequestHandler, HTTPServer
from io import StringIO
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
from threading import Thread
import unittest
from unittest.mock import patch

from urllib3.response import HTTPResponse

from credential_usage.envelope import Account, Binding
from credential_usage.transport import HttpResponse
from pydantic import HttpUrl, ValidationError

FIXTURES = Path(__file__).resolve().parent
sys.path.insert(0, str(FIXTURES.parents[1]))
from usage import cli, reader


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

    def test_out_of_range_utilization_preserves_sibling_readings(self):
        expected = json.loads((FIXTURES / "expected-output.json").read_text())
        for percent in (-1, 101):
            with self.subTest(percent=percent):
                self.body["usage"]["rolling"]["percent"] = percent
                expected["windows"]["120s"] = {"state": "invalid", "reason": "invalid-utilization",
                                               "reportedUsage": {"kind": "percent", "used": percent}}
                self.assertEqual(self.capture(), expected)

    def test_malformed_vendor_meter(self):
        for field, value in [("percent", "1"), ("percent", float("inf")),
                             ("resetsAt", "2030-03-01T10:30:00+0000"), ("resetsAt", "2030-03-01"), ("resetsAt", None), ("status", 1), ("windowSeconds", 0)]:
            with self.subTest(field=field, value=value):
                meter = self.body["usage"]["rolling"]
                old, meter[field] = meter[field], value
                with self.assertRaises(ValidationError) as failure:
                    self.capture()
                self.assertIn(("usage", "rolling", field) if value is not None else ("usage", "rolling"),
                              [error["loc"] for error in failure.exception.errors()])
                meter[field] = old


class BindingCLI(unittest.TestCase):
    """Exercise the checkout entry point with fake keys and observe both HTTP boundaries."""

    def setUp(self):
        self.assertEqual(Path(cli.__file__).resolve(), FIXTURES.parents[1] / "usage/cli.py")
        self.key = Path(self.enterContext(TemporaryDirectory())) / "key"
        self.expected = json.loads((FIXTURES / "expected-output.json").read_text())
        self.requests = json.loads((FIXTURES / "expected-requests.json").read_text())
        self.body = (FIXTURES / "input.json").read_text()

    def invoke(self, args, env, expected_error=None):
        with redirect_stdout(StringIO()) as out, redirect_stderr(StringIO()) as err:
            code = cli.main(args, env, lambda: datetime.fromisoformat("2032-02-28T14:28:00Z"))
        if expected_error:
            self.assertEqual((code, out.getvalue(), err.getvalue()), (1, "", f"opencode-usage: {expected_error}\n"))
        else:
            self.assertEqual((code, err.getvalue()), (0, ""))
            self.assertEqual(json.loads(out.getvalue()), self.expected)

    def test_direct_key_and_usage_request(self):
        self.key.write_text("fake-direct\n")
        with patch("urllib3.request", return_value=HTTPResponse(status=200, body=self.body.encode())) as send:
            self.invoke(["claude"], {"OPENCODE_API_KEY_FILE": str(self.key)})
        args, kwargs = send.call_args
        self.assertEqual([*args, kwargs["headers"], kwargs["body"]], self.requests["direct"])

    def test_invalid_vendor_body_is_not_printed(self):
        self.key.write_text("fake-direct")
        rolling = json.loads(self.body)["usage"]["rolling"]
        for case, body in [("invalid JSON", b"fake-private-body"),
                           ("rolling only", json.dumps({"usage": {"rolling": rolling}}).encode())]:
            with self.subTest(case=case), patch("urllib3.request", return_value=HTTPResponse(status=200, body=body)):
                self.invoke(["codex"], {"OPENCODE_API_KEY_FILE": str(self.key)}, "invalid OpenCode Go usage response")

    def test_binding_failures_do_not_fall_back_or_print_input(self):
        direct = {"OPENCODE_API_KEY_FILE": str(self.key)}
        self.key.write_text("fake-direct")
        for args, env, error in [([], direct, "expected route claude or codex"),
                                 (["fake-invalid"], direct, "expected route claude or codex"),
                                 (["codex"], {}, "check OPENCODE_API_KEY_FILE for a readable, single-line Go key"),
                                 *[(["claude"], {**direct, "DELEGATE_USAGE_CPA_CLAUDE_" + field: "fake-value"},
                                    "incomplete proxy configuration") for field in ("URL", "MANAGEMENT_KEY_FILE")]]:
            with self.subTest(args=args, variables=sorted(env)), patch("urllib3.request") as send:
                self.invoke(args, env, error)
                send.assert_not_called()

    def test_proxy_request_and_distinct_keys(self):
        recorded = []
        configs = {}
        reply = {"status_code": 200, "body": self.body}

        class Endpoint(BaseHTTPRequestHandler):
            """Capture management requests and return discovery groups or the vendor reply."""

            def respond(self):
                data = self.rfile.read(int(self.headers.get("Content-Length", 0)))
                recorded.append([self.command, self.path, self.headers.get("Authorization"),
                                 self.headers.get("Content-Type"), json.loads(data) if data else None])
                self.send_response(200)
                self.end_headers()
                self.wfile.write(json.dumps(configs.get(self.path.split("/")[-1], []) if self.command == "GET" else reply).encode())

            do_GET = do_POST = respond

            def log_message(self, *args):
                pass

        server = self.enterContext(HTTPServer(("127.0.0.1", 0), Endpoint))
        thread = Thread(target=server.serve_forever)
        thread.start()
        self.addCleanup(thread.join)
        self.addCleanup(server.shutdown)
        self.key.write_text("fake-manager")
        url = f"http://127.0.0.1:{server.server_port}/"
        self.expected.update(binding={"endpoint": url, "transport": "cpa"}, account={"auth_index": "first", "name": "first", "plan": None})
        def group(key, index, path):
            return {"base-url": "https://opencode.ai" + path, "keys": [{"api-key": key, "auth_index": index}]}
        other_key = self.key.with_name("other-key")
        other_key.write_text("fake-other-manager")
        for route, other in (("claude", "codex"), ("codex", "claude")):
            env = {}
            for runtime, key in ((route, self.key), (other, other_key)):
                prefix = "DELEGATE_USAGE_CPA_" + runtime.upper() + "_"
                env.update({prefix + "URL": url, prefix + "MANAGEMENT_KEY_FILE": str(key)})
            configs.update(claude=[group("fake-shared", "first", "/inference/go")],
                           codex=[group("fake-shared", "second", "/inference/go/openai/v1"), group("fake-other", "wrong", "/inference/gox")])
            recorded.clear()
            self.invoke([route], env)
            self.assertEqual(recorded, self.requests["cpa"])
        configs["openai-compatibility"] = [group("fake-distinct", "third", "/inference/go")]
        for label in ("ambiguous", "absent"):
            with self.subTest(binding=label):
                if label == "absent":
                    configs.clear()
                recorded.clear()
                self.invoke([route], env, "proxy requires exactly one distinct Go key with an auth index")
                self.assertEqual(recorded, self.requests["cpa"][:-1])


if __name__ == "__main__":
    unittest.main()
