import contextlib,json,os,pathlib,re,signal,socket,subprocess,time,traceback,urllib.request
ROOT=pathlib.Path.cwd()
EVIDENCE=pathlib.Path('~/.no-mistakes/evidence/01M8XFB70MXTFQTB6CZC5VFB21')
WORK=ROOT/'.validation/rate-followup'
WORK.mkdir(exist_ok=True)
(WORK/'tmp').mkdir(exist_ok=True)
VB=str(ROOT/'.validation/board-runtime/node_modules/.bin/vb')
BOARD=str(ROOT/'bin/fm-board.sh'); PB=str(ROOT/'bin/fm-procevent-board.sh'); PE=str(ROOT/'bin/fm-procevent.sh')
ENV=os.environ.copy()
for k in ['FM_ROOT_OVERRIDE','FM_STATE_OVERRIDE','FM_DATA_OVERRIDE','FM_CONFIG_OVERRIDE','FM_PROJECTS_OVERRIDE','BOARD_URL','BOARD_TOKEN','BOARD_PROFILE','BOARD_AVATAR','FM_GATE_REFUSE_BYPASS','FM_TASK_ID','TASKS_AXI_FILE','TASKS_AXI_BACKEND','ORCA_TERMINAL_HANDLE','REX_SESSION','REX_BLOCK']:
 ENV.pop(k,None)
ENV.update(XDG_CONFIG_HOME=str(WORK/'live-xdg'),XDG_STATE_HOME=str(WORK/'live-state'),FM_BOARD_CLI=VB,TMPDIR=str(WORK/'tmp'),FM_PROCEVENT_CLAIM_ROOT=str(WORK/'live-claims'),FM_PROCEVENT_LAUNCH_FLOOR_SECONDS='1')
log=(EVIDENCE/'rate-transcript.log').open('w',buffering=1)
results=[]; servers=[];children=[];homes=[]
def note(s):print(s,flush=True);log.write(s+'\n')
def run(args,text=None,envadd=None,expected=0,timeout=60):
 env=ENV.copy();env.update(envadd or {})
 r=subprocess.run([str(x) for x in args],input=text,text=True,capture_output=True,env=env,timeout=timeout)
 note('$ '+ ' '.join(str(x).replace(str(ROOT)+'/','') for x in args))
 if text is not None:note('stdin: '+repr(text))
 note('exit: '+str(r.returncode)+'\n'+r.stdout+('stderr: '+r.stderr if r.stderr else ''))
 if expected is not None:assert r.returncode==expected,(args,r.returncode,r.stderr)
 return r
@contextlib.contextmanager
def scenario(name):
 note('\nSCENARIO: '+name)
 row={'name':name,'live':True,'evidence':'rate-transcript.log','reason':'Executed Firstmate adapters and the real Board CLI against @vercel/board 0.57.1 on localhost with disposable SQLite data.'}
 try:yield;row['result']='pass';note('RESULT: PASS')
 except Exception as e:row['result']='fail';row['reason']+=' '+repr(e);note('RESULT: FAIL '+traceback.format_exc())
 results.append(row)
 (EVIDENCE/'rate-scenarios.json').write_text(json.dumps(results,indent=2)+'\n')
def config(home,url,profile='firstmate'):
 p=home/'config/board';p.write_text('url='+url+'\n'+('profile='+profile+'\n' if profile else ''));p.chmod(0o600)
def home(name):
 h=WORK/('live-home-'+name);run([ROOT/'bin/fm-lab-home.sh','create',h]);homes.append(h);ENV['FM_HOME']=str(h);config(h,URL);return h
def board(*args,**kw):return run([BOARD,*args],**kw)
def pb(*args,**kw):return run([PB,*args],**kw)
def pe(*args,**kw):return run([PE,*args],**kw)
def vb(*args,**kw):return run([VB,*args,'--url',URL],**kw)
def post(chan,text,profile='firstmate',**kw):
 r=board('post',chan,'--as',profile,'--file','-',text=text,**kw)
 return re.search(r'^id: (\d+)$',r.stdout,re.M).group(1)
def readchan(chan):return json.loads(board('read',chan,'--json').stdout)
def fields(s):return dict(x.split(': ',1) for x in s.splitlines() if ': ' in x)
def result(h,name,n):return h/f'state/procevent-inbox/board-{name}.{n}.result'
def start(name):return pe('start','board-'+name,timeout=90)
def captured(h,name,n):
 p=result(h,name,n);assert p.exists(),p
 content=p.read_text();note('PERSISTED '+str(p.relative_to(ROOT))+'\n'+content)
 (EVIDENCE/(name+'-'+str(n)+'.result')).write_text(content)
 return fields(content)
def registered(h,name,extra=None):
 lines=(h/f'state/procevent/board-{name}.source').read_text().splitlines();argv=lines[lines.index('argv:')+1:]
 return run(argv,envadd=extra,timeout=45)
def background_start(name):
 p=subprocess.Popen([PE,'start','board-'+name],env=ENV.copy(),stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,start_new_session=True);children.append(p);return p
def finish(p):
 out,err=p.communicate(timeout=90);note('background start exit: '+str(p.returncode)+'\n'+out+err);assert p.returncode==0

def boot():
 s=socket.socket();s.bind(('127.0.0.1',0));port=s.getsockname()[1];s.close()
 f=(EVIDENCE/'rate-server.log').open('w')
 p=subprocess.Popen([VB,'serve','--port',str(port),'--dir',str(WORK/'live-db'),'--no-inspect','--no-open'],env=ENV,stdout=f,stderr=subprocess.STDOUT,start_new_session=True);servers.append(p)
 url=f'http://127.0.0.1:{port}/api/board'
 for _ in range(150):
  if p.poll() is not None:raise RuntimeError('Board server exited '+str(p.returncode))
  try:
   with urllib.request.urlopen(url,timeout=1) as r:metadata=json.load(r)
   note('Real Board API '+json.dumps(metadata));return url
  except Exception:time.sleep(.2)
 raise RuntimeError('Board server did not start')

try:
 URL=boot()

 import http.server,threading,hashlib,urllib.error
 mode={'rate':False,'requests':0}
 class FaultProxy(http.server.BaseHTTPRequestHandler):
  def do_GET(self):
   mode['requests']+=1
   note('Synthetic proxy GET '+self.path+' mode='+('429' if mode['rate'] else 'forward'))
   if mode['rate']:
    data=json.dumps({'error':{'code':'rate_limited','message':'Too Many Requests: rate limit exceeded','status':429,'retryAfter':1}}).encode();self.send_response(429);self.send_header('Retry-After','1');self.send_header('Content-Type','application/json');self.send_header('Content-Length',str(len(data)));self.end_headers();self.wfile.write(data);return
   req=urllib.request.Request(URL+self.path.removeprefix('/api/board'),headers={k:v for k,v in self.headers.items() if k.lower() not in ['host','connection']})
   try:r=urllib.request.urlopen(req,timeout=10)
   except urllib.error.HTTPError as e:r=e
   with r:
    data=r.read();self.send_response(r.status);self.send_header('Content-Type',r.headers.get('Content-Type','application/json'));self.send_header('Content-Length',str(len(data)));self.end_headers();self.wfile.write(data)
  def log_message(self,*args):pass
 proxy=http.server.ThreadingHTTPServer(('127.0.0.1',0),FaultProxy);worker=threading.Thread(target=proxy.serve_forever);worker.start()
 try:
  with scenario('Real Board CLI receives injected localhost HTTP 429 and retires its watch with one durable rate-limit diagnostic'):
   h=home('rate');proxyurl=f'http://127.0.0.1:{proxy.server_port}/api/board';config(h,proxyurl)
   key=hashlib.sha256(URL.encode()).hexdigest()[:32];token=json.loads((WORK/f'live-xdg/board/local/{key}.json').read_text())['token'];ENV['BOARD_TOKEN']=token
   pb('arm','rate','--channel','rate/demo','--after','0','--timeout','1');mode['rate']=True;start('rate')
   f=captured(h,'rate',1);assert f['status']=='rate-limited',f;pb('terminal',result(h,'rate',1));assert not (h/'state/procevent/board-rate.source').exists();pe('list')
 finally:
  ENV.pop('BOARD_TOKEN',None);proxy.shutdown();proxy.server_close();worker.join(timeout=10);assert not worker.is_alive();note('Fault proxy stopped')

finally:
 for p in children+servers:
  if p.poll() is None:
   os.killpg(p.pid,signal.SIGTERM)
   try:p.wait(timeout=15)
   except subprocess.TimeoutExpired:os.killpg(p.pid,signal.SIGKILL);p.wait()
  note('OWNED CHILD EXIT '+str(p.pid)+' '+str(p.returncode))
 # Retire only registrations created by this driver, using their own public adapter interface.
 for h in homes:
  for p in (h/'state/procevent').glob('board-*.source'):
   ENV['FM_HOME']=str(h);run([PB,'retire',p.stem.removeprefix('board-')],expected=None)
 note('FINAL SCENARIOS '+json.dumps(results))
 log.close()
