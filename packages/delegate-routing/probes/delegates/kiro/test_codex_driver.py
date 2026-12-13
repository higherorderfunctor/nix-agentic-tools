"""Run the codex-side ACP driver against wire peers to check its process status."""

import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
FIXTURE = runpy.run_path(str(HERE / 'test_acpctl.py'))
# Unlike the shared peer, this one exits on the prompt rather than waiting for EOF.
EXIT_ON_PROMPT = '''
import json, sys
for line in sys.stdin:
    request = json.loads(line)
    if request['method'] == 'session/prompt':
        sys.exit(42)
    result = {'initialize': {'protocolVersion': 1, 'agentCapabilities': {}, 'authMethods': []},
              'session/new': {'sessionId': 'test-session'}}[request['method']]
    print(json.dumps({'jsonrpc': '2.0', 'id': request['id'], 'result': result}), flush=True)
'''


class CodexDriverStatus(unittest.TestCase):
    """Check status and diagnostics independently of the captured outbound requests."""

    def test_prompt_reply_and_child_exit(self):
        """Feed sync and unawaited requests through the same driver used by offline.py."""
        missing = FIXTURE['MISSING_PROMPT_REPLY']
        for mode, asynchronous, status, diagnostic in (
            ('send', True, 0, ''),
            ('drop', True, 1, missing),
            ('drop', False, 1, missing),
            ('exit', False, 42, missing),
            ('stall', True, 1, 'ACP child did not exit after stdin closed'),
        ):
            with self.subTest(mode=mode, asynchronous=asynchronous), tempfile.TemporaryDirectory(dir=os.environ.get('PROBE_OUT')) as work:
                home = Path(work)
                prompt = {'method': 'session/prompt', 'params': {'sessionId': '$SID', 'prompt': [{'type': 'text', 'text': 'example'}]}}
                if asynchronous:
                    prompt['async'] = 'pending'
                script = home / 'script.json'
                script.write_text(json.dumps({'steps': [prompt]}))
                capture = home / 'acp.log'
                result = subprocess.run(
                    [sys.executable, str(HERE / 'codex-side/driver.py'), str(script), sys.executable, '-c',
                     EXIT_ON_PROMPT if mode == 'exit' else FIXTURE['PEER'], mode, '0'],
                    cwd=home, env={'HOME': work, 'ACP_LOG': str(capture), 'ACP_STDERR': str(home / 'acp.err')},
                    capture_output=True, text=True, timeout=22,
                )
                methods = [json.loads(line[3:])['method'] for line in capture.read_text().splitlines() if line.startswith('>> ')]
                self.assertEqual(methods, ['initialize', 'session/new', 'session/prompt'])
                self.assertEqual((result.returncode, result.stderr.strip()), (status, diagnostic))


if __name__ == '__main__':
    unittest.main()
