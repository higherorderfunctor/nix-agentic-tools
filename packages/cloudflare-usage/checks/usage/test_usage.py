"""Feed recorded analytics to the checkout Reader and compare its public observation."""

from contextlib import redirect_stderr, redirect_stdout
from datetime import datetime, timedelta
from http.server import BaseHTTPRequestHandler, HTTPServer
from io import StringIO
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Event, Thread
import unittest
from unittest.mock import Mock, patch

from credential_usage.envelope import Binding
from credential_usage.transport import DirectHttp, HttpResponse, RequestFailure
from pydantic import HttpUrl, ValidationError

HERE = Path(__file__).resolve().parent
OWNER = HERE.parents[1]
sys.path.insert(0, str(OWNER))
from usage import cli, reader

assert Path(cli.__file__).resolve() == OWNER / "usage/cli.py"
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
        return result.model_dump(mode="json")

    def test_daily_projection(self):
        body = json.loads((HERE / "input.json").read_text())
        self.measure(body)
        account = body["data"]["viewer"]["accounts"][0]
        account["aiInferenceAdaptiveGroups"][0]["sum"]["totalNeurons"] = 201
        self.assertEqual(self.measure(body)["windows"]["daily"], {
            "state": "invalid", "reason": "invalid-utilization",
            "reportedUsage": {"kind": "quantity", "used": 201, "limit": 200, "unit": "neurons"},
        })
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


class ProxyBinding(unittest.TestCase):
    """Compare real management traffic and the checkout CLI's output with independent expected files."""

    def setUp(self):
        root = Path(self.enterContext(TemporaryDirectory()))
        account, key = root / "account", root / "key"
        account.write_text(ACCOUNT + "\n")
        key.write_text("fake-management-key\n")
        self.requests = []
        self.group = {"base-url": f"https://api.cloudflare.com/client/v4/accounts/{ACCOUNT}/ai/run/model",
                      "keys": [{"api-key": "fake-upstream-key", "auth_index": "cf-one"}]}
        unrelated = {"base-url": "https://unrelated.invalid/v1", "keys": [
            {"api-key": "fake-unrelated-key", "auth_index": "other"}]}
        self.groups = [unrelated | {"base-url": ""}, self.group, unrelated]
        self.status = self.vendor_status = 200
        self.vendor_body = (HERE / "input.json").read_text()
        owner = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def reply(self):
                payload = self.rfile.read(int(self.headers.get("Content-Length", 0)))
                owner.requests.append([self.command, self.path, json.loads(payload) if payload else None])
                status = owner.status if self.headers.get("Authorization") == "Bearer fake-management-key" else 403
                self.send_response(status)
                if status == 302:
                    self.send_header("Location", "/redirect-target")
                self.end_headers()
                if self.command == "POST":
                    body = {"status_code": owner.vendor_status, "body": owner.vendor_body}
                else:
                    body = owner.groups if self.path.endswith("/passthrough") else []
                self.wfile.write(json.dumps(body).encode())

            do_GET = do_POST = reply

        server = HTTPServer(("127.0.0.1", 0), Handler)
        self.addCleanup(server.server_close)
        Thread(target=server.serve_forever, args=(0.01,), daemon=True).start()
        self.addCleanup(server.shutdown)
        self.endpoint = f"http://127.0.0.1:{server.server_port}"
        self.env = {"CLOUDFLARE_ACCOUNT_ID_FILE": str(account), "CLOUDFLARE_DAILY_NEURONS_LIMIT": "200"}
        self.pair = {"URL": self.endpoint, "MANAGEMENT_KEY_FILE": str(key)}

    def route_env(self, route):
        return self.env | {f"DELEGATE_USAGE_CPA_{route.upper()}_{k}": v for k, v in self.pair.items()}

    def invoke(self, route, **settings):
        env = self.route_env(route) | settings
        with redirect_stdout(StringIO()) as out, redirect_stderr(StringIO()) as err:
            # The first discovery request takes us across midnight UTC.
            status = cli.main([route], env, lambda: SNAPSHOT + timedelta(seconds=1) if self.requests else SNAPSHOT)
        for secret in [ACCOUNT, "fake-management-key", "fake-upstream-key"]:
            self.assertNotIn(secret, out.getvalue() + err.getvalue())
        return status, out.getvalue(), err.getvalue()

    @patch.dict(os.environ, {"http_proxy": "http://127.0.0.1:1", "HTTP_PROXY": "http://127.0.0.1:1", "no_proxy": "", "NO_PROXY": ""})
    @patch("subprocess.Popen", side_effect=AssertionError("credentials must stay in-process"))
    def test_discovery_and_pinned_override(self, _popen):
        expected = json.loads((HERE / "expected-requests.json").read_text())
        observation = json.loads((HERE / "expected-output.json").read_text())
        observation["binding"]["endpoint"] = self.endpoint + "/"
        for route, settings in [("claude", {}), ("codex", {"CLOUDFLARE_AUTH_INDEX": "cf-override"})]:
            with self.subTest(route=route):
                if settings:
                    expected = expected[-1:]
                    expected[0][2]["auth_index"] = "cf-override"
                    observation["account"].update(auth_index="cf-override", name="cf-override")
                self.requests.clear()
                status, output, diagnostic = self.invoke(route, **settings)
                self.assertEqual((status, diagnostic), (0, ""))
                self.assertEqual(self.requests, expected)
                self.assertEqual(json.loads(output), observation)

    def test_account_id_cannot_be_used_for_attribution(self):
        self.group["keys"][0]["auth_index"] = ACCOUNT
        for settings in [{}, {"CLOUDFLARE_AUTH_INDEX": ACCOUNT}]:
            with self.subTest(pinned=bool(settings)):
                self.assertEqual(self.invoke("claude", **settings),
                                 (1, "", "usage: private account ID in credential attribution\n"))
                self.assertNotIn("POST", [r[0] for r in self.requests])

    @patch.object(cli.CpaBinding, "instance", side_effect=AssertionError("unsafe endpoint reached transport"))
    def test_account_id_in_public_endpoint(self, _instance):
        self.pair["URL"] = f"https://cpa-{ACCOUNT.upper()}.invalid"
        self.assertEqual(self.invoke("codex", CLOUDFLARE_AUTH_INDEX="cf-one"),
                         (1, "", "usage: private account ID in public endpoint\n"))

    @unittest.skipUnless(os.environ.get("PACKAGED_CLOUDFLARE_USAGE"), "requires the packaged command")
    def test_packaged_command_forwards_route(self):
        result = subprocess.run([os.environ["PACKAGED_CLOUDFLARE_USAGE"], "codex"], env=self.route_env("codex"),
                                capture_output=True, text=True, timeout=10)
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        self.assertEqual(json.loads(result.stdout)["account"]["auth_index"], "cf-one")

    def test_standalone_request_timeout(self):
        # Simulate a reply still receiving bytes after the per-request budget has elapsed.
        self.assertEqual(cli.runtime_proxy("codex", self.route_env("codex")).policy.timeout, 75)
        release = Event()

        def slow_send(*args):
            release.wait(2)
            return HttpResponse(status_code=200, body="[]")

        try:
            with patch.object(cli, "REQUEST_SECONDS", 0.05), patch.object(DirectHttp, "send", slow_send):
                self.assertEqual(self.invoke("codex"), (1, "", "usage: HTTP request deadline passed\n"))
        finally:
            release.set()

    def test_ambiguous_keys_never_forward(self):
        self.groups.append(self.group | {"keys": [{"api-key": "fake-second-key", "auth_index": "cf-two"}]})
        status, output, diagnostic = self.invoke("claude")
        self.assertEqual((status, output), (1, ""))
        self.assertIn("requires exactly one distinct key", diagnostic)
        self.assertNotIn("POST", [r[0] for r in self.requests])

    def test_runtime_pair_cannot_borrow_other_key(self):
        self.assertEqual(self.invoke("codex", DELEGATE_USAGE_CPA_CODEX_MANAGEMENT_KEY_FILE="",
                                     DELEGATE_USAGE_CPA_CLAUDE_MANAGEMENT_KEY_FILE=self.pair["MANAGEMENT_KEY_FILE"]),
                         (1, "", "usage: requires both URL and management-key file in the matching runtime pair\n"))
        self.assertEqual(self.requests, [])

    def test_http_failures_stop_at_first_request(self):
        pinned = {"CLOUDFLARE_AUTH_INDEX": "cf-one"}
        for self.status, self.vendor_status, settings, method, diagnostic in [
            (302, 200, pinned, "POST", "management HTTP 302"),
            (401, 200, {}, "GET", "management HTTP 401"),
            (200, 401, pinned, "POST", "vendor HTTP 401"),
        ]:
            with self.subTest(diagnostic=diagnostic):
                self.requests.clear()
                self.assertEqual(self.invoke("claude", **settings), (1, "", f"usage: {diagnostic}\n"))
                self.assertEqual([r[0] for r in self.requests], [method])

    def test_private_non_json_vendor_body(self):
        self.vendor_body = ACCOUNT
        self.assertEqual(self.invoke("codex", CLOUDFLARE_AUTH_INDEX="cf-one"),
                         (1, "", "usage: invalid vendor usage response\n"))


if __name__ == "__main__":
    unittest.main()
