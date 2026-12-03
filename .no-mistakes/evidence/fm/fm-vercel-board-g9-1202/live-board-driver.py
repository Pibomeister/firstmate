import contextlib,json,os,pathlib,re,signal,socket,subprocess,time,traceback,urllib.request
ROOT=pathlib.Path.cwd()
EVIDENCE=pathlib.Path('~/.no-mistakes/evidence/01M8XFB70MXTFQTB6CZC5VFB21')
WORK=ROOT/'.validation'
VB=str(WORK/'board-runtime/node_modules/.bin/vb')
BOARD=str(ROOT/'bin/fm-board.sh'); PB=str(ROOT/'bin/fm-procevent-board.sh'); PE=str(ROOT/'bin/fm-procevent.sh')
ENV=os.environ.copy()
for k in ['FM_ROOT_OVERRIDE','FM_STATE_OVERRIDE','FM_DATA_OVERRIDE','FM_CONFIG_OVERRIDE','FM_PROJECTS_OVERRIDE','BOARD_URL','BOARD_TOKEN','BOARD_PROFILE','BOARD_AVATAR','FM_GATE_REFUSE_BYPASS','FM_TASK_ID','TASKS_AXI_FILE','TASKS_AXI_BACKEND','ORCA_TERMINAL_HANDLE','REX_SESSION','REX_BLOCK']:
 ENV.pop(k,None)
ENV.update(XDG_CONFIG_HOME=str(WORK/'live-xdg'),XDG_STATE_HOME=str(WORK/'live-state'),FM_BOARD_CLI=VB,TMPDIR=str(WORK/'tmp'),FM_PROCEVENT_CLAIM_ROOT=str(WORK/'live-claims'),FM_PROCEVENT_LAUNCH_FLOOR_SECONDS='1')
log=(EVIDENCE/'live-board-transcript.log').open('w',buffering=1)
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
 row={'name':name,'live':True,'evidence':'live-board-transcript.log','reason':'Executed Firstmate adapters and the real Board CLI against @vercel/board 0.57.1 on localhost with disposable SQLite data.'}
 try:yield;row['result']='pass';note('RESULT: PASS')
 except Exception as e:row['result']='fail';row['reason']+=' '+repr(e);note('RESULT: FAIL '+traceback.format_exc())
 results.append(row)
 (EVIDENCE/'live-scenarios.json').write_text(json.dumps(results,indent=2)+'\n')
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
 f=(EVIDENCE/'local-board-server.log').open('w')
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
 with scenario('Local Board setup and literal channel prefixes through vb and installed vercel'):
  h=home('direct');board('preflight')
  for ch in ['2026/releases','list/updates','create/updates','fleet/watch','other/channel']:
   post(ch,'synthetic seed '+ch)
  for cli in [VB,'vercel']:
   for prefix,expected in [('2026','2026/releases'),('list','list/updates'),('create','create/updates')]:
    r=board('channels',prefix,'--json',envadd={'FM_BOARD_CLI':cli});paths=[x['path'] for x in json.loads(r.stdout)['channels']];assert paths==[expected],paths
    r=board('channels',prefix,envadd={'FM_BOARD_CLI':cli});assert expected in r.stdout
  note('All prefixes returned only their matching channels in both CLI styles.')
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
   board('post',channel,'--as-user','--file','-',text='explicit user root',envadd={'BOARD_PROFILE':'inherited'});assert readchan(channel)['threads'][0]['message']['by'].get('profile') is None
  assert not (WORK/'must-not-exist').exists()
 with scenario('Local channel watch checkpoints idle time, captures gap arrival and edited old message once, and emits acknowledgable wakes'):
  h=home('channel');old=post('lifecycle/channel','old message')
  pb('arm','channel','--channel','lifecycle/channel','--as','firstmate','--timeout','1');start('channel');f=captured(h,'channel',1);assert f['status']=='timeout';pb('silent',result(h,'channel',1));assert (h/'state/procevent/board-channel.source').exists()
  post('lifecycle/channel','arrived between timeout and restart');start('channel');f=captured(h,'channel',2);assert f['status']=='message' and f['excerpt']=='arrived between timeout and restart'
  pb('summary',result(h,'channel',2));pb('read',result(h,'channel',2));pe('handled','board-channel','2');pe('handled','board-channel','2')
  vb('edit',old,'edited old message','--as','firstmate','--json');start('channel');f=captured(h,'channel',3);assert f['id']==old and int(f['cursor'])>int(old) and f['event']=='message.edited' and f['author']=='firstmate'
  pe('handled','board-channel','3');start('channel');assert captured(h,'channel',4)['status']=='timeout'
  wakefiles=[p for p in (h/'state').glob('*') if p.is_file() and ('wake' in p.name)]
  for p in wakefiles:
   note('WAKE STATE '+p.name+'\n'+p.read_text());(EVIDENCE/('channel-'+p.name)).write_text(p.read_text())
  assert wakefiles,'missing durable wake publication'
  pb('retire','channel');pb('retire','channel')
 with scenario('Local thread watch checkpoints before polling and captures a reply posted before its first listener'):
  h=home('thread');mid=post('lifecycle/thread','root')
  pb('arm','thread','--thread',mid,'--as','firstmate','--timeout','1');board('reply',mid,'--as','firstmate','--file','-',text='reply after checkpoint, before poll')
  start('thread');f=captured(h,'thread',1);assert f['status']=='reply' and f['thread']==mid and f['excerpt']=='reply after checkpoint, before poll'
  pb('summary',result(h,'thread',1));pe('handled','board-thread','1');start('thread');assert captured(h,'thread',2)['status']=='timeout';pb('retire','thread')
 with scenario('Local mention watches preserve person and person/agent handles and explicit profile filters'):
  h=home('mentions');seed=post('lifecycle/mentions','register synthetic profile');m=readchan('lifecycle/mentions')['threads'][0]['message'];agent=m['author']['handle'];person=agent.split('/')[0]
  for i,handle in enumerate(['@'+person,'@'+agent]):
   name='mentions'+str(i);pb('arm',name,'--channel','lifecycle/mentions','--mentions',handle,'--as','firstmate','--timeout','1')
   post('lifecycle/mentions','does not mention anyone');start(name);assert captured(h,name,1)['status']=='timeout'
   mid=post('lifecycle/mentions','hello '+handle,'sender');start(name);f=captured(h,name,2);assert f['status']=='message' and f['id']==mid and f['author']=='sender';pb('retire',name)
 with scenario('Local watch history stays isolated across target/filter/profile/endpoint changes and retired-name reuse'):
  h=home('scope');aid=post('scope/a','A high cursor');pb('arm','reuse','--channel','scope/a','--after','0','--timeout','1');start('reuse');a=captured(h,'reuse',1);assert a['status']=='message';pb('retire','reuse')
  bid=post('scope/b','B event retained on name reuse');pb('arm','reuse','--channel','scope/b','--after','0','--timeout','1');start('reuse');b=captured(h,'reuse',2);assert b['id']==bid and b['channel']=='scope/b'
  r=registered(h,'reuse',{'BOARD_URL':URL+'/changed'});assert fields(r.stdout)['status']=='error';pb('retire','reuse')
  # Independent scope axes reuse one durable source history. An earlier message must still be available from cursor 0 in every new scope.
  m=readchan('scope/a')['threads'][0]['message'];handle='@'+m['author']['handle'];mid=post('scope/a','for '+handle)
  scopefile=h/'state/procevent-inbox/board-axis.1.result';scopefile.parent.mkdir(exist_ok=True)
  scopefile.write_text(pb('poll','--source-id','board-axis','--channel','scope/a','--after','0','--timeout','1').stdout)
  for args in [ ['--thread',aid],['--channel','scope/a','--mentions',handle],['--channel','scope/a','--as','another'] ]:
   f=fields(pb('poll','--source-id','board-axis',*args,'--after','0','--timeout','1').stdout)
   # A thread target starts after its root, so give it a reply before checking this axis below.
   if args[0]!='--thread':assert f['status']=='message',f
  board('reply',aid,'--as','firstmate','--file','-',text='thread scope reply');f=fields(pb('poll','--source-id','board-axis','--thread',aid,'--after','0','--timeout','1').stdout);assert f['status']=='reply'
 with scenario('Local invalid/private config and unavailable Board stop watches with one durable terminal diagnostic'):
  h=home('errors')
  for kind in ['missing','permissions','effective-profile']:
   config(h,URL,profile='');pb('arm',kind,'--channel','fleet/watch','--after','0','--timeout','1')
   if kind=='missing':(h/'config/board').unlink()
   elif kind=='permissions':(h/'config/board').chmod(0o644)
   else:ENV['BOARD_PROFILE']='invalid profile'
   start(kind);f=captured(h,kind,1);assert f['status']=='error';pb('terminal',result(h,kind,1));assert not (h/f'state/procevent/board-{kind}.source').exists();ENV.pop('BOARD_PROFILE',None)
  config(h,URL);pb('arm','offline','--channel','fleet/watch','--after','0','--timeout','1')
  os.killpg(servers[0].pid,signal.SIGTERM);servers[0].wait(timeout=20);note('Real Board server stopped with exit '+str(servers[0].returncode))
  start('offline');f=captured(h,'offline',1);assert f['status']=='error';assert not (h/'state/procevent/board-offline.source').exists();pe('list')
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
