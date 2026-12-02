"""Exercise the Reader's stdio transport against a synthetic Codex executable."""

import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import time
import unittest

from credential_usage.transport import RequestFailure

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from usage.app_server import read_rate_limits


class AppServerTest(unittest.TestCase):
    """Require the handshake, matching result and deadline on the real pipe path."""

    def setUp(self):
        self.bin = Path(self.enterContext(TemporaryDirectory()))
        server = self.bin / "codex"
        server.write_text(f"#!{sys.executable}\n" + '''import json, os, pathlib, sys, time
assert sys.argv[1:] == ["app-server"]
assert json.loads(input()) == {"id":1,"method":"initialize","params":{"clientInfo":{"name":"usage_check","version":"1.0"}}}
print('{"method":"notification"}\\n{"id":1,"result":{}}', flush=True)
assert json.loads(input()) == {"method":"initialized"}
assert json.loads(input()) == {"id":2,"method":"account/rateLimits/read"}
if "STALL" in os.environ:
    if not os.fork():
        pathlib.Path(os.environ['STALL']).write_text(str(os.getpid()))
        time.sleep(5)  # Retain stdout after the server exits.
    sys.exit(0)
print(os.environ['REPLY'], flush=True)
''')
        server.chmod(0o755)
        self.env = {"PATH": str(self.bin)}

    def test_raw_result_and_reply_envelope(self):
        raw = {"rateLimits": {"primary": None}, "extraField": [0, None]}
        for name, reply in [
            ("raw result", {"id": 2, "result": raw}),
            ("other request", {"id": 3, "result": raw}),
            # Keep a result on this error reply so only the error check rejects it.
            ("server error", {"id": 2, "result": raw, "error": {"code": -32603}}),
            ("invalid envelope", {"id": []}),
            ("missing result", {"id": 2}),
        ]:
            with self.subTest(name=name):
                env = self.env | {"REPLY": json.dumps(reply)}
                if name == "raw result":
                    self.assertEqual(read_rate_limits(env, None), raw)
                else:
                    with self.assertRaisesRegex(RequestFailure, "app-server reply unavailable"):
                        read_rate_limits(env, None)

    def test_missing_executable(self):
        with self.assertRaisesRegex(RequestFailure, "app-server reply unavailable"):
            read_rate_limits({"PATH": str(self.bin / "missing")}, None)

    def test_deadline_releases_inherited_stdout(self):
        pid = self.bin / "descendant-pid"
        deadline = time.monotonic() + 1.5
        with self.assertRaisesRegex(RequestFailure, "app-server reply unavailable"):
            read_rate_limits(self.env | {"STALL": str(pid)}, deadline)
        self.assertLess(time.monotonic(), deadline, "descendant held the Reader past its deadline")
        state = subprocess.run(["ps", "-o", "stat=", "-p", pid.read_text()], capture_output=True, text=True)
        self.assertIn(state.returncode, (0, 1), state.stderr)
        self.assertFalse(state.stderr, state.stderr)
        self.assertTrue(not state.stdout.strip() or state.stdout.lstrip().startswith("Z"),
                        f"descendant still running: {state.stdout.strip()}")


if __name__ == "__main__":
    unittest.main()
