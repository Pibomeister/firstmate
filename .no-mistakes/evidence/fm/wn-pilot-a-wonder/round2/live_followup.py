import os, pathlib, subprocess, time, json, signal, shutil, sys, html
ROOT=pathlib.Path('{run-worktree}')
EVID=pathlib.Path('~/.no-mistakes/evidence/01M8WC3MY6931FJHFQ8J6V4ADY/round2')
SCRATCH=ROOT/'.validation-round2-followup'
ENV=os.environ.copy()
for key in list(ENV):
    if key.startswith(('FM_', 'TASKS_AXI_', 'REX_', 'ORCA_', 'NO_MISTAKES_')) or key in ['TMUX','TMUX_PANE','GIT_DIR','GIT_WORK_TREE','GIT_INDEX_FILE','GIT_COMMON_DIR']:
        ENV.pop(key,None)
ENV.update(HOME=str(SCRATCH/'user'),GIT_CONFIG_GLOBAL='/dev/null',GIT_CONFIG_NOSYSTEM='1',GIT_AUTHOR_NAME='Lab',GIT_AUTHOR_EMAIL='lab@example.invalid',GIT_COMMITTER_NAME='Lab',GIT_COMMITTER_EMAIL='lab@example.invalid',TERM='xterm-256color')
LAB=SCRATCH/'home'
owned=[]
stopped=[]
records=[]

def run(args,env=None,check=True,timeout=120):
    p=subprocess.run([str(a) for a in args],cwd=ROOT,env=env or ENV,text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,timeout=timeout)
    if check and p.returncode: raise RuntimeError(f'{args}: exit={p.returncode}: {p.stdout}')
    return p

def tm(*args,check=True):
    return run(['bash',ROOT/'bin/fm-lab-home.sh','tmux',LAB,*args],check=check,timeout=30)

def capture(target,history=False):
    return tm('capture-pane','-p','-t',target,'-S','-60' if history else '-0',check=False).stdout

def meta(path):
    return dict(line.split('=',1) for line in path.read_text().splitlines() if '=' in line)

def emit(tty,text):
    with open(tty,'wb',buffering=0) as f:
        f.write(('\x1b[?25l\x1b[2J\x1b[H'+text.replace('\n','\r\n')).encode())

def cleanup():
    for pid in stopped:
        try: os.kill(pid,signal.SIGCONT)
        except ProcessLookupError: pass
    for p in owned:
        if p.poll() is None:
            p.terminate()
            try: p.wait(timeout=15)
            except subprocess.TimeoutExpired: p.kill(); p.wait()
    tm('kill-server',check=False)
    out=run(['bash',ROOT/'bin/fm-lab-home.sh','teardown',LAB],check=False)
    (EVID/'followup-cleanup.txt').write_text(f'lab teardown exit={out.returncode}\n{out.stdout}')
    if out.returncode: raise RuntimeError(out.stdout)
    for base, dirs, files in os.walk(SCRATCH, followlinks=False):
        os.chmod(base,0o700)
    shutil.rmtree(SCRATCH)


def scenario(name,frame,expected,history=False,gone=False,route=None,fresh=False,unreadable=False,exhausted=False):
    ident=('w' if route=='watch' else 's')+('0'*63) if route else 'lab-'+name
    wt=SCRATCH/ident
    run(['git','-C',SCRATCH/'project','worktree','add','-b','fm/'+ident,wt])
    (wt/'unfinished.txt').write_text('unfinished task work\n')
    (wt/'gate-receipt.txt').write_text('retained gate receipt\n')
    data=LAB/'data'/ident
    data.mkdir()
    (data/'brief.md').write_text('# Task\n\nWait for input. Do not run tools or change any file.\n')
    target='fm-lab:fm-'+ident
    tm('new-window','-d','-t','fm-lab','-n','fm-'+ident,'-c',wt,'env','FM_HOME='+str(LAB),'CODEX_HOME='+str(SCRATCH/'codex'),'/bin/bash','--noprofile','--norc')
    mp=LAB/'state'/f'{ident}.meta'
    old_model='a'*55 if route else 'default'
    new_model='b'*54 if route else ''
    (LAB/'config/failover-order').write_text('codex'+(':'+new_model if new_model else '')+'\n')
    mp.write_text(f'window={target}\nendpoint_task_id={ident}\nworktree={wt}\nproject={SCRATCH / "project"}\nharness=grok\nkind=ship\nmode=local-only\nyolo=off\ntasktmp={SCRATCH / (ident+"-tasktmp")}\nmodel={old_model}\neffort=default\nspawn_gen=s1.{ident}\nbranch=fm/{ident}\n')
    (LAB/'state'/f'{ident}.status').write_text('working: unfinished isolated lab task\n')
    env=ENV.copy()
    socket=tm('display-message','-p','-t',target,'#{socket_path}').stdout.strip()
    serverpid=tm('display-message','-p','-t',target,'#{pid}').stdout.strip()
    env.update(FM_CONTROL_BIN=str(SCRATCH/'capture-control'),FM_HOME=str(LAB),TMUX=socket+','+serverpid+',0',CODEX_HOME=str(SCRATCH/'codex'),FM_SPAWN_NO_GUARD='1',FM_CONTROL_POLL='0.2',FM_CONTROL_LAUNCH_WAIT='30',FM_FAILOVER_RELAUNCH_TIMEOUT='180',FM_FAILOVER_SETTLE_SECS='18',FM_FAILOVER_SETTLE_POLL='1',FM_FAILOVER_QUOTA_SECONDS='2')
    outpath=EVID/(name+'-failover.txt')
    cmd=['bash',str(ROOT/'bin/fm-failover.sh'),'worker',ident,'--reason','rate_limit']
    if route=='watch':
        cmd=['bash','-c','. "$1/bin/fm-watch.sh"; provider_failover_check "$2" "$3" ship "API Error: 429 rate limit" frame','_',str(ROOT),target,ident]
        env.update(FM_FAILOVER_WATCH_TIMEOUT='300',FM_WATCHER_STALE_GRACE='400',FM_FAILOVER_WATCH_RELAUNCH_TIMEOUT='180')
    if route=='stall':
        tty=tm('display-message','-p','-t',target,'#{pane_tty}').stdout.strip()
        emit(tty,'API Error: 503 service unavailable\n\n❯ ')
        env.update(TYPESAFE_BASE=classifier_base,TYPESAFE_API_KEY='local-synthetic-key')
        cmd=['bash','-c','bash "$1/bin/fm-stall-watch.sh" check "$2" && bash "$1/bin/fm-stall-watch.sh" check "$2"','_',str(ROOT),ident]
    if exhausted:
        env.update(FM_FAILOVER_DEADLINE=str(int(time.time())+65),FM_FAILOVER_MIN_RELAUNCH_SECS='1',LAB_CONTROL_POST_DELAY='80')
    with outpath.open('w') as out:
        p=subprocess.Popen(cmd,cwd=ROOT,env=env,stdout=out,stderr=subprocess.STDOUT)
        owned.append(p)
        deadline=time.monotonic()+180
        launched=False
        while time.monotonic()<deadline:
            if p.poll() is not None: break
            m=meta(mp)
            if m.get('harness')=='codex' and m.get('spawn_gen')!='s1.'+ident:
                launched=True
                break
            time.sleep(.2)
        if not launched:
            try: p.wait(timeout=10)
            except subprocess.TimeoutExpired: p.terminate();p.wait(timeout=10)
            raise RuntimeError(f'{name}: real lifecycle did not publish Codex: {outpath.read_text()}\n{capture(target)}')
        # The actual installed Codex has been launched by fm-control/fm-spawn.
        # Freeze only its owned process tree so terminal stimuli cannot race its renderer.
        time.sleep(.5)
        pane_pid=int(tm('display-message','-p','-t',target,'#{pane_pid}').stdout.strip())
        codexes=[]
        proc_deadline=time.monotonic()+35
        while not codexes and time.monotonic()<proc_deadline:
            ps=run(['ps','-axo','pid=,ppid=,comm=']).stdout
            nodes=[]
            for line in ps.splitlines():
                parts=line.strip().split(None,2)
                if len(parts)==3:
                    try: nodes.append((int(parts[0]),int(parts[1]),parts[2]))
                    except ValueError: pass
            descendants={pane_pid}
            for _ in range(15):
                for pid,ppid,comm in nodes:
                    if ppid in descendants: descendants.add(pid)
            codexes=[(pid,comm) for pid,ppid,comm in nodes if pid in descendants and 'codex' in pathlib.Path(comm).name.lower()]
            if not codexes: time.sleep(.5)
        if not codexes:
            (EVID/(name+'-owned-processes.txt')).write_text(str([n for n in nodes if n[0] in descendants])+'\n'+capture(target))
            raise RuntimeError(f'{name}: no real Codex process in lab pane')
        for pid,comm in codexes:
            os.kill(pid,signal.SIGSTOP);stopped.append(pid)
        before=capture(target)
        tty=tm('display-message','-p','-t',target,'#{pane_tty}').stdout.strip()
        (EVID/(name+'-real-launch.txt')).write_text('Installed Codex launched by real fm-control -> fm-spawn\n'+str(codexes)+'\n'+before)
        emit(tty,'Loading…\n')
        time.sleep(1)
        if history:
            with open(tty,'wb',buffering=0) as f: f.write(b'\x1b[?1049l\x1b[?47l')
            with open(tty,'wb',buffering=0) as f: f.write(('\n'.join('Finished working on the parser. ❯ '+str(i) for i in range(80))+'\n').replace('\n','\r\n').encode())
        emit(tty,frame)
        if fresh:
            gen=run(['bash',ROOT/'bin/fm-busy-event.sh','arm',LAB/'state',ident],env=env).stdout.strip()
            run(['bash',ROOT/'bin/fm-busy-event.sh','apply',LAB/'state',ident,'idle','--gen',gen,'--source','claude-hook','--event','stop-failure'],env=env)
            hook=subprocess.run(['bash',str(ROOT/'bin/fm-failover.sh'),'hook',ident,'--gen',gen,'--state',str(LAB/'state')],input='{"error":"billing_error"}',text=True,env=env,cwd=ROOT,capture_output=True,check=True)
            (EVID/(name+'-hook.txt')).write_text(hook.stdout+hook.stderr)
        server_stopped=None
        if unreadable:
            # Wait for the real control transaction to confirm the installed CLI.
            control_journal=LAB/'state'/(ident+'.control-relaunch')
            for _ in range(150):
                if control_journal.exists() and 'phase=complete' in control_journal.read_text(): break
                time.sleep(.1)
            server_stopped=int(serverpid)
            os.kill(server_stopped,signal.SIGSTOP);stopped.append(server_stopped)
            stopped_at=time.monotonic()
        if gone:
            tm('kill-window','-t',target)
        p.wait(timeout=150)
        bounded_elapsed=time.monotonic()-stopped_at if server_stopped else None
        if server_stopped:
            os.kill(server_stopped,signal.SIGCONT);stopped.remove(server_stopped)
    output=outpath.read_text()
    if route:
        queue=LAB/'state'/'.wake-queue'
        report=queue.read_text() if queue.exists() else ''
        (EVID/(name+'-wake-message.txt')).write_text(report)
        output+='\n'+report
        if route=='stall':
            for f in (LAB/'state'/'stall-watch').glob('.report.*'):
                if ident in f.read_text(): (EVID/(name+'-operator-report.txt')).write_text(f.read_text())
    shutil.copyfile(EVID/'followup-control-actual.txt', EVID/(name+'-control.txt'))
    visible=capture(target) if not gone else '(endpoint removed)\n'
    (EVID/(name+'-viewport.txt')).write_text(visible)
    if history: (EVID/(name+'-history.txt')).write_text(capture(target,True))
    m=meta(mp)
    preservation={'worktree_retained':m.get('worktree')==str(wt),'branch':run(['git','-C',wt,'branch','--show-current']).stdout.strip(),'work':(wt/'unfinished.txt').read_text(),'gate':(wt/'gate-receipt.txt').read_text(),'mode':m.get('mode')}
    (EVID/(name+'-persisted-state.json')).write_text(json.dumps(preservation,indent=2))
    expected_rc=1 if gone else 0
    ok=p.returncode==expected_rc and expected in output and ('switched task=' not in output if 'relaunched task=' in expected or gone else True)
    ok=ok and preservation['worktree_retained'] and preservation['mode']=='local-only' and preservation['work']=='unfinished task work\n'
    rec=dict(name=name,result='pass' if ok else 'fail',live=True,exit_code=p.returncode,output=output,viewport=visible,oracle=expected,stimulus='Synthetic terminal bytes over the private PTY of real installed Codex; real failover/control/spawn/backend paths, no launch/screen test seam.')
    if unreadable:
        rec['seconds_after_backend_stopped']=bounded_elapsed
        rec['result']='pass' if ok and bounded_elapsed < 35 and 'relaunched task=' in output and 'switched task=' not in output else 'fail'
    if exhausted:
        rec['result']='pass' if ok and 'relaunched task=' in output and 'switched task=' not in output else 'fail'
    if route:
        rec['result']='pass' if ok and 'answer the prompt' not in output else 'fail'
        rec['protocol_line_over_240']=len(ident)+60+60+len('relaunched task= from= to= reason=api_error waiting=usage-limit')>240
    if history:
        rec['result']='pass' if ok and 'Finished working on the parser.' in capture(target,True) and not visible.strip() else 'fail'
    if fresh:
        record=LAB/'state'/(ident+'.provider-error')
        content=record.read_text() if record.exists() else '(missing)'
        (EVID/(name+'-replacement-record.txt')).write_text(content)
        rec['result']='pass' if ok and '\tbilling\t' in content else 'fail'
    records.append(rec)
    (EVID/'followup-results.json').write_text(json.dumps(records,indent=2))
    print(name,rec['result'],p.returncode,output.strip(),flush=True)
    tm('kill-window','-t',target,check=False)
    for pid,comm in codexes:
        try: os.kill(pid,signal.SIGCONT)
        except ProcessLookupError: pass
        if pid in stopped: stopped.remove(pid)

import http.server, threading
class Classifier(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body=self.rfile.read(int(self.headers.get('content-length','0'))).decode()
        with (EVID/'classifier-http.jsonl').open('a') as f: f.write(json.dumps({'path':self.path,'body':json.loads(body)})+'\n')
        reply=json.dumps({'answers':{'verdict':{'choice':'api_error','confidence':0.99}},'usage':{'input_tokens':1,'output_tokens':1}}).encode()
        self.send_response(200);self.send_header('Content-Type','application/json');self.send_header('Content-Length',str(len(reply)));self.end_headers();self.wfile.write(reply)
    def log_message(self,*args): pass
server=http.server.HTTPServer(('127.0.0.1',0),Classifier)
thread=threading.Thread(target=server.serve_forever)
thread.start()
classifier_base='http://127.0.0.1:'+str(server.server_port)
try:
    SCRATCH.mkdir()
    (SCRATCH/'user').mkdir()
    wrapper=SCRATCH/'capture-control'
    wrapper.write_text('#!/usr/bin/env bash\n'+str(ROOT / 'bin/fm-control.sh')+' "$@" > '+str(EVID / 'followup-control-actual.txt')+' 2>&1\nrc=$?\ncat '+str(EVID / 'followup-control-actual.txt')+'\nif [ "$rc" = 0 ] && [ -n "${LAB_CONTROL_POST_DELAY:-}" ]; then sleep "$LAB_CONTROL_POST_DELAY"; fi\nexit $rc\n')
    wrapper.chmod(0o700)
    run(['bash',ROOT/'bin/fm-lab-home.sh','create',LAB])
    (LAB/'config/backend').write_text('tmux\n')
    (LAB/'config/backlog-backend').write_text('manual\n')
    (LAB/'config/failover-order').write_text('codex\n')
    codexhome=SCRATCH/'codex';codexhome.mkdir()
    # Existing login is read through a symlink; the credential store is never modified.
    auth=pathlib.Path(os.environ.get('CODEX_HOME',str(pathlib.Path.home()/'.codex')))/'auth.json'
    if auth.exists(): (codexhome/'auth.json').symlink_to(auth)
    (codexhome/'config.toml').write_text('check_for_update_on_startup = false\n')
    run(['git','init','-b','main',SCRATCH/'project'])
    run(['git','-C',SCRATCH/'project','-c','commit.gpgsign=false','commit','--allow-empty','-m','Lab baseline'])
    tm('new-session','-d','-s','fm-lab','-n','anchor','-x','150','-y','40','-c',ROOT,'/bin/bash','--noprofile','--norc')
    scenario('blank-scrollback','','waiting=launch_screen',history=True)
    scenario('radio-usage-picker',"  ┃\n  ┃  You hit your weekly limit.\n  ┃\n  ┃  1 (○) Buy more credits  Purchase credits to keep using Grok Build\n  ┃  2 (○) Try Again         Resubmit the last prompt once you have usage again\n  ┃\n  ┃  ↑/↓ navigate · y copy                                      Enter:submit\n  ┃\n\n  Tab:next answer  │  Esc:scrollback  │  Shift+x:dismiss",'waiting=usage-limit')
    scenario('spinner-no-composer','✶ Cogitating… (2m 14s · ↓ 3.1k tokens · esc to interrupt)','waiting=launch_screen')
    scenario('watch-long-usage',"Ready.\n\n❯ \nYou've hit your usage limit. Continuing automatically at 5pm",'do not type into that usage-limit pane',route='watch')
    scenario('stall-long-usage',"Ready.\n\n❯ \nYou've hit your usage limit. Continuing automatically at 5pm",'do not type into that usage-limit pane',route='stall')
    scenario('fresh-refusal','Finished working.\n\n❯ ','switched task=lab-fresh-refusal',fresh=True)
    scenario('capture-unreadable','Loading…','launch=unverified',unreadable=True)
    scenario('budget-exhausted','Loading…','launch=unverified',exhausted=True)
finally:
    server.shutdown();server.server_close();thread.join()
    cleanup()
