import os, sys, json, time, threading, subprocess, pathlib, http.server, shlex, re

ROOT=pathlib.Path.cwd(); V=ROOT/'.validation'
E=pathlib.Path('~/.no-mistakes/evidence/01M8X570W0VVMZYJ33Q97WWR2G')
env=os.environ.copy()
for k in list(env):
    if k.startswith('FM_') or k.startswith('HERDR_') or k in ('TMUX','TMUX_PANE'):
        env.pop(k)
env['FM_HERDR_LAB_STATE_DIR']=str(V/'herdr-state')
env['PATH']=str(V/'bin')+':'+env['PATH']
env['KIMI_CODE_NO_AUTO_UPDATE']='1'
env['HOME']=str(V/'shell-home')
(V/'shell-home').mkdir(exist_ok=True)
lab=ROOT/'bin/fm-herdr-lab.sh'
log=open(E/'round3-public4-transcript.log','w',buffering=1)
results=[]; fixture=None; session='fm-lab-public4-r3-'+str(os.getpid()); provisioned=False

def run(args, check=True, timeout=90, localenv=None):
    r=subprocess.run([str(a) for a in args],env=localenv or env,text=True,stdout=subprocess.PIPE,stderr=subprocess.PIPE,timeout=timeout)
    log.write('$ '+shlex.join(map(str,args))+'\n'+r.stdout+r.stderr+f'\nexit={r.returncode}\n')
    if check and r.returncode: raise RuntimeError(f'{args}: {r.returncode}: {r.stderr} {r.stdout}')
    return r
def lh(*args,**kw): return run([lab,*args],**kw)
def h(*args,**kw): return lh('run',session,*args,**kw)
def capture(pane,name):
    t=h('pane','read',pane,'--source','visible').stdout
    (E/f'round3-{name}.pane').write_text(t)
    return t
def wait(pane,pred,seconds=45):
    end=time.monotonic()+seconds
    while time.monotonic()<end:
        t=h('pane','read',pane,'--source','visible').stdout
        if pred(t): return t
        time.sleep(.5)
    raise RuntimeError('pane did not reach expected state: '+t)

class Provider(http.server.BaseHTTPRequestHandler):
    def log_message(self,*a): pass
    def do_POST(self):
        body=self.rfile.read(int(self.headers['Content-Length']))
        with open(E/'round3-public4-provider-requests.jsonl','a') as f:
            f.write(json.dumps({'at':time.time(),'path':self.path,'body':json.loads(body)})+'\n')
        self.send_response(200); self.send_header('Content-Type','text/event-stream'); self.end_headers()
        try:
            # Hold context at zero long enough to prove echo-based acceptance.
            time.sleep(10)
            for delta,finish in [({'role':'assistant','content':'LOCAL_DELIVERY_OK'},None),({},'stop')]:
                data={'id':'local-r2','object':'chat.completion.chunk','created':int(time.time()),'model':'local-gate','choices':[{'index':0,'delta':delta,'finish_reason':finish}]}
                self.wfile.write(('data: '+json.dumps(data)+'\n\n').encode());self.wfile.flush()
            self.wfile.write(b'data: [DONE]\n\n');self.wfile.flush()
        except (BrokenPipeError,ConnectionResetError): pass
server=http.server.ThreadingHTTPServer(('127.0.0.1',0),Provider)
server.daemon_threads=False
server_thread=threading.Thread(target=server.serve_forever);server_thread.start()

source=(ROOT/'bin/fm-spawn.sh').read_text()
functions=[]
for name in ['kimi_capture','kimi_composer_is_empty','kimi_pane_echoes_pointer','kimi_delivery_is_confirmed','kimi_wait_for_delivery']:
    m=re.search(r'^'+name+r'\(\) \{.*?^}',source,re.M|re.S)
    assert m,name
    functions.append(m.group())
gate=V/'gate.sh'
gate.write_text('''#!/usr/bin/env bash
set -u
cd "$RUN_ROOT"
. bin/fm-backend.sh
fm_backend_source herdr
fm_backend_herdr_cli() {
 local s=$1; shift
 if [ "${SLOW_READ:-0}" = 1 ] && [ "$1 ${2:-}" = 'pane read' ]; then
   case " $* " in *' --source recent '*) sleep 24 ;; esac
 fi
 bin/fm-herdr-lab.sh run "$s" "$@"
}
BACKEND=herdr; W=; T="$LAB_SESSION:$LAB_PANE"
'''+ '\n'.join(functions)+'''
case "$1" in
 state) fm_backend_composer_state "$BACKEND" "$T" "$W" ;;
 confirm) pane=$(kimi_capture); kimi_delivery_is_confirmed "$pane" ;;
 submit) fm_backend_send_text_submit "$BACKEND" "$T" "$POINTER" 3 0.5 0 "$W" ;;
 wait) kimi_wait_for_delivery ;;
esac
''')
def gate_env(pane):
    e=env.copy();e.update(FM_HOME=str(V/'lab-home'),RUN_ROOT=str(ROOT),LAB_SESSION=session,LAB_PANE=pane,POINTER='Read the brief at '+str(V/'brief.md')+' and follow it exactly.')
    return e
def g(pane,action,check=True,slow=False):
    e=gate_env(pane)
    if slow:e['SLOW_READ']='1'
    start=time.monotonic();r=run(['/opt/homebrew/bin/bash',gate,action],localenv=e,check=check,timeout=90)
    elapsed=time.monotonic()-start
    log.write(f'GATE action={action} rc={r.returncode} elapsed={elapsed:.3f}\n')
    return r,elapsed
def record(name,ok,**values):
    row={'name':name,'pass':bool(ok),**values};results.append(row)
    print(json.dumps(row),flush=True)
    (E/'round3-public4-results.json').write_text(json.dumps(results,indent=2))

def new_pane(label,kimi=True):
    obj=json.loads(h('workspace','create','--cwd',V/'work','--label',label,'--no-focus').stdout)
    pane=obj['result']['root_pane']['pane_id']
    # Viewer is 120 columns. Sidebar leaves 94; split leaves a 54-column pane.
    h('pane','split',pane,'--direction','right','--ratio','0.57','--cwd',V/'work','--no-focus')
    layout=json.loads(h('pane','layout','--pane',pane).stdout)['result']['layout']
    width=next(p['rect']['width'] for p in layout['panes'] if p['pane_id']==pane)
    assert width==54, width
    layout=json.loads(h('pane','layout','--pane',pane).stdout)['result']['layout']
    (E/f'round3-{label}-layout.json').write_text(json.dumps(layout,indent=2))
    if kimi:
        home=V/(session+'-'+label);(home/'.kimi-code').mkdir(parents=True)
        config=f'''default_model = "kimi-code/k3.1-pro"
[providers.local]
type = "openai"
base_url = "http://127.0.0.1:{server.server_port}/v1"
api_key = "synthetic-local-key"
[models."kimi-code/k3.1-pro"]
provider = "local"
model = "local-gate"
max_context_size = 1000000
capabilities = []
'''
        (home/'.kimi-code/config.toml').write_text(config)
        command=shlex.join(['env','HOME='+str(home),'KIMI_CODE_HOME='+str(home/'.kimi-code'),'KIMI_CODE_NO_AUTO_UPDATE=1',str(V/'kimi280'),'--auto','--skills-dir',str(V/'empty-skills')])
        h('pane','run',pane,command)
        t=wait(pane,lambda t: 'Trust this folder?' in t or 'Trust and continue' in t or ('context: 0%' in t and '│ >' in t))
        if 'Trust' in t:
            h('pane','send-keys',pane,'Enter')
            wait(pane,lambda t:'context: 0%' in t and '│ >' in t and 'Trust this folder?' not in t)
        time.sleep(2)
    return pane

proc=None; publicenv=None; project=V/'public4-project'; wt=None
try:
    home=V/'public4-home';run([ROOT/'bin/fm-lab-home.sh','create',home])
    publicenv=env.copy();publicenv.update(HOME=str(home),FM_HOME=str(home),TREEHOUSE_ROOT=str(V/'public4-pool'),KIMI_CODE_HOME=str(home/'.kimi-code'))
    (home/'.kimi-code').mkdir()
    (home/'.kimi-code/config.toml').write_text(f'''default_model = "kimi-code/k3.1-pro"
[providers.local]
type = "openai"
base_url = "http://127.0.0.1:{server.server_port}/v1"
api_key = "synthetic-local-key"
[models."kimi-code/k3.1-pro"]
provider = "local"
model = "local-gate"
max_context_size = 1000000
capabilities = []
''')
    (home/'config/herdr-presentation-spaces').write_text('off\n')
    project.mkdir();(project/'README.md').write_text('Disposable delivery lab.\n');(project/'treehouse.toml').write_text('root = "."\nmax_trees = 1\n')
    run(['git','-C',project,'init','-q','-b','main'],localenv=publicenv)
    run(['git','-C',project,'add','README.md','treehouse.toml'],localenv=publicenv)
    run(['git','-C',project,'-c','user.name=Delivery Lab','-c','user.email=lab@example.invalid','-c','commit.gpgsign=false','commit','-qm','initial'],localenv=publicenv)
    run(['git','clone','--quiet','--bare',project,V/'public4-origin.git'],localenv=publicenv)
    run(['git','-C',project,'remote','add','origin','file://'+str(V/'public4-origin.git')],localenv=publicenv)
    task='nm-kimi-r3-'+str(os.getpid())
    run([ROOT/'bin/fm-brief.sh',task,'disposable-delivery-lab','--mode','local-only','--herdr-lab'],localenv=publicenv)
    brief=home/'data'/task/'brief.md';brief.write_text(brief.read_text().replace('{TASK}','Reply only with LOCAL_DELIVERY_OK. Do not use tools.').replace('{FIRSTMATE_SPEC}','This is an isolated delivery test. Do not edit files or run lifecycle commands.'))
    # Bind the real consumer before any Herdr shell starts. The committed
    # project config is also read by treehouse inside its interactive shell.
    env['TREEHOUSE_ROOT']=str(project)
    env['HOME']=str(home)
    testenv=publicenv.copy();testenv['TREEHOUSE_ROOT']=str(project)
    leased=subprocess.run(['treehouse','get','--lease','--lease-holder','isolation-preflight'],cwd=project,env=testenv,text=True,capture_output=True,timeout=120)
    log.write('ISOLATION_PREFLIGHT '+leased.stdout+leased.stderr+'\n')
    assert leased.returncode==0
    preflight_wt=pathlib.Path(leased.stdout.strip())
    assert preflight_wt.is_relative_to(ROOT),preflight_wt
    returned=subprocess.run(['treehouse','return',str(preflight_wt)],cwd=project,env=testenv,text=True,capture_output=True,timeout=60)
    log.write('ISOLATION_RETURN '+returned.stdout+returned.stderr+'\n')
    assert returned.returncode==0
    publicenv['TREEHOUSE_ROOT']=str(project)
    fixture=lh('fixture','create').stdout.strip()
    exports=lh('fixture','apply',fixture).stdout
    for line in exports.splitlines():
        if line.startswith('export '):
            key,value=line[7:].split('=',1);env[key]=shlex.split(value)[0];publicenv[key]=env[key]
    lh('fixture','start',fixture);lh('fixture','check',fixture)
    lh('provision',session);provisioned=True;lh('viewer','start',session)
    shim=V/'public4-bin';shim.mkdir()
    # Transparent CLI isolation: every backend call uses the guarded helper.
    # This wrapper forwards to real Herdr and supplies no canned responses.
    wrapper='''#!PYTHON
import os,sys,subprocess
args=sys.argv[1:];env=os.environ.copy();env['PATH']=os.environ['LAB_REAL_PATH']
if args in [['--version'],['-V']]:
    os.execvpe('herdr',['herdr',*args],env)
session=os.environ['LAB_EXPECTED_SESSION'];clean=[];i=0
while i<len(args):
    if args[i]=='--session':
        if args[i+1]!=session: sys.exit('refused non-lab session')
        i+=2
    else: clean.append(args[i]);i+=1
os.execvpe(os.environ['LAB_HELPER'],[os.environ['LAB_HELPER'],'run',session,*clean],env)
'''.replace('PYTHON',str(V/'bin/python3'))
    (shim/'herdr').write_text(wrapper);(shim/'herdr').chmod(0o755)
    (shim/'kimi').symlink_to(V/'kimi280')
    publicenv.update(PATH=str(shim)+':'+env['PATH'],LAB_REAL_PATH=env['PATH'],LAB_EXPECTED_SESSION=session,LAB_HELPER=str(lab),HERDR_SESSION=session)
    out=open(E/'round3-public4.stdout.log','w');err=open(E/'round3-public4.stderr.log','w')
    proc=subprocess.Popen([str(ROOT/'bin/fm-spawn.sh'),task,str(project),'--mode','local-only','--yolo','off','--harness','kimi','--model','kimi-code/k3.1-pro','--backend','herdr'],env=publicenv,stdout=out,stderr=err)
    print('public spawn pid',proc.pid,flush=True)
    pane=None;end=time.monotonic()+150
    while time.monotonic()<end and proc.poll() is None:
        meta=home/'state'/f'{task}.meta'
        if meta.exists():
            fields=dict(line.split('=',1) for line in meta.read_text().splitlines() if '=' in line)
            target=fields.get('window','')
            if target.startswith(session+':'):
                pane=target.split(':',1)[1];wt=fields.get('worktree');break
        time.sleep(.5)
    if pane:
        h('pane','split',pane,'--direction','right','--ratio','0.57','--cwd',project,'--no-focus')
        layout=json.loads(h('pane','layout','--pane',pane).stdout)['result']['layout']
        (E/'round3-public4-layout.json').write_text(json.dumps(layout,indent=2))
        assert next(p['rect']['width'] for p in layout['panes'] if p['pane_id']==pane)==54
    rc=proc.wait(timeout=240);out.close();err.close()
    meta=home/'state'/f'{task}.meta'
    if meta.exists():
        fields=dict(line.split('=',1) for line in meta.read_text().splitlines() if '=' in line)
        pane=fields['window'].split(':',1)[1];wt=fields.get('worktree')
        (E/'round3-public4.meta').write_text(meta.read_text())
    if pane:
        submitted=capture(pane,'public-submitted');wait(pane,lambda t:'LOCAL_DELIVERY_OK' in t,seconds=45);capture(pane,'public-done')
    record('public-spawn',rc==0 and 'spawned '+task in (E/'round3-public4.stdout.log').read_text(),rc=rc,task=task,pane=pane,worktree=wt)
finally:
    if proc and proc.poll() is None:
        proc.terminate()
        try:proc.wait(timeout=10)
        except subprocess.TimeoutExpired:proc.kill();proc.wait()
    if provisioned:lh('teardown',session)
    if fixture:lh('fixture','cleanup',fixture)
    if wt:
        assert pathlib.Path(wt).is_relative_to(ROOT), 'refusing outside-worktree cleanup: '+wt
        check=run(['git','-C',wt,'status','--porcelain'],localenv=publicenv)
        assert not check.stdout.strip(),check.stdout
        run(['treehouse','return',wt],localenv=publicenv,timeout=90)
    server.shutdown();server.server_close();server_thread.join();log.close()
sys.exit(0 if len(results)==1 and all(x['pass'] for x in results) else 1)
