import os,sys,subprocess,time,re,json,shlex
from pathlib import Path
root=Path.cwd(); lab=root/'.validation-agy'; ev=Path('~/.no-mistakes/evidence/01M8WY26X1NGGTZ1AWV3PRDJB9'); session='fm-lab-agy-ansi-01m8'; pane='w1:p4'
e=os.environ.copy(); e.update(PATH=str(lab/'tools')+os.pathsep+e['PATH'],FM_HOME=str(lab/'home'),FM_HERDR_LAB_STATE_DIR=str(lab/'herdr-state'),HERDR_CONFIG_PATH=str(lab/'herdr.toml'))
for k in ['FM_ROOT_OVERRIDE','FM_STATE_OVERRIDE','FM_DATA_OVERRIDE','FM_CONFIG_OVERRIDE','FM_PROJECTS_OVERRIDE','FM_GATE_REFUSE_BYPASS','HERDR_SOCKET_PATH','HERDR_PANE_ID','HERDR_TAB_ID','HERDR_WORKSPACE_ID']: e.pop(k,None)
log=(ev/'live-relaunch.log').open('w',buffering=1)
results=[x for x in json.loads((ev/'live-results.json').read_text()) if 'error' not in x]
def note(s): print(s,flush=True); log.write(s+'\n')
def run(args,timeout=180,check=True):
 note('$ '+shlex.join(map(str,args)))
 p=subprocess.run(list(map(str,args)),env=e,cwd=root,stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=timeout)
 # Never retain account banners. CLI commands and composer crops are the evidence.
 out=re.sub(r'[\w.+-]+@[\w.-]+\.[a-zA-Z]+','[account omitted]',p.stdout)
 note(out.strip()+'\n[exit '+str(p.returncode)+']')
 if check and p.returncode: raise RuntimeError('Command failed: '+shlex.join(map(str,args)))
 return p.returncode,p.stdout

def cli(*args,**kw): return run(['bin/fm-herdr-lab.sh','run',session,*args],**kw)
def capture(name):
 _,s=cli('pane','read',pane,'--source','visible','--format','ansi')
 # The captured composer is an intentional terminal-byte contract. Keep it,
 # excluding account, workspace, transcript, and unrelated rows above it.
 lines=s.splitlines(); starts=[i for i,x in enumerate(lines) if re.search('─{12}',re.sub(r'\x1b\[[0-?]*[ -/]*[@-~]','',x))]
 if starts: s='\n'.join(lines[max(0,starts[-2] if len(starts)>1 else starts[0]):])+'\n'
 else: s='\n'.join(lines[-15:])+'\n'
 s=re.sub(r'[\w.+-]+@[\w.-]+\.[a-zA-Z]+','[account omitted]',s)
 (ev/(name+'.ansi')).write_text(s)
 return s

def classify(want,base=False):
 source='. .validation-agy/base-composer.sh;' if base else ''
 code='. bin/fm-backend.sh; fm_backend_source herdr; '+source+'fm_backend_herdr_composer_state '+session+':'+pane+'; printf "\\n"'
 _,out=run(['/bin/bash','-c',code],timeout=120)
 assert out.strip()==want,(want,out)
 return out.strip()

def control(*args,ok=True): return run(['/bin/bash','.validation-agy/control-ansi.sh',*args],timeout=420,check=ok)
try:
 cli('pane','run',pane,'/bin/bash '+shlex.quote(str(lab/'launch-agy-ansi.sh')))
 for _ in range(80):
  _,s=cli('pane','read',pane,'--source','visible','--format','text')
  if '? for shortcuts' in s: break
  time.sleep(0.5)
 else: raise RuntimeError('No AGY idle composer after fixture restart')
 classify('empty')
 code,out=control('relaunch','--note','Reply exactly LAB READY. Do not read or change files or run tools. This is a disposable lifecycle check.')
 assert 'relaunch' in out,out
 # The replacement keeps this endpoint. Prove its process and final output.
 cli('agent','get',pane); cli('pane','process-info','--pane',pane)
 for _ in range(60):
  _,s=cli('pane','read',pane,'--source','visible','--format','text')
  if re.search(r'^\s*LAB READY[.!]?\s*$',s,re.M) and '? for shortcuts' in s: break
  time.sleep(1)
 else: raise RuntimeError('Replacement did not finish its bounded LAB READY prompt')
 capture('agy-relaunched'); classify('empty')
 control('exit')
 cli('pane','process-info','--pane',pane)
 results.append({'name':'Relaunch an empty Solarized AGY pane, observe a real replacement reply, then exit it','result':'pass','live':True})
 note('ALL LIVE SCENARIOS PASSED')
except Exception as exc:
 note(type(exc).__name__+': '+str(exc)); results.append({'error':str(exc)})
 (ev/'live-results.json').write_text(json.dumps(results,indent=2)); raise
finally:
 (ev/'live-results.json').write_text(json.dumps(results,indent=2)); log.close()
