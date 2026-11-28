"""Exercise the checkout's project selector without contacting a manager or vendor."""

import json
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock

from cliproxyapi.usage.transport import CpaInstance
from credential_usage.transport import HttpRequest, HttpResponse, RequestFailure
from pydantic import HttpUrl

SOURCE = Path(__file__).resolve().parents[2] / "usage"
sys.path.insert(0, str(SOURCE))
import reader


class Projection(unittest.TestCase):
    def test_pinned_attribution_without_requests(self) -> None:
        """A pin bypasses management discovery."""
        self.assertEqual(Path(reader.__file__).resolve(), SOURCE / "reader.py")
        management = Mock()
        instance = CpaInstance(HttpUrl("http://manager.invalid"), management)
        self.assertEqual(reader.project_index(instance, "  fake-index  "), "fake-index")
        management.request.assert_not_called()

    def test_discovery_matches_the_project_base(self) -> None:
        """A nested provider base must neither hide nor stand in for the project key."""
        def group(path: str, index: str) -> dict:
            return {"base-url": f"https://api.openai.com/{path}",
                    "keys": [{"api-key": f"fake-key-{index}", "auth_index": index}]}

        project = group("v1", "project")
        unrelated = group("v1/other", "unrelated")
        for groups, expected in (([unrelated, project], "project"), ([unrelated], None)):
            with self.subTest(expected=expected):
                def endpoint(request: HttpRequest) -> HttpResponse:
                    self.assertEqual(request.method, "GET")
                    self.assertEqual(request.url.host, "manager.invalid")
                    if request.url.path == "/v8/management/config/api-keys/openai-compatibility":
                        return HttpResponse(status_code=200, body=json.dumps(groups))
                    raise RequestFailure("HTTP 404", 404)

                management = Mock()
                management.request.side_effect = endpoint
                instance = CpaInstance(HttpUrl("http://manager.invalid"), management)
                if expected is None:
                    with self.assertRaisesRegex(RequestFailure, "no matching credential"):
                        reader.project_index(instance, None)
                else:
                    self.assertEqual(reader.project_index(instance, None), expected)


if __name__ == "__main__":
    unittest.main()
