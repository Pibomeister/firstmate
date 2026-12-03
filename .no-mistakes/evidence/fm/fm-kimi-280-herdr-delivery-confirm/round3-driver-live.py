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
log=open(E/'round3-live-transcript.log','w',buffering=1)
results=[]; fixture=None; session='fm-lab-kimi-r3-'+str(os.getpid()); provisioned=False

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
        with open(E/'round3-local-provider-requests.jsonl','a') as f:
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
    (E/'round3-live-results.json').write_text(json.dumps(results,indent=2))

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

try:
    (V/'work').mkdir(exist_ok=True);(V/'empty-skills').mkdir(exist_ok=True)
    (V/'brief.md').write_text('Reply only with LOCAL_DELIVERY_OK. Do not use tools.\n')
    if not (V/'lab-home').exists():
        run([ROOT/'bin/fm-lab-home.sh','create',V/'lab-home'])
    fixture=lh('fixture','create').stdout.strip()
    exports=lh('fixture','apply',fixture).stdout
    for line in exports.splitlines():
        if line.startswith('export '):
            key,value=line[7:].split('=',1);env[key]=shlex.split(value)[0]
    lh('fixture','start',fixture);lh('fixture','check',fixture)
    lh('provision',session);provisioned=True
    lh('viewer','start',session)
    # 1. No pointer submitted: no notice or idle footer can confirm it.
    p=new_pane('drop');capture(p,'drop-ready')
    r,elapsed=g(p,'wait',check=False)
    record('dropped',r.returncode==1,rc=r.returncode,elapsed=elapsed)
    # 2. Text remains in the real composer, with no Enter.
    p=new_pane('pending');h('pane','send-text',p,gate_env(p)['POINTER']);time.sleep(1)
    capture(p,'pending');state,_=g(p,'state');r,elapsed=g(p,'wait',check=False)
    record('pending',state.stdout.strip()=='pending' and r.returncode==1,state=state.stdout.strip(),rc=r.returncode,elapsed=elapsed)
    # 3. Late valid evidence returned by a deliberately slow real backend read.
    p=new_pane('late');capture(p,'late-before')
    e=gate_env(p);e['SLOW_READ']='1'
    t0=time.monotonic();proc=subprocess.Popen(['/opt/homebrew/bin/bash',str(gate),'wait'],env=e,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
    time.sleep(21)
    send_at=time.monotonic()-t0;h('pane','send-text',p,e['POINTER']);h('pane','send-keys',p,'Enter')
    out,err=proc.communicate(timeout=90);elapsed=time.monotonic()-t0
    log.write(f'LATE wait rc={proc.returncode} send_at={send_at:.3f} elapsed={elapsed:.3f}\n{out}{err}\n')
    capture(p,'late-submitted')
    record('late',proc.returncode==1 and send_at>20,rc=proc.returncode,send_at=send_at,elapsed=elapsed)
    # 4. Actual shared Herdr submit and gate with the normal deadline.
    p=new_pane('delivered');capture(p,'delivered-ready')
    r,submit_elapsed=g(p,'submit');r,elapsed=g(p,'wait',check=False)
    submitted=capture(p,'delivered-submitted')
    record('delivered',r.returncode==0 and 'Read the brief at' in submitted,rc=r.returncode,elapsed=elapsed,submit_elapsed=submit_elapsed,zero_context='context: 0%' in submitted)
    wait(p,lambda t:'LOCAL_DELIVERY_OK' in t,seconds=40);done=capture(p,'delivered-done');r,elapsed=g(p,'confirm',check=False)
    record('wrapped-nonzero',r.returncode==0 and bool(re.search(r'context: [1-9]',done)),rc=r.returncode,elapsed=elapsed)
    # 6. A fresh zero-context Kimi exits before receiving any pointer.
    p=new_pane('dead-before-delivery');capture(p,'dead-before-delivery-ready')
    h('pane','send-text',p,'/exit');h('pane','send-keys',p,'Enter')
    wait(p,lambda t:'Bye!' in t,seconds=30);time.sleep(2)
    h('pane','run',p,"PROMPT='❯ '; print -r -- '❯ Read the brief at /synthetic/absent.md and follow it exactly.'")
    time.sleep(2);capture(p,'dead-before-delivery-shell')
    state,_=g(p,'state');r,elapsed=g(p,'wait',check=False)
    record('dead-before-delivery',r.returncode==1,rc=r.returncode,state=state.stdout.strip(),elapsed=elapsed)

finally:
    if provisioned:
        lh('teardown',session)
    if fixture:
        lh('fixture','cleanup',fixture)
    server.shutdown();server.server_close();server_thread.join()
    log.close()
sys.exit(0 if results and all(x['pass'] for x in results) and len(results)==6 else 1)
