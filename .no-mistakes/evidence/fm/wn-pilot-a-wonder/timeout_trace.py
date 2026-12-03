import pathlib,subprocess,os,signal,time,shutil
R=pathlib.Path.cwd();E=pathlib.Path('~/.no-mistakes/evidence/01M8WC3MY6931FJHFQ8J6V4ADY');L=R/'.validation-timeout-trace'
def tm(*args,timeout=15):return subprocess.run(['bash',str(R/'bin/fm-lab-home.sh'),'tmux',str(L),*args],capture_output=True,text=True,timeout=timeout)
pid=None
try:
 subprocess.run(['bash',str(R/'bin/fm-lab-home.sh'),'create',str(L)],check=True,capture_output=True)
 tm('new-session','-d','-s','fm-lab','-x','100','-y','30','/bin/bash','--noprofile','--norc')
 pid=int(tm('display-message','-p','-t','fm-lab','#{pid}').stdout.strip())
 socket=tm('display-message','-p','-t','fm-lab','#{socket_path}').stdout.strip()
 env=os.environ.copy();env['TMUX']=socket+','+str(pid)+',0'
 os.kill(pid,signal.SIGSTOP)
 start=time.monotonic()
 with (E/'timeout-probe-trace.txt').open('w') as out:
  p=subprocess.Popen(['bash','-xc','. "$1/bin/fm-timeout-lib.sh"; fm_run_timed_fn 2 tmux list-sessions; rc=$?; echo AFTER_TIMEOUT_RC=$rc; exit "$rc"','_',str(R)],env=env,stdout=out,stderr=subprocess.STDOUT,start_new_session=True)
  try:
   rc=p.wait(timeout=12)
   (E/'timeout-probe-status.txt').write_text(f'exit={rc} elapsed={time.monotonic()-start:.2f}\n')
  except subprocess.TimeoutExpired:
   ps=subprocess.run(['ps','-axo','pid=,ppid=,pgid=,stat=,comm='],capture_output=True,text=True).stdout
   nodes=[]
   for line in ps.splitlines():
    fields=line.strip().split(None,4)
    if len(fields)==5:nodes.append((int(fields[0]),int(fields[1]),line))
   descendants={p.pid}
   for _ in range(15):
    for child,parent,line in nodes:
     if parent in descendants:descendants.add(child)
   (E/'timeout-probe-status.txt').write_text('root still running after 12 seconds\n'+'\n'.join(line for child,parent,line in nodes if child in descendants))
   os.kill(pid,signal.SIGCONT)
   try:p.wait(timeout=10)
   except subprocess.TimeoutExpired:p.kill();p.wait()

finally:
 if pid:
  try:os.kill(pid,signal.SIGCONT)
  except ProcessLookupError:pass
 tm('kill-server')
 p=subprocess.run(['bash',str(R/'bin/fm-lab-home.sh'),'teardown',str(L)],capture_output=True,text=True)
 if p.returncode:raise RuntimeError(p.stderr)
 shutil.rmtree(L)
