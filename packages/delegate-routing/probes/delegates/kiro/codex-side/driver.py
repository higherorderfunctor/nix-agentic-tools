"""Run offline.py's JSON script (argv[1]) against its ACP child (argv[2:]).

Record wire frames in ACP_LOG and child stderr in ACP_STDERR. Steps call a
method with params ($SID and $WF expand to session and workflow IDs), or use
async/wait, notify, event or sleep. Calls and waits print their replies and
accept a timeout in seconds. Return the child status (128 + signal if killed
by a signal), or 1 for a stuck child or an otherwise successful exchange with
missing or late replies.
"""
import json,os,queue,subprocess,sys,threading,time
cfg=json.load(open(sys.argv[1])); p=subprocess.Popen(sys.argv[2:],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=open(os.environ['ACP_STDERR'],'w'),text=True,bufsize=1)
log=open(os.environ['ACP_LOG'],'w'); q=queue.Queue(); msgs=[]; nid=0; wf=None
lock=threading.Lock()
def send(m):
 with lock:
  log.write('>> '+json.dumps(m)+'\n');log.flush()
  try:p.stdin.write(json.dumps(m)+'\n');p.stdin.flush()
  except BrokenPipeError:pass  # Report the child status instead of a pipe traceback.
def read():
 for line in p.stdout:
  log.write('<< '+line);log.flush()
  try:q.put(json.loads(line))
  except ValueError:pass
reader=threading.Thread(target=read,daemon=True)
reader.start()
replies={}
timed_out=set()
def drain(timeout=.05):
 try:m=q.get(timeout=timeout)
 except queue.Empty:return None
 msgs.append(m)
 if m.get('id') is not None and ('result' in m or 'error' in m):replies[m['id']]=m
 if not p.stdin.closed and m.get('id') is not None and m.get('method'):
  if 'permission' in m['method']:
   opts=m.get('params',{}).get('options',[]); desired=cfg.get('permission','reject')
   pick=next((o['optionId'] for o in opts if str(o.get('kind','')).startswith(desired)),None)
   result={'outcome':{'outcome':'selected','optionId':pick}} if pick else {'outcome':{'outcome':'cancelled'}}
  else: result={}
  send({'jsonrpc':'2.0','id':m['id'],'result':result})
 return m
def start(method,params):
 global nid
 nid+=1;send({'jsonrpc':'2.0','id':nid,'method':method,'params':params});return nid
DEFAULT_REPLY_TIMEOUT=15
def wait(i,timeout):
 end=time.monotonic()+timeout
 while i not in replies and time.monotonic()<end and (reader.is_alive() or not q.empty()):
  drain()
 if i in replies:return replies[i]
 timed_out.add(i)
 return {'timeout':i}
def call(method,params,timeout=DEFAULT_REPLY_TIMEOUT):
 r=wait(start(method,params),timeout);print(method,json.dumps(r)[:1500],flush=True);return r
call('initialize',{'protocolVersion':1,'clientInfo':{'name':cfg.get('client','probe'),'version':'0'},'clientCapabilities':{'fs':{'readTextFile':False,'writeTextFile':False},'terminal':False,'_meta':{'kiro':{'settings':cfg.get('initSettings',{}),'hooks':{'enabled':True,'v2':True}}}}})
r=call('session/new',{'cwd':os.getcwd(),'mcpServers':[],**cfg.get('new',{})});sid=r.get('result',{}).get('sessionId')
for step in cfg.get('steps',[]):
 params=json.loads(json.dumps(step.get('params',{})).replace('$SID',sid or '').replace('$WF',wf or ''))
 if step.get('event'):
  end=time.monotonic()+step.get('seconds',10)
  while time.monotonic()<end and not any(step['event'] in json.dumps(m) for m in msgs):drain()
  print('event',step['event'],any(step['event'] in json.dumps(m) for m in msgs),flush=True)
 elif step.get('sleep'):
  end=time.monotonic()+step['sleep']
  while time.monotonic()<end:drain()
 elif step.get('async'):globals()[step['async']]=start(step['method'],params)
 elif step.get('wait'):print('wait',step['wait'],json.dumps(wait(globals()[step['wait']],step.get('timeout',DEFAULT_REPLY_TIMEOUT))),flush=True)
 elif step.get('notify'):send({'jsonrpc':'2.0','method':step['method'],'params':params})
 else:
  result=call(step['method'],params,step.get('timeout',DEFAULT_REPLY_TIMEOUT))
  wf=result.get('result',{}).get('workflowId',wf)
try:p.stdin.close()
except BrokenPipeError:pass
try:status=p.wait(timeout=10)
except subprocess.TimeoutExpired:
 p.kill();p.wait();sys.exit('ACP child did not exit after stdin closed')
# Unawaited requests can still have replies buffered at EOF.
reader.join(timeout=1)
while not q.empty():drain(0)
missing=timed_out | (set(range(1,nid+1))-replies.keys())
if missing:print(f'ACP replies missing or late: {sorted(missing)}',file=sys.stderr)
sys.exit((128-status if status<0 else status) or int(bool(missing)))
