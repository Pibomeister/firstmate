import os,subprocess,pathlib,time,signal,json
R=pathlib.Path.cwd();B=R/'.validation/tree';B.mkdir();E=pathlib.Path('~/.no-mistakes/evidence/01M8WZ5YQBXYYE1Z0JNG3B3TYX');L=open(E/'tree-transcript.log','w',buffering=1);results=[];procs=[]
e={k:v for k,v in os.environ.items() if not k.startswith('FM_') and k not in ('BASH_ENV','TMUX','TMUX_PANE')};e['TMPDIR']=str(R/'.validation/tmp')
def log(s):L.write(s+'\n');print(s,flush=True)
def wait(f,t=20):
 end=time.monotonic()+t
 while time.monotonic()<end:
  if f():return
  time.sleep(.05)
 raise AssertionError('deadline')
def ps(pid,field='command'):
 p=subprocess.run(['/bin/ps','-p',str(pid),'-o',field+'='],stdout=subprocess.PIPE,text=True);return p.stdout.strip()
def alive(pid):return bool(ps(pid,'stat')) and not ps(pid,'stat').startswith('Z')
def call(args,env=e):
 p=subprocess.run([str(x) for x in args],env=env,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=45);log('$ '+' '.join(str(x) for x in args)+'\n'+p.stdout+f'rc={p.returncode}');return p
rootpy=B/'root.py';rootpy.write_text('''import subprocess,sys,time,pathlib,os
b=pathlib.Path(sys.argv[1]);p=subprocess.Popen(['/bin/sleep','300']);(b/'child').write_text(str(p.pid))
while not (b/'exec').exists():time.sleep(.01)
os.execv('/bin/sleep',['/bin/sleep','300'])
''')
try:
 for change in (True,False):
  d=B/('generation-change' if change else 'stable-generation');d.mkdir();env=e.copy();env['FM_HOME']=str(d);env['FM_STATE_OVERRIDE']=str(d/'state')
  p=subprocess.Popen(['python3',str(rootpy),str(d)],env=env);procs.append(p);wait(lambda:(d/'child').exists());child=int((d/'child').read_text())
  wait(lambda:ps(child,'comm').endswith('sleep'))
  before=call(['bash','-c','. "$1"; fm_pid_identity "$2"','_',R/'bin/fm-wake-lib.sh',p.pid],env).stdout.strip()
  log(f'root={p.pid} child={child}; verified root identity={before}')
  if change:
   b=d/'faultbin';b.mkdir();w=b/'ps';w.write_text('''#!/usr/bin/env bash
case "$*" in *'-A -o pid= -o ppid='*)
 touch "$TREE_DIR/exec"
 for ((i=0;i<500;i++)); do
  case "$(/bin/ps -p "$TREE_ROOT" -o comm=)" in *sleep*) echo 'root exec completed before descendant admission' >> "$TREE_DIR/transition"; break ;; esac
  sleep .01
 done
 ;; esac
exec /bin/ps "$@"
''');w.chmod(0o755);env.update(PATH=str(b)+':'+e['PATH'],TREE_DIR=str(d),TREE_ROOT=str(p.pid))
  result=call(['bash','-c','. "$1"; fm_watcher_stop_tree "$2" "$3" 0','_',R/'bin/fm-wake-lib.sh',p.pid,before],env)
  if change:
   assert result.returncode==0 and alive(p.pid) and alive(child)
   assert (d/'transition').exists();after=call(['bash','-c','. "$1"; fm_pid_identity "$2"','_',R/'bin/fm-wake-lib.sh',p.pid],env).stdout.strip();assert before!=after
   log(f'actual root identity changed to {after}; root and child survived; no snapshot signals authorized')
   os.kill(child,signal.SIGTERM);p.terminate();p.wait(timeout=10)
   name='Local stop-tree discards descendants when the real root exec changes identity during snapshot'
  else:
   wait(lambda:not alive(p.pid) and not alive(child));p.wait(timeout=10)
   log('stable verified root and descendant both stopped')
   name='Local stop-tree stops a stable verified root and its real descendant'
  results.append(dict(name=name,result='pass',live=True,evidence='tree-transcript.log',reason='Unmodified production stop-tree library with real OS processes. The race uses an OS process-table wrapper to synchronize an actual exec; process identities are read from real ps output.'))
finally:
 for p in procs:
  if p.poll() is None:p.kill();p.wait()
 for f in B.glob('*/child'):
  pid=int(f.read_text())
  if alive(pid):os.kill(pid,signal.SIGKILL)
 (E/'tree-results.json').write_text(json.dumps(results,indent=2)+'\n');log('All tree roots waited; no test descendant survives.');L.close()
