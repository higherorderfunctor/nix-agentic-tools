#!/usr/bin/env python3
"""Check that acpctl.py rejects a partial capture and a failed ACP child."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

DRIVER = Path(__file__).with_name("acpctl.py")

# A wire-format ACP peer. It can drop the final reply without dropping the request,
# or send every reply and then fail; neither failure is covered by request assertions.
PEER = """
import json
import sys

for line in sys.stdin:
    request = json.loads(line)
    method = request['method']
    if method == 'session/prompt' and sys.argv[1] == 'drop':
        continue
    result = {
        'initialize': {'protocolVersion': 1, 'agentCapabilities': {}, 'authMethods': []},
        'session/new': {'sessionId': 'test-session'},
        'session/prompt': {'stopReason': 'end_turn'},
    }[method]
    print(json.dumps({'jsonrpc': '2.0', 'id': request['id'], 'result': result}), flush=True)
sys.exit(int(sys.argv[2]))
"""


class DriverStatus(unittest.TestCase):
    def test_capture_and_exit_status(self):
        """Exercise the real driver with identical requests and independent reply/exit failures."""
        for reply, child_status, expected in (("send", 0, 0), ("drop", 0, 1), ("send", 42, 42)):
            with (
                self.subTest(reply=reply, child_status=child_status),
                tempfile.TemporaryDirectory(dir=os.environ.get("PROBE_OUT")) as work,
            ):
                home = Path(work)
                script = home / "script.json"
                script.write_text(json.dumps({"steps": [{"op": "prompt", "text": "example", "timeout": 1}]}))
                capture = home / "acp.log"
                result = subprocess.run(
                    [sys.executable, str(DRIVER), str(script), sys.executable, "-c", PEER, reply, str(child_status)],
                    cwd=home,
                    env={"HOME": work, "ACP_LOG": str(capture), "ACP_STDERR": str(home / "acp.err")},
                    capture_output=True,
                    text=True,
                    timeout=15,
                )
                requests = [
                    json.loads(line.split(" >> ", 1)[1])["method"]
                    for line in capture.read_text().splitlines()
                    if " >> " in line
                ]
                self.assertEqual(requests, ["initialize", "session/new", "session/prompt"])
                self.assertIn('"timeout": 3' if reply == "drop" else '"stopReason": "end_turn"', result.stdout)
                self.assertEqual(result.returncode, expected, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
