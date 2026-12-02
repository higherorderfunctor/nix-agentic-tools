"""Compare both vendor projections and isolate partial inventory from allowance."""

from contextlib import ExitStack, redirect_stderr, redirect_stdout
from datetime import UTC, datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from io import StringIO
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
from threading import Thread
import time
import unittest
from unittest.mock import patch

from credential_usage.transport import HttpResponse, RequestFailure
from pydantic import TypeAdapter

HERE = Path(__file__).resolve().parent
SOURCE = HERE.parents[1] / "usage"
sys.path.insert(0, str(SOURCE.parent))
from usage import cli, reader

NOW = datetime(2026, 1, 1, tzinfo=UTC)


class Projection(unittest.TestCase):
    """Exercise the checkout's typed boundaries on offline vendor replies."""

    def setUp(self):
        self.assertEqual(Path(reader.__file__).resolve(), SOURCE / "reader.py")
        self.inputs = json.loads((HERE / "input.json").read_text())

    def app(self):
        return reader.project_app(reader.AppUsage.model_validate(self.inputs['app']))

    def wham(self, *, details_available=True):
        replies = {"usage": self.inputs["wham"], "rate-limit-reset-credits": self.inputs["details"]}

        class Fixture:
            def request(self, request):
                resource = request.url.path.rsplit("/", 1)[-1]
                if resource == "rate-limit-reset-credits" and not details_available:
                    raise RequestFailure("offline fixture")
                return HttpResponse(status_code=200, body=json.dumps(replies[resource]))

        return reader.read_wham(Fixture(), None, lambda: NOW)

    def test_duration_wallet_and_earliest_eligible_lots(self):
        expected = json.loads((HERE / 'expected-output.json').read_text())
        for path, measurement in [('app', self.app()), ('wham', self.wham())]:
            with self.subTest(path=path):
                self.assertEqual(TypeAdapter(reader.Measurement).dump_python(measurement, mode='json'), expected[path])

    def test_single_short_meter_and_absent_windows(self):
        for limits, primary, secondary, duration, value, project in [
            (self.inputs['app']['rateLimits'], 'primary', 'secondary', 'windowDurationMins', 2,
             self.app),
            (self.inputs['wham']['rate_limit'], 'primary_window', 'secondary_window', 'limit_window_seconds', 120, self.wham),
        ]:
            with self.subTest(duration=duration):
                limits[primary][duration] = value
                limits[secondary] = None
                missing = {'7d': reader.MissingWindow(state='missing', reason='meter-unreported')}
                self.assertEqual(project().windows, missing)
                limits[primary] = None
                self.assertEqual(project().windows, missing)

    def test_optional_wallet_preserves_windows(self):
        for path, limits, flag, project in [
            ('app', self.inputs['app']['rateLimits'], 'hasCredits', self.app),
            ('wham', self.inputs['wham'], 'has_credits', self.wham),
        ]:
            for wallet, expected in [({flag: True, 'balance': True}, None), ({flag: True, 'balance': '1_234.50'}, None),
                                     ({flag: True}, None), ({flag: False}, [])]:
                with self.subTest(path=path, wallet=wallet):
                    limits['credits'] = wallet
                    measured = project()
                    self.assertEqual(measured.balances, expected)
                    self.assertEqual(set(measured.windows), {'7d'})

    def test_missing_separate_details_uses_only_complete_embedded_inventory(self):
        self.assertEqual(self.wham(details_available=False).resets, 'reset-details-unavailable')
        self.inputs['wham']['rate_limit_reset_credits'].update(self.inputs['details'])
        self.assertEqual(self.wham(details_available=False).resets[0].expiresAt, (datetime.fromisoformat('2090-03-17T17:46:40.987654Z'), ''))

    def test_embedded_inventory_only_replaces_an_absent_detail_array(self):
        self.inputs['wham']['rate_limit_reset_credits'].update(self.inputs['details'])
        body = json.dumps(self.inputs['wham'])
        embedded = self.wham(details_available=False).resets
        for details, expected in [('{}', embedded), ('not json', embedded), ('{"credits":null}', embedded),
                                  ('{"credits":[{"expires_at":"invalid"}]}', 'reset-details-unavailable')]:
            with self.subTest(details=details):
                self.assertEqual(reader.project_wham(body, details, NOW).resets, expected)

    def test_reset_after_clock_in_same_microsecond_is_eligible(self):
        self.inputs['details']['credits'] = [self.inputs['details']['credits'][0] | {'expires_at': '2026-01-01T00:00:00.0000001Z'}]
        self.assertEqual(self.wham().resets[0].expiresAt, (NOW, "1"))

    def test_incomplete_inventory_preserves_allowance(self):
        rows = self.inputs['details']['credits']
        for count, row_patch, reason in [
            (3, {}, 'eligibility-unknown'), ('1', {}, 'applicability-unknown'),
            (1.5, {}, 'applicability-unknown'), (1, {'expires_at': 1.5}, 'details-unavailable'),
            (1, {'expires_at': '3786912000'}, 'details-unavailable'), (0, {'status': 1}, None),
            (1, {'status': None}, 'eligibility-unknown'), (1, {'is_supported_by_plan': 'yes'}, 'eligibility-unknown'),
            (0, {'expires_at': '2090-02-30T00:00:00Z'}, 'details-unavailable'), (0, {}, None),
        ]:
            with self.subTest(count=count, row_patch=row_patch):
                self.inputs['wham']['rate_limit_reset_credits']['applicable_available_count'] = count
                original = rows[0]
                rows[0] = original | row_patch
                measured = self.wham()
                rows[0] = original
                self.assertEqual(measured.resets, 'reset-' + reason if reason else [])
                self.assertEqual(set(measured.windows), {'7d'})


class Binding(unittest.TestCase):
    """Compare the checkout CLI's output and the requests received by a local CPA."""

    def test_invalid_account_terms_fail_before_transport(self):
        for binding in [{}, {'DELEGATE_USAGE_CPA_CODEX_URL': 'http://127.0.0.1'}]:
            with self.subTest(binding=binding), patch.object(cli, 'read_rate_limits') as transport:
                with self.assertRaisesRegex(RequestFailure, '^invalid GPT_USAGE_ACCOUNT_TERMS$'):
                    cli.observation(binding | {'GPT_USAGE_ACCOUNT_TERMS': '{'}, lambda: NOW)
                transport.assert_not_called()

    def test_direct_login_keeps_week_and_credits_but_count_is_not_inventory(self):
        inputs = json.loads((HERE / 'input.json').read_text())
        env = {'GPT_USAGE_ACCOUNT_TERMS': json.dumps(inputs['accountTerms'])}
        with patch.object(cli, 'read_rate_limits', return_value=inputs['app']) as transport:
            envelope = cli.observation(env, lambda: NOW)
        transport.assert_called_once_with(env, None)
        self.assertEqual((envelope.pool, envelope.binding.transport), ('gpt', 'direct'))
        self.assertEqual(envelope.windows['7d'].remainingPercent, 75)
        self.assertEqual(envelope.balances[0].amount, 17.25)
        self.assertIsNone(envelope.balances[0].scope)
        self.assertEqual(envelope.bonuses, [])
        self.assertEqual(envelope.slotStates.resetInventory.reason, 'reset-details-unavailable')

    def test_pinned_missing_and_ambiguous_logins(self):
        self.assertEqual(Path(cli.__file__).resolve(), SOURCE / 'cli.py')
        inputs = json.loads((HERE / 'input.json').read_text())
        # Two eligible lots can share an expiry without being the same lot.
        inputs["details"]["credits"].append(inputs["details"]["credits"][1])
        requests = []
        class Endpoint(BaseHTTPRequestHandler):
            def log_message(self, *args): pass

            def answer(self, value, body=None):
                requests.append([self.command, self.path, self.headers['Authorization'], body])
                self.send_response(200)
                self.end_headers()
                try:
                    if self.command == "POST" and deadline_mode and body["url"].endswith("reset-credits"):
                        for _ in range(20):
                            self.wfile.write(b" ")
                            time.sleep(0.1)
                    self.wfile.write(json.dumps(value).encode())
                except BrokenPipeError:
                    pass

            def do_GET(self):
                self.answer({'files': [{'provider': 'codex', 'account_type': 'oauth', 'auth_index': index,
                                        'name': 'private-label', 'disabled': index == 'disabled',
                                        'id_token': {'chatgpt_account_id': 'account-' + index} if has_account_id else {}}
                                       for index in ('fixture-a', 'fixture-b', 'disabled')]})

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
                reply = inputs['wham'] if body['url'].endswith('/usage') else inputs['details']
                self.answer({'status_code': 200, 'body': json.dumps(reply)}, body)

        with ThreadingHTTPServer(('127.0.0.1', 0), Endpoint) as server, TemporaryDirectory() as tmp, ExitStack() as cleanup:
            worker = Thread(target=server.serve_forever, daemon=True)
            worker.start()
            cleanup.callback(worker.join)
            cleanup.callback(server.shutdown)
            url = f'http://127.0.0.1:{server.server_port}/'
            key = Path(tmp) / 'key'
            key.write_text('fixture-key')
            for pin, error, deadline_mode, has_account_id, applicable_count, unknown_reason in [
                ('fixture-b', None, None, True, 2, None),
                ('fixture-b', None, None, True, None, 'reset-applicability-unknown'),
                ('fixture-b', None, None, True, 4, 'reset-eligibility-unknown'),
                ('fixture-b', None, None, True, 0, None),
                ('fixture-b', None, 'runner', True, 2, 'reset-details-unavailable'),
                ('fixture-b', None, 'standalone', False, 2, 'reset-details-unavailable'),
                (None, 'ambiguous credentials', None, True, 2, None),
                ('disabled', 'no matching credential', None, True, 2, None),
            ]:
                with self.subTest(pin=pin, deadline_mode=deadline_mode, applicable_count=applicable_count):
                    summary = inputs['wham']['rate_limit_reset_credits']
                    if applicable_count is None:
                        summary.pop('applicable_available_count', None)
                    else:
                        summary['applicable_available_count'] = applicable_count
                    settings = {'endpoint': url, 'managementKeyFile': str(key), 'pin': pin, 'policy': {'timeout': 0.4 if deadline_mode == 'standalone' else 5}}
                    env = {'CODEX_USAGE_CPA_BINDING': json.dumps(settings), 'PATH': tmp,
                           'GPT_USAGE_ACCOUNT_TERMS': json.dumps(inputs['accountTerms'])}
                    if deadline_mode == 'runner':
                        env['CREDENTIAL_USAGE_READER_TIMEOUT'] = '1'
                    requests.clear()
                    with redirect_stdout(StringIO()) as out, redirect_stderr(StringIO()) as err:
                        started = time.monotonic()
                        status = cli.main(env, lambda: NOW)
                    if deadline_mode:
                        self.assertLess(time.monotonic() - started, 1, 'reader missed its deadline waiting for reset details')
                    self.assertEqual(status, int(error is not None))
                    self.assertEqual(err.getvalue(), f'usage: {error}\n' if error else '')
                    with self.subTest(wire="requests"):
                        expected_wire = json.loads((HERE / 'expected-requests.json').read_text())
                        if not has_account_id:
                            for post in expected_wire[1:]:
                                del post[3]['header']['Chatgpt-Account-Id']
                        self.assertEqual(requests, expected_wire[:1] if error else expected_wire)
                    if error:
                        self.assertEqual(out.getvalue(), '')
                    else:
                        expected = json.loads((HERE / 'expected-envelope.json').read_text())
                        if unknown_reason or applicable_count == 0:
                            expected['bonuses'] = []
                        if unknown_reason:
                            expected['slotStates']['resetInventory'] = {'state': 'unknown', 'reason': unknown_reason}
                        if not has_account_id:
                            expected['balances'] = json.loads((HERE / 'expected-output.json').read_text())['wham']['balances']
                        expected['binding']['endpoint'] = url
                        self.assertEqual(json.loads(out.getvalue()), expected)


if __name__ == '__main__':
    unittest.main()
