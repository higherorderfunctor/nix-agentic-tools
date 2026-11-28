"""Run the checkout Reader against offline z.ai replies and an independent envelope golden."""

from datetime import UTC, datetime
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock

from pydantic import HttpUrl

from credential_usage.envelope import Account, Binding
from credential_usage.transport import HttpResponse, Transport

FIXTURES = Path(__file__).resolve().parent
OWNER = FIXTURES.parents[1]
sys.path.insert(0, str(OWNER))
from usage import reader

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


if __name__ == "__main__":
    unittest.main()
