"""Compare both vendor projections and isolate partial inventory from allowance."""

from contextlib import ExitStack, redirect_stdout, redirect_stderr
from http.server import BaseHTTPRequestHandler, HTTPServer
from io import StringIO
from tempfile import TemporaryDirectory
from threading import Thread
from datetime import UTC, datetime
import json
import os
from pathlib import Path
import sys
import time
import unittest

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
        app = reader.project_app(reader.AppUsage.model_validate(self.inputs['app']))
        for path, measurement in [('app', app), ('wham', self.wham())]:
            with self.subTest(path=path):
                self.assertEqual(TypeAdapter(reader.Measurement).dump_python(measurement, mode='json'), expected[path])

    def test_single_short_meter_and_absent_windows(self):
        for limits, primary, secondary, duration, value, project in [
            (self.inputs['app']['rateLimits'], 'primary', 'secondary', 'windowDurationMins', 2,
             lambda: reader.project_app(reader.AppUsage.model_validate(self.inputs['app']))),
            (self.inputs['wham']['rate_limit'], 'primary_window', 'secondary_window', 'limit_window_seconds', 120, self.wham),
        ]:
            with self.subTest(duration=duration):
                limits[primary][duration] = value
                limits[secondary] = None
                self.assertEqual(set(project().windows), {'120s'})
                limits[primary] = None
                with self.assertRaisesRegex(ValueError, 'missing Codex windows'):
                    project()

    def test_optional_wallet_preserves_windows(self):
        for path, limits, flag, project in [
            ('app', self.inputs['app']['rateLimits'], 'hasCredits', lambda: reader.project_app(reader.AppUsage.model_validate(self.inputs['app']))),
            ('wham', self.inputs['wham'], 'has_credits', self.wham),
        ]:
            for wallet, expected in [({flag: True, 'balance': True}, None), ({flag: True, 'balance': '1_234.50'}, None),
                                     ({flag: True}, None), ({flag: False}, [])]:
                with self.subTest(path=path, wallet=wallet):
                    limits['credits'] = wallet
                    measured = project()
                    self.assertEqual(measured.balances, expected)
                    self.assertEqual(set(measured.windows), {'5h', '7d'})

    def test_missing_separate_details_uses_only_complete_embedded_inventory(self):
        self.assertEqual(self.wham(details_available=False).resets, 'codex-reset-details-unavailable')
        self.inputs['wham']['rate_limit_reset_credits'].update(self.inputs['details'])
        self.assertEqual(self.wham(details_available=False).resets, [datetime.fromisoformat('2090-03-17T17:46:40.987654Z')])

    def test_embedded_inventory_only_replaces_an_absent_detail_array(self):
        self.inputs['wham']['rate_limit_reset_credits'].update(self.inputs['details'])
        body = json.dumps(self.inputs['wham'])
        embedded = [datetime.fromisoformat('2090-03-17T17:46:40.987654Z')]
        for details, expected in [('{}', embedded), ('not json', embedded), ('{"credits":null}', embedded),
                                  ('{"credits":[{"expires_at":"invalid"}]}', 'codex-reset-details-unavailable')]:
            with self.subTest(details=details):
                self.assertEqual(reader.project_wham(body, details, NOW).resets, expected)

    def test_reset_after_clock_in_same_microsecond_is_eligible(self):
        self.inputs['details']['credits'] = [self.inputs['details']['credits'][0] | {'expires_at': '2026-01-01T00:00:00.0000001Z'}]
        self.assertEqual(self.wham().resets, [NOW])

    def test_incomplete_inventory_preserves_allowance(self):
        rows = self.inputs['details']['credits']
        for count, patch, reason in [
            (3, {}, 'eligibility-unknown'), ('1', {}, 'applicability-unknown'),
            (1.5, {}, 'applicability-unknown'), (1, {'expires_at': 1.5}, 'details-unavailable'),
            (1, {'expires_at': '3786912000'}, 'details-unavailable'), (0, {'status': 1}, None),
            (1, {'status': None}, 'eligibility-unknown'), (1, {'is_supported_by_plan': 'yes'}, 'eligibility-unknown'),
            (0, {'expires_at': '2090-02-30T00:00:00Z'}, 'details-unavailable'), (0, {}, None),
        ]:
            with self.subTest(count=count, patch=patch):
                self.inputs['wham']['rate_limit_reset_credits']['applicable_available_count'] = count
                original = rows[0]
                rows[0] = original | patch
                measured = self.wham()
                rows[0] = original
                self.assertEqual(measured.resets, 'codex-reset-' + reason if reason else [])
                self.assertEqual(set(measured.windows), {'5h', '7d'})


class Binding(unittest.TestCase):
    """Compare the checkout CLI's output and the requests received by a local CPA."""

    def test_local_handshake_and_deadline_reap_the_child(self):
        with TemporaryDirectory() as tmp:
            program = Path(tmp) / 'codex'
            pid = Path(tmp) / 'pid'
            program.write_text(f'#!{sys.executable}\n' + """import json, os, pathlib, sys, time
assert sys.argv[1:] == ['app-server']
pathlib.Path(os.environ['PID']).write_text(str(os.getpid()))
assert json.loads(input()) == {'id':1,'method':'initialize','params':{'clientInfo':{'name':'usage_check','version':'1.0'}}}
if os.environ.get('STALL'):
    if not os.fork():  # Keep stdout open without answering the request.
        time.sleep(3)
        os._exit(0)
    time.sleep(3)
print('{"method":"notification"}\\n{"id":1,"result":{}}', flush=True)
assert json.loads(input()) == {'method':'initialized'}
assert json.loads(input()) == {'id':2,'method':'account/rateLimits/read'}
print(json.dumps({'id':2,'result':json.loads(os.environ['APP'])}), flush=True)
""")
            program.chmod(0o755)
            env = {'PATH': tmp, 'PID': str(pid), 'APP': json.dumps(json.loads((HERE / 'input.json').read_text())['app'])}
            measured = cli.observation(env, lambda: NOW)
            self.assertEqual(measured.binding.transport, 'direct')
            self.assertEqual(set(measured.windows), {'5h', '7d'})
            pid.unlink()
            started = time.monotonic()
            with self.assertRaisesRegex(reader.RequestFailure, 'app-server reply unavailable'):
                cli.observation(env | {'CREDENTIAL_USAGE_READER_TIMEOUT':'1', 'STALL':'yes'}, lambda: NOW)
            self.assertLess(time.monotonic() - started, 1, 'inherited stdout outlived the reader deadline')
            with self.assertRaises(ProcessLookupError):
                os.kill(int(pid.read_text()), 0)

    def test_pinned_missing_and_ambiguous_logins(self):
        self.assertEqual(Path(cli.__file__).resolve(), SOURCE / 'cli.py')
        inputs = json.loads((HERE / 'input.json').read_text())
        requests = []
        slow_details = False
        class Endpoint(BaseHTTPRequestHandler):
            def log_message(self, *args): pass

            def answer(self, value, body=None):
                requests.append([self.command, self.path, self.headers['Authorization'], body])
                self.send_response(200)
                self.end_headers()
                if self.command == "POST" and slow_details and body["url"].endswith("reset-credits"):
                    time.sleep(2)
                try:
                    self.wfile.write(json.dumps(value).encode())
                except BrokenPipeError:
                    pass

            def do_GET(self):
                self.answer({'files': [{'provider': 'codex', 'account_type': 'oauth', 'auth_index': index,
                                        'name': 'private-label', 'disabled': index == 'disabled',
                                        'id_token': {'chatgpt_account_id': 'account-' + index}}
                                       for index in ('fixture-a', 'fixture-b', 'disabled')]})

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
                reply = inputs['wham'] if body['url'].endswith('/usage') else inputs['details']
                self.answer({'status_code': 200, 'body': json.dumps(reply)}, body)

        expected_requests = json.loads((HERE / 'expected-requests.json').read_text())
        with HTTPServer(('127.0.0.1', 0), Endpoint) as server, TemporaryDirectory() as tmp, ExitStack() as cleanup:
            worker = Thread(target=server.serve_forever, daemon=True)
            worker.start()
            cleanup.callback(worker.join)
            cleanup.callback(server.shutdown)
            url = f'http://127.0.0.1:{server.server_port}/'
            key = Path(tmp) / 'key'
            key.write_text('fixture-key')
            for pin, error, slow_details in [('fixture-b', None, False), ('fixture-b', None, True),
                                             (None, 'ambiguous credentials', False), ('disabled', 'no matching credential', False)]:
                with self.subTest(pin=pin, slow_details=slow_details):
                    settings = {'endpoint': url, 'managementKeyFile': str(key), 'pin': pin, 'policy': {'timeout': 5}}
                    env = {'CODEX_USAGE_CPA_BINDING': json.dumps(settings), 'PATH': tmp}
                    if slow_details:
                        env['CREDENTIAL_USAGE_READER_TIMEOUT'] = '1'
                    requests.clear()
                    with redirect_stdout(StringIO()) as out, redirect_stderr(StringIO()) as err:
                        started = time.monotonic()
                        status = cli.main(env, lambda: NOW)
                    if slow_details:
                        self.assertLess(time.monotonic() - started, 1, 'reader missed the runner deadline waiting for reset details')
                    self.assertEqual(status, int(error is not None))
                    self.assertEqual(err.getvalue(), f'usage: {error}\n' if error else '')
                    with self.subTest(wire="requests"):
                        self.assertEqual(requests, expected_requests[:1] if error else expected_requests)
                    if error:
                        self.assertEqual(out.getvalue(), '')
                    else:
                        expected = json.loads((HERE / 'expected-envelope.json').read_text())
                        expected['binding']['endpoint'] = url
                        self.assertEqual(json.loads(out.getvalue()), expected)


if __name__ == '__main__':
    unittest.main()
