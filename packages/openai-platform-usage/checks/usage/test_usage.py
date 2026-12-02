"""Exercise the checkout CLI and spend projection with recorded-shape organization costs."""

from contextlib import nullcontext, redirect_stderr, redirect_stdout
from datetime import UTC, datetime
from functools import partial
from http.server import BaseHTTPRequestHandler, HTTPServer
from io import StringIO
import json
from pathlib import Path
import secrets
import sys
from tempfile import TemporaryDirectory
from threading import Thread
from time import sleep
from urllib.parse import parse_qsl, urlsplit
import unittest
from unittest.mock import Mock, patch

from pydantic import ValidationError

from credential_usage.transport import DEADLINE_VARIABLE, DirectHttp, HttpPolicy, HttpResponse, RequestFailure

SOURCE = Path(__file__).resolve().parents[2] / "usage"
sys.path.insert(0, str(SOURCE.parent))
from usage import cli, reader


def fixture(name):
    return json.loads(Path(__file__).with_name(name).read_text())


class Projection(unittest.TestCase):
    def setUp(self) -> None:
        self.pages = fixture("cost-pages.json")
        self.http = Mock(spec=DirectHttp)

    def read(self, day=17, hour=0, bodies=None, limit=None):
        if bodies is None:
            bodies = map(json.dumps, self.pages)
        self.http.request.side_effect = [HttpResponse(status_code=200, body=body) for body in bodies]
        return reader.read_costs(self.http, reader.COSTS_ENDPOINT, datetime(2025, 12, day, hour, tzinfo=UTC), 1, "platform", "org-test", limit)

    def test_complete_december_window_without_an_allowance(self) -> None:
        self.assertEqual(Path(reader.__file__).resolve(), SOURCE / "reader.py")
        result = self.read()
        first, second = [dict(call.args[0].url.query_params()) for call in self.http.request.call_args_list]
        self.assertEqual(first, {"start_time": "1764547200", "end_time": "1765929600"})
        self.assertEqual(second, {**first, "page": "page+/="})
        self.assertEqual(result.accountedSpend.cost, 0.3)
        self.assertEqual(result.account.name, "org-test")
        self.assertEqual(self.http.request.call_args_list[0].args[0].headers["OpenAI-Organization"], "org-test")
        self.assertEqual(result.windows["monthly"].state, "missing")

    def test_reset_midnight_has_zero_spend_without_a_request(self) -> None:
        result = reader.read_costs(self.http, reader.COSTS_ENDPOINT, datetime(2024, 2, 1, tzinfo=UTC), 1, "platform", "org-test", 2)
        spend = result.accountedSpend
        self.http.request.assert_not_called()
        self.assertEqual((spend.cost, spend.currency), (0, "USD"))
        self.assertEqual(result.windows["monthly"].state, "missing")
        self.assertEqual(result.spendLimit.amount, 2)
        self.assertEqual(result.spendLimit.resetsAt, datetime(2024, 3, 1, tzinfo=UTC))

    def test_non_usd_spend_cannot_measure_a_usd_grant(self) -> None:
        for page in self.pages:
            page["data"][0]["results"][0]["amount"]["currency"] = "eur"
        with self.assertRaisesRegex(ValidationError, "currencies must match"):
            self.read(limit=200)

    def test_empty_terminal_page_reports_observed_zero_usd(self) -> None:
        self.pages = [{**self.pages[-1], "data": []}]
        result = self.read()
        self.http.request.assert_called_once()
        self.assertEqual((result.accountedSpend.cost, result.accountedSpend.currency, result.slotStates.accountedSpend.state), (0, "USD", "observed"))

    def test_replayed_bucket_is_counted_once(self) -> None:
        self.pages[1]["data"] = self.pages[0]["data"]
        self.assertEqual(self.read().accountedSpend.cost, 0.1)

    def test_conflicting_replay_cannot_hide_later_costs(self) -> None:
        bucket = self.pages[0]["data"][0]
        result = bucket["results"][0]
        result["project_id"] = "project-a"
        for change in ({"project_id": "project-b"}, {"amount": {**result["amount"], "value": 0.2}}):
            with self.subTest(change=change):
                self.pages[1]["data"] = [{**bucket, "results": [{**result, **change}]}]
                with self.assertRaisesRegex(RequestFailure, "conflicting organization costs bucket"):
                    self.read()

    def test_undecodable_exponent_is_a_page_failure(self) -> None:
        body = json.dumps(self.pages[-1]).replace("0.2", "1e99999999999999999999")
        with self.assertRaisesRegex(RequestFailure, "^invalid organization costs page$"):
            self.read(bodies=[body])

    def test_invalid_page_never_publishes_a_subtotal(self) -> None:
        for field, value, failure in (
            ("currency", "eur", "mixed currencies"),
            ("value", "0.2", "invalid organization costs page"),
            ("value", -1, "unrepresentable organization costs"),
        ):
            with self.subTest(field=field, value=value):
                amount = self.pages[1]["data"][0]["results"][0]["amount"]
                before = amount.copy()
                amount[field] = value
                with self.assertRaisesRegex(RequestFailure, failure):
                    self.read()
                amount.update(before)

    def test_bucket_bounds_match_queried_days(self) -> None:
        bucket = self.pages[1]["data"][0]
        for start, end, failure in (
            (1765929600, 1766016000, None),  # A full-day label for a query within one day.
            (1765929600, 1765933200, None),  # Same day, clipped to the exclusive query end.
            ("1765929600", 1766016000, "page"),
            (1764460800, 1764547200, "bucket"),
            (1766016000, 1766102400, "bucket"),
            (1765929600, 1765929600, "bucket"),
            (1765929600, 1766102400, "bucket"),
        ):
            with self.subTest(start=start, end=end):
                bucket.update(start_time=start, end_time=end)
                if failure is None:
                    self.assertEqual(self.read(hour=1).accountedSpend.cost, 0.3)
                else:
                    with self.assertRaisesRegex(RequestFailure, "invalid organization costs " + failure):
                        self.read(hour=1)

    def test_missing_or_repeated_cursor_is_not_a_complete_read(self) -> None:
        for cursor in (None, self.pages[0]["next_page"]):
            with self.subTest(cursor=cursor):
                self.pages[1].update(has_more=True, next_page=cursor)
                with self.assertRaisesRegex(RequestFailure, "invalid organization costs cursor"):
                    self.read()


class CheckoutCli(unittest.TestCase):
    def test_invalid_grant_or_organization_is_rejected_before_key_access(self):
        for flags, reason in (
            (["--limit", "2"], "--limit requires --reset-day 1"),
            (["--limit", "0", "--reset-day", "1"], "finite positive USD amount"),
            (["--limit", "inf", "--reset-day", "1"], "finite positive USD amount"),
            (["--limit", "2", "--reset-day", "15"], "--limit requires --reset-day 1"),
            (["--organization", "org_bad"], "argument --organization: expected an organization ID"),
        ):
            with self.subTest(flags=flags), redirect_stderr(StringIO()) as err, self.assertRaises(SystemExit) as failure:
                cli.main(["--pool", "platform", "--organization", "org-test", "--admin-key-file", "absent", *flags], {}, lambda: datetime.now(UTC))
            self.assertEqual(failure.exception.code, 2)
            self.assertIn(reason, err.getvalue())

    def test_non_usd_spend_against_a_usd_grant_reports_a_public_reason(self):
        pages = fixture("cost-pages.json")
        for page in pages:
            page["data"][0]["results"][0]["amount"]["currency"] = "eur"
        http = Mock(spec=DirectHttp)
        http.request.side_effect = [HttpResponse(status_code=200, body=json.dumps(page)) for page in pages]
        with TemporaryDirectory() as directory, redirect_stdout(StringIO()) as out, redirect_stderr(StringIO()) as err:
            key_file = Path(directory) / "admin-key"
            key_file.write_text("fixture-admin-key\n")
            with patch.object(cli, "DirectHttp", return_value=http):
                code = cli.main(["--admin-key-file", str(key_file), "--pool", "platform", "--organization", "org-test",
                                 "--reset-day", "1", "--limit", "200"], {}, lambda: datetime(2025, 12, 17, tzinfo=UTC))
        self.assertEqual((code, out.getvalue(), err.getvalue()), (1, "", "usage: invalid spend observation\n"))

    def test_blank_pool_is_an_argument_error_before_key_access(self):
        with TemporaryDirectory() as directory, redirect_stderr(StringIO()) as err, self.assertRaises(SystemExit) as failure:
            cli.main(["--pool", " \t", "--organization", "org-test", "--reset-day", "15", "--admin-key-file", str(Path(directory) / "absent")], {}, lambda: datetime.now(UTC))
        self.assertEqual(failure.exception.code, 2)
        self.assertIn("argument --pool: expected a nonblank name", err.getvalue())

    def test_fake_key_never_reaches_output_on_success_or_echoed_http_error(self):
        self.assertEqual(Path(cli.__file__).resolve(), SOURCE / "cli.py")
        key = "fake-" + secrets.token_hex(16)
        records = []

        class Costs(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                url = urlsplit(self.path)
                records.append({"method": self.command, "path": url.path,
                                "query": sorted(map(list, parse_qsl(url.query, keep_blank_values=True))),
                                "authenticated": self.headers.get_all("Authorization") == ["Bearer " + key],
                                "organization": self.headers.get("OpenAI-Organization")})
                self.send_response(status)
                self.end_headers()
                body = json.dumps(pages.pop(0)) if status == 200 else key
                if case == "standalone-drip":
                    for _ in range(12):
                        self.wfile.write(b" ")
                        sleep(0.05)
                self.wfile.write(body.encode())

        with TemporaryDirectory() as directory, HTTPServer(("127.0.0.1", 0), Costs) as server:
            port = server.server_port
            thread = Thread(target=server.serve_forever, daemon=True)
            thread.start()
            self.addCleanup(thread.join)
            try:
                key_file = Path(directory) / "admin-key"
                key_file.write_text(key + "\n")
                argv = ["--admin-key-file", str(key_file), "--pool", "platform", "--organization", "org-test", "--reset-day", "1"]
                endpoint = reader.COSTS_ENDPOINT.build(scheme="http", host="127.0.0.1", port=port,
                                                       path=reader.COSTS_ENDPOINT.path.lstrip("/"))
                for case, flags, status, timeout in (
                    ("expired", [], 403, "0"),
                    ("spend-only", [], 200, "5"),
                    ("grant", ["--limit", "2"], 200, "5"),
                    ("over-limit", ["--limit", "0.1"], 200, "5"),
                    ("denied", [], 403, "5"),
                    ("standalone-drip", [], 200, None),
                ):
                    pages = fixture("cost-pages.json")
                    records.clear()
                    with self.subTest(case=case), redirect_stdout(StringIO()) as out, redirect_stderr(StringIO()) as err:
                        env = {} if timeout is None else {DEADLINE_VARIABLE: timeout}
                        with patch.object(cli, "DirectHttp", partial(DirectHttp, policy=HttpPolicy(timeout=0.4))) if timeout is None else nullcontext():
                            code = cli.main(argv + flags, env, lambda: datetime(2025, 12, 17, microsecond=500000, tzinfo=UTC), endpoint)
                        self.assertFalse(key in out.getvalue() or key in err.getvalue(), "credential appeared in CLI output")
                        if case in ("expired", "standalone-drip"):
                            self.assertEqual((code, out.getvalue(), err.getvalue()), (1, "", "usage: HTTP request deadline passed\n"))
                            self.assertEqual(len(records), 0 if case == "expired" else 1)
                        elif status == 200:
                            self.assertEqual((code, err.getvalue()), (0, ""))
                            self.assertEqual([record.pop("organization") for record in records], ["org-test", "org-test"])
                            self.assertEqual(records, fixture("expected-requests.json"))
                            expected = fixture("expected-output.json")[case]
                            expected["binding"]["endpoint"] = expected["binding"]["endpoint"].format(port=port)
                            self.assertEqual(json.loads(out.getvalue()), expected)
                        else:
                            self.assertEqual((code, out.getvalue(), err.getvalue()), (1, "", "usage: HTTP 403\n"))
            finally:
                server.shutdown()


if __name__ == "__main__":
    unittest.main()
