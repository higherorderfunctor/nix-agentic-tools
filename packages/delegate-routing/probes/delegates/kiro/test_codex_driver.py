"""Run the codex-side ACP driver against wire peers to check its process status."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
MISSING_PROMPT_REPLY = 'ACP replies missing or late: [3]'
PROMPT_REPLY = '"stopReason": "end_turn"'
PROMPT_TIMEOUT = '"timeout": 3'
# EOF, rather than a sleep, guarantees the late frames reach the final drain.
PEER = '''
import json, sys, time
behavior, child_status = sys.argv[1:]
for line in sys.stdin:
    request = json.loads(line)
    method = request['method']
    result = {'initialize': {'protocolVersion': 1, 'agentCapabilities': {}, 'authMethods': []},
              'session/new': {'sessionId': 'test-session'},
              'session/prompt': {'stopReason': 'end_turn'}}[method]
    reply = {'jsonrpc': '2.0', 'id': request['id'], 'result': result}
    if method == 'session/prompt':
        if behavior == 'exit-on-prompt': sys.exit(int(child_status))
        if behavior in ('drop', 'reply-at-eof'): continue
    print(json.dumps(reply), flush=True)
if behavior == 'reply-at-eof': print(json.dumps(reply), flush=True)
if behavior == 'request-at-eof':
    print(json.dumps({'jsonrpc': '2.0', 'id': 777, 'method': 'session/request_permission',
                      'params': {'sessionId': 'test-session', 'options': [], 'toolCall': {'toolCallId': 't'}}}), flush=True)
if behavior == 'stall': time.sleep(60)
sys.exit(int(child_status))
'''


class CodexDriverStatus(unittest.TestCase):
    """Check status and diagnostics independently of the captured outbound requests."""

    def test_prompt_reply_and_child_exit(self):
        """Feed sync and unawaited requests through the same driver used by offline.py."""
        for peer_behavior, child_status, asynchronous, driver_exit, diagnostic, prompt_output in (
            ('send', 0, False, 0, '', PROMPT_REPLY),
            ('send', 42, False, 42, '', PROMPT_REPLY),
            ('send', 0, True, 0, '', None),
            ('drop', 0, True, 1, MISSING_PROMPT_REPLY, None),
            ('drop', 0, False, 1, MISSING_PROMPT_REPLY, PROMPT_TIMEOUT),
            ('exit-on-prompt', 42, False, 42, MISSING_PROMPT_REPLY, PROMPT_TIMEOUT),
            ('reply-at-eof', 0, False, 1, MISSING_PROMPT_REPLY, PROMPT_TIMEOUT),
            ('request-at-eof', 0, False, 0, '', PROMPT_REPLY),
            ('stall', 0, True, 1, 'ACP child did not exit after stdin closed', None),
        ):
            with (
                self.subTest(peer_behavior=peer_behavior, child_status=child_status, asynchronous=asynchronous),
                tempfile.TemporaryDirectory(dir=os.environ.get('PROBE_OUT')) as work,
            ):
                home = Path(work)
                prompt = {
                    'method': 'session/prompt',
                    'params': {'sessionId': '$SID', 'prompt': [{'type': 'text', 'text': 'example'}]},
                    'timeout': 0.5,
                }
                if asynchronous:
                    prompt['async'] = 'pending'
                script = home / 'script.json'
                script.write_text(json.dumps({'steps': [prompt]}))
                capture = home / 'acp.log'
                result = subprocess.run(
                    [sys.executable, str(HERE / 'codex-side/driver.py'), str(script), sys.executable, '-c',
                     PEER, peer_behavior, str(child_status)],
                    cwd=home, env={'HOME': work, 'ACP_LOG': str(capture), 'ACP_STDERR': str(home / 'acp.err')},
                    capture_output=True, text=True, timeout=22,
                )
                self.assertEqual((result.returncode, result.stderr.strip()), (driver_exit, diagnostic))
                if prompt_output is not None:
                    self.assertIn(prompt_output, result.stdout)
                frames = capture.read_text().splitlines()
                incoming = [json.loads(line[3:]) for line in frames if line.startswith('<< ')]
                if peer_behavior == 'reply-at-eof':
                    self.assertIn({'jsonrpc': '2.0', 'id': 3, 'result': {'stopReason': 'end_turn'}}, incoming)
                if peer_behavior == 'request-at-eof':
                    self.assertIn('session/request_permission', [frame.get('method') for frame in incoming])
                methods = [json.loads(line[3:])['method'] for line in frames if line.startswith('>> ')]
                self.assertEqual(methods, ['initialize', 'session/new', 'session/prompt'])


if __name__ == '__main__':
    unittest.main()
