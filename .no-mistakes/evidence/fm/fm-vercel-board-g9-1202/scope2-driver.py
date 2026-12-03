import contextlib,json,os,pathlib,re,signal,socket,subprocess,time,traceback,urllib.request
ROOT=pathlib.Path.cwd()
EVIDENCE=pathlib.Path('~/.no-mistakes/evidence/01M8XFB70MXTFQTB6CZC5VFB21')
WORK=ROOT/'.validation/scope-followup2'
WORK.mkdir(exist_ok=True)
(WORK/'tmp').mkdir(exist_ok=True)
VB=str(ROOT/'.validation/board-runtime/node_modules/.bin/vb')
BOARD=str(ROOT/'bin/fm-board.sh'); PB=str(ROOT/'bin/fm-procevent-board.sh'); PE=str(ROOT/'bin/fm-procevent.sh')
ENV=os.environ.copy()
for k in ['FM_ROOT_OVERRIDE','FM_STATE_OVERRIDE','FM_DATA_OVERRIDE','FM_CONFIG_OVERRIDE','FM_PROJECTS_OVERRIDE','BOARD_URL','BOARD_TOKEN','BOARD_PROFILE','BOARD_AVATAR','FM_GATE_REFUSE_BYPASS','FM_TASK_ID','TASKS_AXI_FILE','TASKS_AXI_BACKEND','ORCA_TERMINAL_HANDLE','REX_SESSION','REX_BLOCK']:
 ENV.pop(k,None)
ENV.update(XDG_CONFIG_HOME=str(WORK/'live-xdg'),XDG_STATE_HOME=str(WORK/'live-state'),FM_BOARD_CLI=VB,TMPDIR=str(WORK/'tmp'),FM_PROCEVENT_CLAIM_ROOT=str(WORK/'live-claims'),FM_PROCEVENT_LAUNCH_FLOOR_SECONDS='1')
log=(EVIDENCE/'scope2-transcript.log').open('w',buffering=1)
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
 row={'name':name,'live':True,'evidence':'scope2-transcript.log','reason':'Executed Firstmate adapters and the real Board CLI against @vercel/board 0.57.1 on localhost with disposable SQLite data.'}
 try:yield;row['result']='pass';note('RESULT: PASS')
 except Exception as e:row['result']='fail';row['reason']+=' '+repr(e);note('RESULT: FAIL '+traceback.format_exc())
 results.append(row)
 (EVIDENCE/'scope2-scenarios.json').write_text(json.dumps(results,indent=2)+'\n')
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
 f=(EVIDENCE/'scope2-server.log').open('w')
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

 with scenario('Strengthened local watch scope isolation rejects a foreign high-water cursor on every identity axis'):
  h=home('scope-strong');bid=post('isolation/b','older B message');aid=post('isolation/a','older A root')
  board('reply',aid,'--as','firstmate','--file','-',text='older thread reply')
  thread_data=json.loads(board('read',aid,'--json').stdout);rid=thread_data['replies'][0]['id']
  handle='@'+readchan('isolation/a')['threads'][0]['message']['author']['handle']
  mid=post('isolation/a','older mention '+handle)
  before=readchan('isolation/a')['cursor'];last=post('isolation/a','newest unfiltered message')
  saved=pb('poll','--source-id','board-isolate','--channel','isolation/a','--after',before,'--timeout','1').stdout
  inbox=h/'state/procevent-inbox';inbox.mkdir(exist_ok=True);(inbox/'board-isolate.1.result').write_text(saved)
  assert fields(saved)['id']==last
  for axis,args,expected in [
   ('channel',['--channel','isolation/b'],bid),
   ('thread',['--thread',aid],aid),
   ('mentions',['--channel','isolation/a','--mentions',handle],mid),
   ('profile',['--channel','isolation/a','--as','another'],aid)]:
   f=fields(pb('poll','--source-id','board-isolate',*args,'--after','0','--timeout','1').stdout)
   assert f.get('id')==expected,(axis,f,expected)
  pb('arm','isolate','--channel','isolation/b','--after','0','--timeout','1');start('isolate');assert captured(h,'isolate',2)['id']==bid;pb('retire','isolate')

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
