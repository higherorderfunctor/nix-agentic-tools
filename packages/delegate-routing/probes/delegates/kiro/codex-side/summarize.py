"""Check offline.py runs for codex:R3 (nesting, cancel, consent) and codex:R4 (workflows).

usage: python3 summarize.py <work> <case>...
Reads <work>/runs/<case>/{wire.jsonl,acp.jsonl,exit.json}, writes runs/<case>/summary.json,
asserts that case's expectations and prints `<case>: ok`. Any failed assertion exits non-zero.
"""
import json, pathlib, sys

REJECTED = [{'toolUseId': 'spawn', 'content': [{'text': 'The user rejected this tool call.'}], 'status': 'error'}]


def summarize(run):
    requests = []
    for line in (run / 'wire.jsonl').read_text().splitlines():
        row = json.loads(line)
        if 'GenerateAssistantResponse' not in row['target']: continue
        state = json.loads(row['body'])['conversationState']; message = state['currentMessage']['userInputMessage']
        context = message.get('userInputMessageContext', {})
        requests.append({'conversationId': state['conversationId'], 'modelId': message.get('modelId'), 'content': message.get('content', ''), 'toolResults': context.get('toolResults', [])})
    acp = run / 'acp.jsonl'
    events = [json.loads(l[3:]) for l in acp.read_text().splitlines() if l.startswith('<< ')] if acp.exists() else []
    return {'requests': requests, 'results': [e['result'] for e in events if 'result' in e and e.get('id') is not None],
            'permissions': [e['params']['toolCall'] for e in events if e.get('method') == 'session/request_permission'],
            'exit': json.loads((run / 'exit.json').read_text())['exit']}


def nested(s):
    """Root, worker and grandchild are distinct conversations, and each result returns to its own caller."""
    assert len(s['requests']) == 5, s['requests']
    root, child, grandchild, child_return, root_return = s['requests']
    assert len({r['conversationId'] for r in (root, child, grandchild)}) == 3
    assert child_return['conversationId'] == child['conversationId'] and root_return['conversationId'] == root['conversationId']
    assert grandchild['modelId'] == 'claude-haiku-4.5' and 'GRAND_TASK' in grandchild['content']
    for request, tool_id, result in [(child_return, 'nested', 'GRAND_RESULT'), (root_return, 'worker', 'CHILD_RESULT')]:
        assert request['toolResults'] == [{'toolUseId': tool_id, 'content': [{'text': result}], 'status': 'success'}], request


def denied(s):
    """The host is asked once for the worker; after rejection only the root conversation reaches the model."""
    assert [p['title'] for p in s['permissions']] == ['Sub-agent: worker'], s['permissions']
    assert len(s['requests']) == 2 and len({r['conversationId'] for r in s['requests']}) == 1, s['requests']
    assert 'ROOT_TASK' in s['requests'][0]['content'] and s['requests'][1]['toolResults'] == REJECTED, s['requests']


def paused(s):
    """Pause then resume completes the run on the paused step's session."""
    states = {r['state']['status']: r['state'] for r in s['results'] if 'status' in r.get('state', {})}
    assert states['paused']['root']['children'][0]['sessionId'] == states['completed']['root']['children'][0]['sessionId']


def cancelled(s):
    assert any(r.get('stopReason') == 'cancelled' for r in s['results']), s['results']


def retried(s):
    assert any(r.get('state', {}).get('capturedOutputs', {}).get('one') == 'WORKFLOW_RETRY_DONE' for r in s['results']), s['results']


def ungated(s):
    """A workflow still starts when the session reports workflows disabled: its step prompt reaches the model."""
    assert any(r.get('_meta', {}).get('workflowsEnabled') is False for r in s['results']), s['results']
    assert any('WF_CHILD' in r['content'] for r in s['requests']), s['requests']


CHECKS = {'v3-controls': cancelled, 'v3-deny': denied, 'v3-headless': nested, 'v3-nested': nested,
          'v3-pause': paused, 'v3-workflow': retried, 'v3-workflow-ungated': ungated}
work, names = pathlib.Path(sys.argv[1]), sys.argv[2:] or sys.exit(f'name cases: {" ".join(CHECKS)}')
for name in names:
    summary = summarize(work / 'runs' / name)
    (work / 'runs' / name / 'summary.json').write_text(json.dumps(summary, indent=2))
    assert summary['exit'] == 0, (name, summary['exit'])
    CHECKS[name](summary)
    print(f'{name}: ok')
