"""Run the checkout Reader against offline z.ai replies and an independent envelope golden."""

from contextlib import redirect_stderr, redirect_stdout
from http.server import BaseHTTPRequestHandler, HTTPServer
from io import StringIO
from tempfile import TemporaryDirectory
from threading import Thread
from datetime import UTC, datetime
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, patch

from pydantic import HttpUrl

from credential_usage.envelope import Account, Binding
from credential_usage.transport import DirectHttp, HttpResponse, Transport

FIXTURES = Path(__file__).resolve().parent
OWNER = FIXTURES.parents[1]
sys.path.insert(0, str(OWNER))
from usage import cli, reader

assert Path(cli.__file__).resolve() == OWNER / "usage/cli.py"
assert Path(reader.__file__).resolve() == OWNER / "usage/reader.py"


class Projection(unittest.TestCase):
    """Exercise response validation and the full published observation through the real Reader."""

    def observe(self, reply):
        """Supply a fixed vendor response, binding and observation time without network access."""
        transport = Mock(spec=Transport)
        transport.request.return_value = HttpResponse(status_code=200, body=json.dumps(reply))
        base = HttpUrl("https://api.z.ai")
        return reader.read_usage(transport, Binding(endpoint=base, transport="direct"),
                                 Account(auth_index=None, name=None, plan=None), base,
                                 lambda: datetime(2030, 1, 1, tzinfo=UTC)).model_dump(mode="json")

    def test_observed_plan_and_windows(self):
        """Nonstandard periods keep exact names, unsupported units vanish and unstarted resets stay null."""
        self.assertEqual(self.observe(json.loads((FIXTURES / "input.json").read_text())),
                         json.loads((FIXTURES / "expected-output.json").read_text()))

    def test_established_window_names(self):
        """Keep the names already consumed for a five-hour, weekly or monthly allowance."""
        for unit, number, name in [(3, 5, "5h"), (6, 1, "7d"), (6, 4, "monthly")]:
            with self.subTest(name=name):
                reply = json.loads((FIXTURES / "input.json").read_text())
                reply["data"]["limits"] = [{"unit": unit, "number": number, "percentage": 0}]
                self.assertEqual(list(self.observe(reply)["windows"]), [name])

    def test_quota_roles_do_not_depend_on_arrival_order(self):
        """A five-hour and a weekly quota are identified by what z.ai measured, never by which row came last."""
        five_hour = {"unit": 3, "number": 5, "percentage": 40, "nextResetTime": 1900000000123}
        weekly = {"unit": 6, "number": 1, "percentage": 70, "nextResetTime": 1900000900123}
        expected = {"5h": {"usedPercent": 40, "windowSeconds": 18000}, "7d": {"usedPercent": 70, "windowSeconds": 604800}}
        for limits in ([five_hour, weekly], [weekly, five_hour]):
            with self.subTest(limits=limits):
                reply = json.loads((FIXTURES / "input.json").read_text())
                reply["data"]["limits"] = limits
                windows = self.observe(reply)["windows"]
                self.assertEqual({name: {key: window[key] for key in ("usedPercent", "windowSeconds")}
                                  for name, window in windows.items()}, expected)

    def test_quotas_resolving_to_one_window_conflict_instead_of_overwriting(self):
        """Two quota rows that resolve to one window name are one ambiguous identity: report the conflict, never the surviving row."""
        unused = {"unit": 3, "number": 5, "percentage": 0, "nextResetTime": None}
        exhausted = {"unit": 3, "number": 5, "percentage": 100, "nextResetTime": 1900000000123}
        # Distinct lengths inside the monthly range share one name; equal lengths alone cannot catch grouping by raw duration.
        twenty_eight_days = {"unit": 6, "number": 4, "percentage": 25, "nextResetTime": 1900000000123}
        thirty_days = {"unit": 3, "number": 720, "percentage": 100, "nextResetTime": 1900000000123}
        for name, first, second in [("5h", unused, exhausted), ("monthly", twenty_eight_days, thirty_days)]:
            for limits in ([first, second], [second, first]):
                with self.subTest(name=name, limits=limits):
                    reply = json.loads((FIXTURES / "input.json").read_text())
                    reply["data"]["limits"] = limits
                    self.assertEqual(self.observe(reply)["windows"], {name: {"state": "invalid", "reason": "conflicting-meter"}})

    def test_invalid_reply_is_not_an_observation(self):
        """Each change to the valid fixture breaks one distinct vendor requirement."""
        for path, value, reason in [
            (("code",), 500, "200"), (("data", "level"), " ", "level"),
            (("data", "limits"), [{"unit": 1}], "no supported"),
            (("data", "limits", 0, "percentage"), 4, "started z.ai limit has no reset"),
            (("data", "limits", 0, "number"), 0, "greater than 0"),
        ]:
            with self.subTest(path=path):
                reply = target = json.loads((FIXTURES / "input.json").read_text())
                for part in path[:-1]:
                    target = target[part]
                target[path[-1]] = value
                with self.assertRaisesRegex(ValueError, reason):
                    self.observe(reply)


class BindingRequests(unittest.TestCase):
    """Drive the checkout CLI against a loopback recorder with only synthetic credentials."""

    def recorder(self, requests, responses):
        """Record traffic separately for each loopback endpoint."""
        class Recorder(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
                wire_defaults = {"accept-encoding", "content-length", "host", "user-agent"}
                requests.append(dict(method=self.command, path=self.path, body=json.loads(body) if body else None,
                                     headers={k: v for k, v in self.headers.items() if k.lower() not in wire_defaults}))
                self.send_response(200 if responses else 404)
                self.end_headers()
                self.wfile.write(json.dumps(responses.pop(0) if responses else None).encode())

            do_POST = do_GET

        server = HTTPServer(("127.0.0.1", 0), Recorder)
        self.addCleanup(server.server_close)
        Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True).start()
        self.addCleanup(server.shutdown)
        return f"http://127.0.0.1:{server.server_port}"

    def setUp(self):
        self.requests, self.responses, self.other_requests = [], [], []
        self.url = self.recorder(self.requests, self.responses)
        self.other_url = self.recorder(self.other_requests, [])
        directory = Path(self.enterContext(TemporaryDirectory()))
        self.env = {"ZAI_API_BASE": self.url + "/custom", "ZAI_API_KEY_FILE": str(directory / "direct")}
        (directory / "direct").write_text("fake-direct\n")
        self.manager_key = directory / "manager"
        self.manager_key.write_text("fake-manager\n")

        self.other_key = directory / "other-manager"
        self.other_key.write_text("fake-other-manager\n")

    def invoke(self, args, overrides):
        """Collect both CLI streams; errors must not disclose a secret either."""
        with redirect_stdout(StringIO()) as out, redirect_stderr(StringIO()) as err:
            status = cli.main(args, self.env | overrides, lambda: datetime(2030, 1, 1, tzinfo=UTC))
        for secret in ("fake-upstream", "fake-manager", "fake-other-manager", "fake-direct"):
            self.assertNotIn(secret, out.getvalue() + err.getvalue())
        return status, out.getvalue(), err.getvalue()

    def test_bound_requests_and_attribution(self):
        """Compare complete observations and application requests for direct and both manager routes."""
        reply = json.loads((FIXTURES / "input.json").read_text())
        requests = json.loads((FIXTURES / "expected-requests.json").read_text())
        def groups(index):
            return [{"base-url": "https://api.z.ai/api/anthropic", "keys": [{"api-key": "fake-upstream", "auth_index": index}]},
                    {"base-url": "https://api.z.ai.example.test", "keys": [{"api-key": "fake-unrelated", "auth_index": "other"}]}]
        for route, collections in [("claude", ()), ("claude", ("claude", "openai-compatibility")),
                                   ("claude", ("codex",)), ("codex", ("openai-compatibility",))]:
            mode = "cpa" if collections else "direct"
            with self.subTest(route=route, collections=collections):
                self.requests.clear()
                self.responses.clear()
                expected = json.loads((FIXTURES / "expected-output.json").read_text())
                expected["binding"] = {"endpoint": self.url + "/", "transport": mode}
                other = "codex" if route == "claude" else "claude"
                env = {f"DELEGATE_USAGE_CPA_{other.upper()}_URL": self.other_url,
                       f"DELEGATE_USAGE_CPA_{other.upper()}_MANAGEMENT_KEY_FILE": str(self.other_key)}
                if mode == "cpa":
                    prefix = f"DELEGATE_USAGE_CPA_{route.upper()}_"
                    env[prefix + "URL"] = self.url
                    env[prefix + "MANAGEMENT_KEY_FILE"] = str(self.manager_key)
                    self.responses.extend(groups("z1" if surface == collections[0] else "duplicate-index") if surface in collections else []
                                          for surface in ("claude", "codex", "openai-compatibility"))
                    self.responses.append({"status_code": 200, "body": json.dumps(reply)})
                    expected["account"].update(auth_index="z1", name="z1")
                else:
                    self.responses.append(reply)
                with patch.object(DirectHttp, "request", autospec=True, side_effect=DirectHttp.request) as calls:
                    status, out, err = self.invoke([route], env)
                # Both routes must opt in; fast loopback replies alone cannot expose an unbounded call.
                self.assertEqual({call.args[0].bound_standalone_calls for call in calls.call_args_list}, {True})
                self.assertEqual(self.other_requests, [])
                self.assertEqual((status, err), (0, ""))
                self.assertEqual(json.loads(out), expected)
                self.assertEqual(self.requests, requests[mode])

    def test_bad_route_or_binding_never_uses_direct_key(self):
        """A usable direct key must not rescue an invalid positional, partial pair or empty discovery."""
        prefix = "DELEGATE_USAGE_CPA_CLAUDE_"
        for args, pair, error in [([], {}, "expected route claude or codex"),
                                  (["claude"], {"URL": self.url}, "incomplete z.ai proxy configuration"),
                                  (["claude"], {"MANAGEMENT_KEY_FILE": str(self.manager_key)}, "incomplete z.ai proxy configuration"),
                                  (["claude"], {"URL": self.url, "MANAGEMENT_KEY_FILE": str(self.manager_key)}, "z.ai proxy requires one matching key")]:
            with self.subTest(pair=pair):
                overrides = {prefix + key: value for key, value in pair.items()}
                self.assertEqual(self.invoke(args, overrides), (1, "", f"usage: {error}\n"))
                self.assertFalse(any(request["headers"].get("Authorization") == "Bearer fake-direct" for request in self.requests))


if __name__ == "__main__":
    unittest.main()
