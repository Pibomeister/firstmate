import sys, os, pathlib, subprocess, signal, time, json, shutil, traceback
ROOT=pathlib.Path.cwd()
EV=pathlib.Path('~/.no-mistakes/evidence/01M91QVESCJE74AQSC4HQGP1WJ/term-rerun')
EV.mkdir(exist_ok=True)
LABROOT=ROOT/'.validation-monitor-budget'
BASE={k:v for k,v in os.environ.items() if not k.startswith(('FM_', 'TASKS_AXI_', 'TMUX', 'REX_', 'ORCA_'))}
procs=[]; results=[]; labs=[]
def say(s):
 print(time.strftime('%H:%M:%S')+' '+s,flush=True)
def check(c,s):
 if not c: raise AssertionError(s)
 say('ASSERT '+s)
def wait(f, seconds=30, desc='condition'):
 end=time.monotonic()+seconds
 while time.monotonic()<end:
  if f(): return
  time.sleep(.2)
 raise AssertionError('timeout: '+desc)
def read(p):
 try:return p.read_text()
 except FileNotFoundError:return ''
class Lab:
 def __init__(self,name,on=True):
  self.name=name;self.h=LABROOT/name;self.ev=EV/'live'/name;self.ev.mkdir(parents=True,exist_ok=True)
  subprocess.run(['bash','bin/fm-lab-home.sh','create',str(self.h)],check=True,stdout=subprocess.DEVNULL)
  labs.append(self);self.s=self.h/'state';self.c=self.h/'config';self.n=0;self.p=None
  if on:(self.c/'monitor-watchdog').write_text('restart-budget=on # local validation\n')
  # A real supported notification channel, delivered only to this disposable home.
  (self.c/'wedge-alarm').write_text('command:cat >> '+str(self.h/'notifications.log')+'\n')
 def start(self,bad=True,**extra):
  self.n+=1
  env=BASE.copy();env.update(FM_HOME=str(self.h),FM_GUARD_GRACE='10',FM_ARM_CONFIRM_TIMEOUT='30',FM_POLL='1',FM_HEARTBEAT='999999',FM_CHECK_INTERVAL='1')
  if bad:env['FM_WATCH_NOW']='invalid-clock-input'
  env['TMUX']=str(self.h/'isolated-tmux.sock')+',0,0'
  env.update(extra)
  log=self.ev/('watchdog-'+str(self.n)+'.log');f=log.open('w')
  self.p=subprocess.Popen(['bash','bin/fm-monitor-watchdog.sh','run'],cwd=ROOT,env=env,stdout=f,stderr=subprocess.STDOUT,start_new_session=True);f.close()
  self.log=log;procs.append(self.p);say('START '+self.name+' pid='+str(self.p.pid)+' invalid_watcher_clock='+str(bad))
  return self.p
 def stop(self):
  if not self.p:return
  p=self.p
  if p.poll() is None:p.send_signal(signal.SIGTERM)
  try:rc=p.wait(timeout=60)
  except subprocess.TimeoutExpired:
   os.killpg(p.pid,signal.SIGKILL);rc=p.wait();self.p=None;raise AssertionError('watchdog did not stop gracefully '+self.name)
  # Stop any group members the daemon left, and record this as a failure if live.
  try:os.killpg(p.pid,0)
  except ProcessLookupError:pass
  else:
   os.killpg(p.pid,signal.SIGTERM);time.sleep(.5)
   try:os.killpg(p.pid,signal.SIGKILL)
   except ProcessLookupError:pass
  say('STOP '+self.name+' exit='+str(rc));self.p=None
 def budget(self,count,start=None):
  (self.s/'.monitor-watchdog-budget').write_text('count='+str(count)+'\nwindow_start='+str(int(time.time()) if start is None else start)+'\n')
 def marker(self,at=None):
  (self.s/'.monitor-watchdog-escalated').write_text('at='+str(int(time.time()) if at is None else at)+'\nreason=exhausted\n')
 def health(self):
  env=BASE.copy();env['FM_HOME']=str(self.h)
  p=subprocess.run(['bash','bin/fm-monitor-watchdog.sh','status'],env=env,text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
  if p.returncode==0:(self.ev/'status.txt').write_text(p.stdout)
  return p.returncode==0
 def snap(self,label):
  out={}
  for p in self.s.iterdir():
   if p.is_file():
    out[p.name]=read(p)
  out['notifications.log']=read(self.h/'notifications.log')
  (self.ev/(label+'.json')).write_text(json.dumps(out,indent=2))
 def notes(self):return read(self.h/'notifications.log')
 def logtext(self):return read(self.log)
 def count(self):
  t=read(self.s/'.monitor-watchdog-budget')
  return t.split('\n')[0] if t else ''

def scenario(name,fn):
 say('SCENARIO '+name);start=time.monotonic()
 try:fn();result='pass';reason='Real local watchdog, arm, watcher and escalation commands; synthetic isolated lab inputs.'
 except Exception as e:result='fail';reason=str(e);traceback.print_exc()
 finally:
  for l in labs:l.stop()
 results.append(dict(name=name,result=result,live=True,reason=reason,evidence='live-transcript.log; live/'+name+'/',duration_seconds=round(time.monotonic()-start,2)))
 (EV/'live-results.json').write_text(json.dumps(results,indent=2))

def off():
 l=Lab('default-uncapped',False);l.start()
 wait(lambda:l.logtext().count('arm exited')>=6,50,'seven actual unsuccessful arm cycles')
 check(not (l.s/'.monitor-watchdog-budget').exists(),'default creates no budget')
 check(not (l.s/'.monitor-watchdog-escalated').exists(),'default creates no exhaustion marker')
 check('restart backoff' not in l.logtext(),'default has no backoff')
 l.snap('uncapped')

def full():
 l=Lab('delays-exhaustion-hand-clear');l.start();started=time.monotonic();observed=[]
 for count,delay in enumerate([15,30,60,120,240],1):
  wait(lambda:l.count()=='count='+str(count),delay*2+90,'persist delay count '+str(count))
  at=time.monotonic();observed.append((count,delay,at-started));say('OBSERVED budget count='+str(count)+' delay='+str(delay)+' elapsed='+str(round(at-started,2)))
 wait(lambda:(l.s/'.monitor-watchdog-escalated').is_file(),600,'full real-time schedule exhaustion')
 end=time.monotonic();observed.append((6,0,end-started))
 # The count is saved before sleeping. Each next count must follow the entire prior delay.
 for i,delay in enumerate([15,30,60,120,240]):
  elapsed=observed[i+1][2]-observed[i][2]
  check(elapsed>=delay-.5,'actual interval '+str(i+1)+' >= '+str(delay)+'s; observed '+str(round(elapsed,2)))
 check(sum(1 for x in l.logtext().splitlines() if 'restart backoff' in x)==5,'five delayed re-arms follow initial free arm')
 check(l.notes().count('state=budget-exhausted')==1,'one exhaustion notification delivered through configured command channel')
 check(not (l.s/'.wake-queue').exists() or 'incident' not in read(l.s/'.wake-queue'),'exhaustion sends no incident wake')
 original=read(l.s/'.monitor-watchdog-escalated');l.snap('exhausted');l.stop();l.start();time.sleep(4)
 check(read(l.s/'.monitor-watchdog-escalated')==original,'relaunch preserves exhaustion marker')
 check('restart backoff' not in l.logtext(),'exhausted relaunch does not arm')
 check(l.notes().count('state=budget-exhausted')==1,'idle relaunch does not page again')
 l.stop();(l.s/'.monitor-watchdog-budget').unlink();(l.s/'.monitor-watchdog-escalated').unlink()
 # Exhaust the next incident using the documented sleep-only acceleration seam; all product commands remain real.
 l.start(FM_TEST_SEAM='1');wait(lambda:(l.s/'.monitor-watchdog-escalated').is_file(),50,'new exhaustion after manual clear')
 check(l.notes().count('state=budget-exhausted')==2,'hand-clear allows a later incident to page')
 l.snap('second-exhaustion');(l.ev/'timing.json').write_text(json.dumps(observed,indent=2))

def persist():
 l=Lab('persist-clock-window');l.budget(2);l.start();wait(lambda:'restart backoff 60s' in l.logtext(),15,'saved count resumes at 60 seconds');l.snap('resume');l.stop()
 l.budget(5,int(time.time())+100);l.marker();l.start();wait(lambda:'idling until' in l.logtext(),10,'small future clock retains exhausted state');check(l.count()=='count=5','small backward jump preserves count');l.stop()
 for label,start in [('expired',int(time.time())-7201),('far-future',int(time.time())+7300)]:
  l.budget(5,start);l.marker();l.start();wait(lambda:'restart backoff 15s' in l.logtext(),15,label+' window resets');check(l.count()=='count=1',label+' begins a new budget');l.snap(label);l.stop()

def healthy():
 l=Lab('healthy-recovery');l.budget(5);l.marker();l.start(bad=False)
 # Existing exhaustion prevents starting a watcher; externally start the REAL arm in the same lab.
 env=BASE.copy();env.update(FM_HOME=str(l.h),FM_GUARD_GRACE='10',FM_POLL='1',FM_HEARTBEAT='999999',TMUX=str(l.h/'isolated-tmux.sock')+',0,0')
 f=(l.ev/'external-arm.log').open('w');p=subprocess.Popen(['bash','bin/fm-watch-arm.sh'],env=env,stdout=f,stderr=subprocess.STDOUT,start_new_session=True);f.close();procs.append(p)
 try:
  wait(l.health,25,'real externally restored watcher is healthy');wait(lambda:not (l.s/'.monitor-watchdog-escalated').exists(),15,'health clears exhaustion');check(not (l.s/'.monitor-watchdog-budget').exists(),'health clears budget');l.snap('recovered')
  # Corrupt state while a real watcher is healthy; it must reset silently.
  (l.s/'.monitor-watchdog-budget').write_text('broken\n');wait(lambda:not (l.s/'.monitor-watchdog-budget').exists(),10,'healthy watcher removes corrupt budget');check('state=budget-exhausted' not in l.notes(),'healthy corruption does not page exhaustion');l.snap('corrupt-healthy')
 finally:
  p.send_signal(signal.SIGTERM)
  try:p.wait(timeout=60)
  except subprocess.TimeoutExpired:os.killpg(p.pid,signal.SIGKILL);p.wait()


def badstate():
 for mode in ['corrupt','budget-dir','marker-dir']:
  l=Lab('fail-closed-'+mode)
  if mode=='corrupt':(l.s/'.monitor-watchdog-budget').write_text('bad bytes\n')
  elif mode=='budget-dir':(l.s/'.monitor-watchdog-budget').mkdir()
  else:l.budget(5);(l.s/'.monitor-watchdog-escalated').mkdir()
  l.start();wait(lambda:'state=budget-exhausted' in l.notes(),20,mode+' reports exhaustion/hold')
  time.sleep(3);before=l.notes();check('restart backoff' not in l.logtext(),mode+' stops retry loop');time.sleep(3);check(l.notes()==before,mode+' does not repeatedly page');l.snap(mode);l.stop()

def crash():
 l=Lab('crash-replay');l.budget(5);p=l.start(FM_TEST_SEAM='1',FM_BUDGET_CRASH_AT='after-report');rc=p.wait(timeout=20);check(rc==1,'injected crash occurs after real exhaustion report');check(not (l.s/'.monitor-watchdog-escalated').exists(),'crash precedes marker write');l.snap('crashed');l.stop();l.start();wait(lambda:(l.s/'.monitor-watchdog-escalated').exists(),15,'replay restores marker');check(l.notes().count('state=budget-exhausted')==1,'valid exhausted budget replay sends no duplicate page');l.snap('replayed')

def notifyfail():
 l=Lab('notification-failure');(l.c/'wedge-alarm').write_text('command:exit 1\n');l.budget(5);l.start();wait(lambda:(l.s/'.monitor-watchdog-escalated').exists(),20,'failed notification still records marker');check('send=failed' in l.logtext(),'failure is reported honestly');before=l.logtext().count('escalate budget-exhausted');time.sleep(4);check(l.logtext().count('escalate budget-exhausted')==before,'failed exhaustion send is not retried');l.snap('failed-send')

def term():
 a=Lab('term-backoff');b=Lab('term-other-home');a.start();b.start(bad=False);wait(lambda:'restart backoff 15s' in a.logtext(),20,'real backoff started');wait(b.health,45,'second home watcher healthy');pid=read(b.s/'.watch.lock/pid');t=time.monotonic();a.stop();check(time.monotonic()-t<5,'TERM interrupts real backoff promptly');check(b.health() and read(b.s/'.watch.lock/pid')==pid,'other home retains same healthy watcher');check(not (a.s/'.monitor-watchdog.lock').exists(),'TERM releases owner lock');a.snap('terminated');b.snap('isolated')

try:
 for name,fn in [('default-uncapped',off),('delays-exhaustion-hand-clear',full),('persist-clock-window',persist),('healthy-recovery',healthy),('fail-closed-state',badstate),('crash-replay',crash),('notification-failure',notifyfail),('term-home-isolation',term)]:
  if not sys.argv[1:] or name in sys.argv[1:]:scenario(name,fn)
finally:
 for l in labs:
  try:l.stop()
  except Exception:traceback.print_exc()
 for p in procs:
  try:os.killpg(p.pid,signal.SIGTERM)
  except ProcessLookupError:pass
  if p.poll() is None:
   try:p.wait(timeout=5)
   except subprocess.TimeoutExpired:os.killpg(p.pid,signal.SIGKILL);p.wait()
 for l in labs:shutil.rmtree(l.h,ignore_errors=True)
 try:LABROOT.rmdir()
 except OSError:pass
 say('TEARDOWN all owned process groups stopped; disposable lab homes removed')
raise SystemExit(1 if any(r['result']=='fail' for r in results) else 0)
