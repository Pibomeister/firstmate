import os,sys,subprocess,time,pathlib,json,signal,shutil,threading
ROOT=pathlib.Path.cwd(); BASE=ROOT/'.validation/live'; BASE.mkdir()
EVID=pathlib.Path('~/.no-mistakes/evidence/01M8WZ5YQBXYYE1Z0JNG3B3TYX')
LOG=open(EVID/'live-transcript.log','w',buffering=1)
results=[]; children=[]; handles=[]
env={k:v for k,v in os.environ.items() if not (k.startswith('FM_') or k in ('TMUX','TMUX_PANE','BASH_ENV','TASKS_AXI_FILE','TASKS_AXI_BACKEND'))}
env.update(TMPDIR=str(ROOT/'.validation/tmp'),TMUX='.validation/lab.sock,0,0')
def log(s): print(s,flush=True); LOG.write(s+'\n')
def run(args,e=None,timeout=60):
 p=subprocess.run([str(a) for a in args],env=e or env,cwd=ROOT,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=timeout)
 log('$ '+' '.join(str(a) for a in args)+'\n'+p.stdout+f'[exit {p.returncode}]'); return p

def new(name):
 h=BASE/name; assert run(['bin/fm-lab-home.sh','create',h]).returncode==0
 e=env.copy(); e.update(FM_HOME=str(h),FM_POLL='1',FM_SIGNAL_GRACE='0',FM_CHECK_INTERVAL='999999',FM_HEARTBEAT='999999',FM_ARM_CONFIRM_TIMEOUT='40')
 return h,e

def start(args,e,out):
 f=open(out,'w'); handles.append(f)
 args=[str(ROOT/a) if str(a).startswith('bin/') else str(a) for a in args]
 p=subprocess.Popen(args,env=e,cwd=ROOT,stdout=f,stderr=subprocess.STDOUT,start_new_session=True); children.append(p); threading.Thread(target=p.wait,daemon=True).start(); return p

def read(p):
 try:return p.read_text().strip()
 except FileNotFoundError:return ''

def alive(pid):
 p=subprocess.run(['/bin/ps','-p',str(pid),'-o','stat='],stdout=subprocess.PIPE,text=True)
 return p.returncode==0 and not p.stdout.lstrip().startswith('Z')

def until(f,timeout=45):
 end=time.monotonic()+timeout
 while time.monotonic()<end:
  if f():return
  time.sleep(.1)
 raise AssertionError('timed out')

def lock(h):return h/'state/.watch.lock'
def healthy(h,e):
 p=subprocess.run(['bash','-c','. "$1"; fm_watcher_healthy "$2" "$3" 300 "$4"','_',str(ROOT/'bin/fm-wake-lib.sh'),str(h/'state'),str(ROOT/'bin/fm-watch.sh'),str(h)],env=e,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True)
 return p.returncode==0

def seed(h,e,name='seed'):
 p=start(['bin/fm-watch.sh'],e,h/(name+'.out'))
 until(lambda: read(lock(h)/'pid')==str(p.pid) and read(lock(h)/'pid-identity') and (h/'state/.last-watcher-beat').exists())
 log(f'watcher pid={p.pid}; identity={read(lock(h)/"pid-identity")}'); return p

def stop(h,e):
 p=run(['bin/fm-watch-arm.sh','--stop'],e); assert p.returncode==0,p.stdout

def save(h):
 dest=EVID/h.name; dest.mkdir(exist_ok=True)
 for f in h.glob('*.out'):shutil.copy2(f,dest/f.name)

def scenario(name,fn):
 log('\nSCENARIO '+name)
 try:fn(); results.append(dict(name=name,result='pass',live=True,evidence='live-transcript.log',reason='Real local watcher/arm processes in marked disposable homes; inputs and any injected OS-read faults are described in the transcript.'))
 except Exception as ex:
  log('FAIL '+repr(ex));results.append(dict(name=name,result='fail',live=True,evidence='live-transcript.log',reason=str(ex))); raise

# Fault only the OS process identity read; run all product scripts unchanged.
def flaky(h,e,n):
 b=h/'faultbin'; b.mkdir(); (h/'fail-count').write_text(str(n))
 script='''#!/usr/bin/env bash
case "$*" in *lstart=*command=*) ;; *) exec /bin/ps "$@" ;; esac
prev=; target=
for arg in "$@"; do [ "$prev" != -p ] || target=$arg; prev=$arg; done
/bin/ps -ww -o args= -p "$target" 2>/dev/null | /usr/bin/grep -q 'fm-watch\\.sh' || exec /bin/ps "$@"
n=$(cat "$FM_HOME/fail-count"); printf '%s\\n' "probe pid=$target remaining=$n" >> "$FM_HOME/probes.out"
if [ "$n" -gt 0 ]; then echo "$((n-1))" > "$FM_HOME/fail-count"; exit 1; fi
exec /bin/ps "$@"
'''
 (b/'ps').write_text(script); (b/'ps').chmod(0o755); e['PATH']=str(b)+':'+env['PATH']; return e

def transient():
 h,e=new('transient'); flaky(h,e,2); p=seed(h,e)
 assert healthy(h,e); assert int(read(h/'fail-count'))==0
 log('health=ready after two empty OS identity reads; probes:\n'+read(h/'probes.out'))
 stop(h,e);p.wait(timeout=15);save(h)

def permanent():
 h,e=new('permanent');flaky(h,e,100);p=start(['bin/fm-watch.sh'],e,h/'failed.out');rc=p.wait(timeout=45)
 log(f'watcher failure exit={rc}; '+read(h/'failed.out'))
 assert rc!=0 and 'pid identity after 5 attempts' in read(h/'failed.out')
 assert not (lock(h)/'pid').exists() and not (lock(h)/'pid-identity').exists()
 assert len(read(h/'probes.out').splitlines())==5
 log('singleton lock released; no empty pid-identity persisted')
 (h/'fail-count').write_text('0');q=seed(h,e,'relaunch');assert healthy(h,e);log('subsequent ordinary launch is healthy');stop(h,e);q.wait(timeout=15);save(h)

def recovery():
 for mode in ('arm','restart','detach-hold','stop'):
  h,e=new('recover-'+mode);p=seed(h,e);old=p.pid
  (lock(h)/'pid-identity').write_text('\n');assert not healthy(h,e)
  log(f'mode={mode}; default state=$FM_HOME/state; abandoned pid={old}; pid-identity bytes=1')
  a=start(['bin/fm-watch-arm.sh','--'+mode],e,h/'arm.out')
  if mode=='stop':
   assert a.wait(timeout=60)==0;assert not alive(old);assert not (lock(h)/'pid').exists()
  else:
   until(lambda:'watcher: started ' in read(h/'arm.out'),65)
   newpid=int(read(lock(h)/'pid'));assert newpid!=old and alive(newpid) and healthy(h,e)
   assert not alive(old);log(f'successor pid={newpid}; health=ready; predecessor stopped')
   stop(h,e)
  p.wait(timeout=15);a.wait(timeout=30);log(read(h/'arm.out'));save(h)

def refusal():
 # Real unrelated process with a child; same script in another home; stale/missing generation.
 for mode in ('unrelated-tree','foreign-watcher','stale-generation','missing-generation'):
  h,e=new('refuse-'+mode)
  if mode=='unrelated-tree':
   p=start(['bash','-c','sleep 300 & echo $! > "$1"; wait','_',str(h/'child.pid')],e,h/'holder.out');until(lambda:read(h/'child.pid'))
   owner=h/'state/.watch.lock.owner.fixture';owner.mkdir();(h/'state/.watch.lock').symlink_to(owner)
   startid=run(['bash','-c','. "$1"; fm_pid_start_time "$2"','_',ROOT/'bin/fm-wake-lib.sh',p.pid],e).stdout.strip()
   for k,v in {'pid':str(p.pid),'pid-start':startid,'fm-home':str(h),'watcher-path':str(ROOT/'bin/fm-watch.sh'),'pid-identity':''}.items():(owner/k).write_text(v+'\n')
   child=int(read(h/'child.pid'))
  elif mode=='foreign-watcher':
   other,oe=new('actual-foreign-home');p=seed(other,oe)
   shutil.copytree(lock(other),h/'state/.watch.lock.owner.fixture');(h/'state/.watch.lock').symlink_to(h/'state/.watch.lock.owner.fixture')
   (lock(h)/'fm-home').write_text(str(h)+'\n');(lock(h)/'pid-start').write_text('previous-holder-generation\n');(lock(h)/'pid-identity').write_text('\n')
   child=None
  else:
   p=seed(h,e);(lock(h)/'pid-identity').write_text('\n');child=None
   if mode=='stale-generation':(lock(h)/'pid-start').write_text('old-generation\n')
   else:(lock(h)/'pid-start').unlink()
  r=run(['bin/fm-watch-arm.sh','--stop'],e);assert r.returncode!=0
  assert alive(p.pid) and read(lock(h)/'pid')==str(p.pid)
  if child:assert alive(child)
  log(f'{mode}: holder {p.pid}'+(f' and child {child}' if child else '')+' survived; refused lock retained')
  if child:os.kill(child,signal.SIGTERM)
  p.terminate();p.wait(timeout=20);save(h)

def concurrent():
 h,e=new('concurrent-publication');flaky(h,e,2)
 p=start(['bin/fm-watch.sh'],e,h/'seed.out')
 until(lambda:(lock(h)/'fm-home').exists() and not read(lock(h)/'pid-identity'))
 a=start(['bin/fm-watch-arm.sh','--detach-hold'],e,h/'arm.out')
 assert a.wait(timeout=60)==0
 assert alive(p.pid) and read(lock(h)/'pid')==str(p.pid) and healthy(h,e)
 log('arm raced incomplete publication and preserved the original healthy holder; '+read(h/'arm.out'))
 stop(h,e);p.wait(timeout=15);save(h)

try:
 scenario('Local watcher retries two transient empty OS identity reads and becomes healthy',transient)
 scenario('Local watcher exhausts five empty OS reads, exits nonzero, releases its lock, and relaunches',permanent)
 scenario('Local arm, restart, detach-hold, and stop recover an empty identity with default home state',recovery)
 scenario('Local stop refuses unrelated process trees, foreign watcher generations, and missing/stale generation evidence',refusal)
 scenario('Local concurrent arm preserves a watcher that finishes identity publication',concurrent)
finally:
 for p in children:
  if p.poll() is None:
   try:os.killpg(p.pid,signal.SIGTERM)
   except ProcessLookupError:pass
 for p in children:
  try:p.wait(timeout=20)
  except subprocess.TimeoutExpired:os.killpg(p.pid,signal.SIGKILL);p.wait()
 for f in handles:f.close()
 (EVID/'live-results.json').write_text(json.dumps(results,indent=2)+'\n')
 log('All driver-owned child processes waited and stopped.')
 LOG.close()
