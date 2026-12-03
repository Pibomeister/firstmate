import pathlib,subprocess,os,signal,time,shutil
R=pathlib.Path.cwd();E=pathlib.Path('~/.no-mistakes/evidence/01M8WC3MY6931FJHFQ8J6V4ADY');L=R/'.validation-timeout-probe'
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
 try:
  p=subprocess.run(['bash','-c','. "$1/bin/fm-timeout-lib.sh"; fm_run_timed_fn 2 tmux list-sessions','_',str(R)],env=env,capture_output=True,text=True,timeout=15)
  text=f'exit={p.returncode} elapsed={time.monotonic()-start:.2f}\n{p.stdout}{p.stderr}'
 except subprocess.TimeoutExpired as ex:text='probe exceeded 15s: '+str(ex)
 (E/'timeout-probe.txt').write_text(text)
finally:
 if pid:
  try:os.kill(pid,signal.SIGCONT)
  except ProcessLookupError:pass
 tm('kill-server')
 p=subprocess.run(['bash',str(R/'bin/fm-lab-home.sh'),'teardown',str(L)],capture_output=True,text=True)
 if p.returncode:raise RuntimeError(p.stderr)
 shutil.rmtree(L)
