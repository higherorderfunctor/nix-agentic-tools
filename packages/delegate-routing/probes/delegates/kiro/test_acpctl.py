#!/usr/bin/env python3
"""Check that acpctl.py rejects incomplete replies and failed or stuck ACP children."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

DRIVER = Path(__file__).with_name("acpctl.py")
MISSING_PROMPT_REPLY = "ACP replies missing or late: [3]"

# A wire-format ACP peer. It can drop the final reply without dropping the request,
# or send every reply and then fail or stall at EOF.
PEER = """
import json
import sys
import time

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
if sys.argv[1] == 'stall':
    time.sleep(12)
sys.exit(int(sys.argv[2]))
"""


class DriverStatus(unittest.TestCase):
    def test_capture_and_exit_status(self):
        """Exercise the real driver with identical requests and independent reply/exit failures."""
        for peer_mode, child_status, async_prompt, driver_exit, diagnostic in (
            ("send", 0, False, 0, ""),
            ("drop", 0, False, 1, MISSING_PROMPT_REPLY),
            ("drop", 0, True, 1, MISSING_PROMPT_REPLY),
            ("send", 42, False, 42, ""),
            ("stall", 0, False, 1, "ACP child did not exit after stdin closed"),
        ):
            with (
                self.subTest(peer_mode=peer_mode, child_status=child_status, async_prompt=async_prompt),
                tempfile.TemporaryDirectory(dir=os.environ.get("PROBE_OUT")) as work,
            ):
                home = Path(work)
                script = home / "script.json"
                prompt = {"op": "prompt", "text": "example", "timeout": 1, "async": async_prompt}
                script.write_text(json.dumps({"steps": [prompt]}))
                capture = home / "acp.log"
                result = subprocess.run(
                    [sys.executable, str(DRIVER), str(script), sys.executable, "-c", PEER, peer_mode, str(child_status)],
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
                if not async_prompt:
                    self.assertIn('"timeout": 3' if peer_mode == "drop" else '"stopReason": "end_turn"', result.stdout)
                self.assertEqual(result.returncode, driver_exit, result.stdout + result.stderr)
                self.assertEqual(result.stderr.strip(), diagnostic)


if __name__ == "__main__":
    unittest.main()
