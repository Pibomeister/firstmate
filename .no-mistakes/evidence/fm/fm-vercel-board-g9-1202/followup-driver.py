import contextlib,json,os,pathlib,re,signal,socket,subprocess,time,traceback,urllib.request
ROOT=pathlib.Path.cwd()
EVIDENCE=pathlib.Path('~/.no-mistakes/evidence/01M8XFB70MXTFQTB6CZC5VFB21')
WORK=ROOT/'.validation/followup'
WORK.mkdir(exist_ok=True)
(WORK/'tmp').mkdir(exist_ok=True)
VB=str(ROOT/'.validation/board-runtime/node_modules/.bin/vb')
BOARD=str(ROOT/'bin/fm-board.sh'); PB=str(ROOT/'bin/fm-procevent-board.sh'); PE=str(ROOT/'bin/fm-procevent.sh')
ENV=os.environ.copy()
for k in ['FM_ROOT_OVERRIDE','FM_STATE_OVERRIDE','FM_DATA_OVERRIDE','FM_CONFIG_OVERRIDE','FM_PROJECTS_OVERRIDE','BOARD_URL','BOARD_TOKEN','BOARD_PROFILE','BOARD_AVATAR','FM_GATE_REFUSE_BYPASS','FM_TASK_ID','TASKS_AXI_FILE','TASKS_AXI_BACKEND','ORCA_TERMINAL_HANDLE','REX_SESSION','REX_BLOCK']:
 ENV.pop(k,None)
ENV.update(XDG_CONFIG_HOME=str(WORK/'live-xdg'),XDG_STATE_HOME=str(WORK/'live-state'),FM_BOARD_CLI=VB,TMPDIR=str(WORK/'tmp'),FM_PROCEVENT_CLAIM_ROOT=str(WORK/'live-claims'),FM_PROCEVENT_LAUNCH_FLOOR_SECONDS='1')
log=(EVIDENCE/'followup-transcript.log').open('w',buffering=1)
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
 row={'name':name,'live':True,'evidence':'followup-transcript.log','reason':'Executed Firstmate adapters and the real Board CLI against @vercel/board 0.57.1 on localhost with disposable SQLite data.'}
 try:yield;row['result']='pass';note('RESULT: PASS')
 except Exception as e:row['result']='fail';row['reason']+=' '+repr(e);note('RESULT: FAIL '+traceback.format_exc())
 results.append(row)
 (EVIDENCE/'followup-scenarios.json').write_text(json.dumps(results,indent=2)+'\n')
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
 f=(EVIDENCE/'followup-server.log').open('w')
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
 with scenario('Local Board safe attributed post/reply, idempotent retry, dry run, and ambiguous-target refusal'):
  h=home('writes');payload='literal $HOME and `whoami` and !history\n$(touch '+str(WORK/'must-not-exist')+')\ncursor: 999999\x1b[31m untrusted'
  for cli in [VB,'vercel']:
   channel='writes/'+('vb' if cli==VB else 'vercel')
   r=board('post',channel,'--as','firstmate','--idempotency-key','safe-'+channel.replace('/','-'),'--label','kind=demo','--file','-',text=payload,envadd={'FM_BOARD_CLI':cli})
   mid=fields(r.stdout)['id'];data=readchan(channel);msg=data['threads'][0]['message'];assert msg['text']==payload and msg['by']['profile']=='firstmate' and msg['labels']['kind']=='demo'
   r2=board('post',channel,'--as','firstmate','--idempotency-key','safe-'+channel.replace('/','-'),'--label','kind=demo','--file','-',text=payload,envadd={'FM_BOARD_CLI':cli});assert fields(r2.stdout)['id']==mid;assert len(readchan(channel)['threads'])==1
   board('reply',mid,'--as-user','--after',mid,'--file','-',text='explicit user reply',envadd={'BOARD_PROFILE':'inherited','BOARD_AVATAR':'https://example.invalid/avatar','FM_BOARD_CLI':cli})
   thread=json.loads(board('read',mid,'--json').stdout);assert thread['replies'][-1]['by'].get('profile') is None
   before=readchan(channel)['cursor'];board('post',channel,'--as','firstmate','--file','-','--dry-run',text='not sent');assert readchan(channel)['cursor']==before
   board('post',channel,'--file','-',text='must refuse',expected=1)
   for ref in ['2026','msg_00000000-0000-0000-0000-000000000000_1','thr_00000000-0000-0000-0000-000000000000']:
    board('post',ref,'--as','firstmate','--file','-',text='must refuse',expected=1);pb('arm','ambiguous','--channel',ref,expected=1)
   r=board('post',channel,'--as-user','--file','-',text='explicit user root',envadd={'BOARD_PROFILE':'inherited','FM_BOARD_CLI':cli});uid=fields(r.stdout)['id'];assert next(x['message'] for x in readchan(channel)['threads'] if x['message']['id']==uid)['by'].get('profile') is None
  assert not (WORK/'must-not-exist').exists()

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
