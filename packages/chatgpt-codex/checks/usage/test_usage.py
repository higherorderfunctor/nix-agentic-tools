"""Compare both vendor projections and isolate partial inventory from allowance."""

from datetime import UTC, datetime
import json
from pathlib import Path
import sys
import unittest

from credential_usage.transport import HttpResponse, RequestFailure
from pydantic import TypeAdapter

HERE = Path(__file__).resolve().parent
SOURCE = HERE.parents[1] / "usage"
sys.path.insert(0, str(SOURCE))
import reader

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
        app = reader.project_app(json.dumps(self.inputs['app']))
        for path, measurement in [('app', app), ('wham', self.wham())]:
            with self.subTest(path=path):
                self.assertEqual(TypeAdapter(reader.Measurement).dump_python(measurement, mode='json'), expected[path])

    def test_optional_wallet_preserves_windows(self):
        for path, limits, flag, project in [
            ('app', self.inputs['app']['rateLimits'], 'hasCredits', lambda: reader.project_app(json.dumps(self.inputs['app']))),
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


if __name__ == '__main__':
    unittest.main()
