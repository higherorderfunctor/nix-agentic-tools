"""Replay synthetic Manager+ replies against the checkout Reader, without reading credentials."""

import json
from pathlib import Path
import sys
import unittest

from pydantic import HttpUrl

from credential_usage.transport import HttpResponse, RequestFailure

HERE = Path(__file__).resolve().parent
OWNER = HERE.parents[1]
sys.path.insert(0, str(OWNER.parent))
from cliproxyapi.usage import accounting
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
        return accounting.read_accounted_spend(self.instance, self.query)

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
        expected = json.loads((HERE / "expected-output.json").read_text())
        self.assertEqual(self.read().model_dump(), expected)
        for deleted, flags, ok in [(0, ["other"], True), (1, [], False), (None, [], False), (0, None, False), (0, ["core_metrics_require_raw_events"], False), (0, ["extended_summary_metrics_require_raw_events"], False)]:
            with self.subTest(deleted=deleted, flags=flags):
                self.input["analytics"]["coverage"] = {"raw_deleted_event_count": deleted, "fidelity_limitations": flags}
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
        with self.assertRaises(accounting.UnpricedModels) as failure:
            self.read()
        self.assertEqual(failure.exception.count, 1)
        analytics["coverage"] = {"raw_deleted_event_count": "private value"}
        with self.assertRaisesRegex(RequestFailure, "^invalid analytics response$"):
            self.read()

    def test_missing_stats_with_calls(self):
        del self.input["analytics"]["model_stats"]
        with self.assertRaisesRegex(RequestFailure, "^invalid analytics response$"):
            self.read()
        self.input["analytics"]["summary"] = {"total_calls": 0, "total_cost": 0}
        self.assertEqual(self.read().cost, 0)


if __name__ == "__main__":
    unittest.main()
