import os, pathlib, subprocess, time, json, signal, shutil, sys, html
ROOT=pathlib.Path('{run-worktree}')
EVID=pathlib.Path('~/.no-mistakes/evidence/01M8WC3MY6931FJHFQ8J6V4ADY/round2')
SCRATCH=ROOT/'.validation-round2-live'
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
    (EVID/'live-cleanup.txt').write_text(f'lab teardown exit={out.returncode}\n{out.stdout}')
    if out.returncode: raise RuntimeError(out.stdout)
    for base, dirs, files in os.walk(SCRATCH, followlinks=False):
        os.chmod(base,0o700)
    shutil.rmtree(SCRATCH)


def scenario(name,frame,expected,history=False,gone=False):
    ident='lab-'+name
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
    mp.write_text(f'window={target}\nendpoint_task_id={ident}\nworktree={wt}\nproject={SCRATCH / "project"}\nharness=grok\nkind=ship\nmode=local-only\nyolo=off\ntasktmp={SCRATCH / (ident+"-tasktmp")}\nmodel=default\neffort=default\nspawn_gen=s1.{ident}\nbranch=fm/{ident}\n')
    (LAB/'state'/f'{ident}.status').write_text('working: unfinished isolated lab task\n')
    env=ENV.copy()
    socket=tm('display-message','-p','-t',target,'#{socket_path}').stdout.strip()
    serverpid=tm('display-message','-p','-t',target,'#{pid}').stdout.strip()
    env.update(FM_CONTROL_BIN=str(SCRATCH/'capture-control'),FM_HOME=str(LAB),TMUX=socket+','+serverpid+',0',CODEX_HOME=str(SCRATCH/'codex'),FM_SPAWN_NO_GUARD='1',FM_CONTROL_POLL='0.2',FM_CONTROL_LAUNCH_WAIT='30',FM_FAILOVER_RELAUNCH_TIMEOUT='180',FM_FAILOVER_SETTLE_SECS='18',FM_FAILOVER_SETTLE_POLL='1',FM_FAILOVER_QUOTA_SECONDS='2')
    outpath=EVID/(name+'-failover.txt')
    with outpath.open('w') as out:
        p=subprocess.Popen(['bash',str(ROOT/'bin/fm-failover.sh'),'worker',ident,'--reason','rate_limit'],cwd=ROOT,env=env,stdout=out,stderr=subprocess.STDOUT)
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
        if gone:
            tm('kill-window','-t',target)
        p.wait(timeout=120)
    output=outpath.read_text()
    shutil.copyfile(EVID/'control-actual.txt', EVID/(name+'-control.txt'))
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
    records.append(rec)
    (EVID/'live-results.json').write_text(json.dumps(records,indent=2))
    print(name,rec['result'],p.returncode,output.strip(),flush=True)
    tm('kill-window','-t',target,check=False)
    for pid,comm in codexes:
        try: os.kill(pid,signal.SIGCONT)
        except ProcessLookupError: pass
        if pid in stopped: stopped.remove(pid)

try:
    SCRATCH.mkdir()
    (SCRATCH/'user').mkdir()
    wrapper=SCRATCH/'capture-control'
    wrapper.write_text('#!/usr/bin/env bash\n'+str(ROOT / 'bin/fm-control.sh')+' "$@" > '+str(EVID / 'control-actual.txt')+' 2>&1\nrc=$?\ncat '+str(EVID / 'control-actual.txt')+'\nexit $rc\n')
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
    scenario('empty-history','','relaunched task=lab-empty-history from=grok to=codex reason=rate_limit waiting=launch_screen',history=True)
    scenario('auto-wait',"Read the brief.\n\n❯ \nYou've hit your usage limit. Continuing automatically at 5pm",'waiting=usage-limit')
    scenario('spinner','• Working (6s • esc to interrupt)\n\n❯ ','waiting=launch_screen')
    scenario('prose-ready','Finished working on the parser.\nThe spinner glyph ⠋ is transcript content.\n\n❯ ','switched task=lab-prose-ready')
    scenario('usage-picker',"You've hit your usage limit.\n\n❯ 1. Stop and wait for limit to reset\n  2. Switch to extra usage\n\nEnter to confirm · Esc to cancel",'waiting=usage-limit')
    scenario('trust','› 1. Trust and continue\n  2. Quit\n\nenter continue · esc back','waiting=trust')
    scenario('gone','Loading…','rc=launch_gone',gone=True)
finally:
    cleanup()
