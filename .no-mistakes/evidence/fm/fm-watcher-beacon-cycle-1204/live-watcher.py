#!/usr/bin/env python3
"""Real watcher/guard with synthetic lab records and paused filesystem reads.
Oracle: completed records refresh; blocked reads do not; guard uses 300s grace.
Only I/O latency and lab beacon age are injected. No watcher functions replaced.
"""
import json, os, pathlib, shutil, signal, subprocess, sys, time

ROOT = pathlib.Path.cwd()
EVIDENCE = pathlib.Path(__file__).parent
SCRATCH = ROOT / '.validation-watcher-beacon'
RESULTS = []
BASE_ENV = {k: v for k, v in os.environ.items() if not k.startswith(('FM_', 'TASKS_AXI_')) and k not in ('TMUX', 'TMUX_PANE', 'ORCA_TERMINAL_HANDLE', 'REX_SESSION', 'REX_BLOCK')}

def call(args, env, **kw):
    p = subprocess.run(args, env=env, text=True, capture_output=True, timeout=90, **kw)
    if p.returncode:
        raise RuntimeError(f'{args}: exit {p.returncode}: {p.stdout} {p.stderr}')
    return p.stdout

def write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)

def wait_for(predicate, proc, label, timeout=90):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if predicate(): return
        if proc.poll() is not None: raise RuntimeError(f'watcher exited {proc.returncode} before {label}')
        time.sleep(.03)
    raise RuntimeError(f'timeout: {label}')

def stop_group(proc):
    def members():
        rows = subprocess.check_output(['ps', '-axo', 'pid,pgid,stat,command'], text=True)
        return [r for r in rows.splitlines()[1:] if len(r.split()) >= 3 and r.split()[1] == str(proc.pid) and not r.split()[2].startswith('Z')]
    if members():
        try: os.killpg(proc.pid, signal.SIGTERM)
        except ProcessLookupError: pass
    try: proc.wait(timeout=15)
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        proc.wait(timeout=10)
    # Also stop/reap ordinary helpers left in this disposable process group.
    if members():
        try: os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError: pass
    live = members()
    if live: raise RuntimeError(f'live children remain: {live}')

READER = r'''#!/usr/bin/python3
import os, pathlib, time, json, fcntl
p = pathlib.Path(os.environ['FM_HOME'])
stage_file = p/'state/.watcher-stage'
stage = stage_file.read_text().strip().split('\t')[-1] if stage_file.exists() else ''
if stage == os.environ['PROBE_STAGE']:
    with (p/'probe-counter').open('a+') as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        f.seek(0); n = int(f.read() or '0') + 1
        f.seek(0); f.truncate(); f.write(str(n)); f.flush()
    if n <= int(os.environ['PROBE_LIMIT']):
        beat = p/'state/.last-watcher-beat'
        (p/f'entered-{n}.json').write_text(json.dumps({'n':n,'file':os.sys.argv[1], 'stage':stage,'beacon_age':time.time()-beat.stat().st_mtime}))
        end = time.monotonic() + 90
        while not (p/f'release-{n}').exists():
            if time.monotonic() > end: raise RuntimeError('I/O probe release timeout')
            time.sleep(.02)
s = os.stat(os.sys.argv[1])
print(f'weak:{s.st_dev}:{s.st_ino}')
'''

def scenario(kind, baseline=False):
    name = ('base-' if baseline else 'target-') + kind
    home = SCRATCH / name
    now = int(time.time()); opened = now - 8000
    env = BASE_ENV | {'FM_HOME':str(home), 'FM_ROOT_OVERRIDE':str(ROOT), 'FM_SUPERVISION_MODEL':'persistent', 'FM_HEARTBEAT_BIN':'true', 'FM_WATCH_ONCE':'1', 'FM_WATCH_NOW':str(now), 'FM_AWAY_DECISION_OVERDUE_SECS':'60', 'FM_WEDGE_ALARM_CHANNEL':'off'}
    call(['bash','bin/fm-lab-home.sh','create',str(home)],env)
    write(home/'state/home-summary.json', '{}\n')
    write(home/'identity-reader',READER); (home/'identity-reader').chmod(0o755)
    env['FM_STATUS_IDENTITY_READER'] = str(home/'identity-reader')
    env['PROBE_STAGE'] = 'stall-watch' if baseline else ('away-gate-council' if kind.startswith('council') else 'away-decision-age')
    limit = 5 if kind in ('age-main','council-main') else 4
    env['PROBE_LIMIT'] = str(limit)
    if kind != 'council-results':
        call(['bash','bin/fm-afk-contract.sh','enter','--words','isolated watcher validation'],env | {'FM_AFK_MODE':'away'})
    for task in 'abcd':
        write(home/f'state/{task}.meta','kind=ship\nproject=/synthetic/allowed\n')
        key = 'nm-r1-review' if kind.startswith('council') else 'api'
        text = f'needs-decision [at={opened}] [key={key}]: choose\n'
        if kind == 'council-main':
            findings = home/f'data/{task}/findings.txt'
            write(findings, 'F1 synthetic gate finding\n')
            text = f'needs-decision [at={opened}] [key={key}]: ask-user findings=F1 file={findings}\n'
        if kind in ('retry','council-results'): text += f'resolved [at={opened+1}] [key={key}]: answered\n'
        write(home/f'state/{task}.status', text)
        if kind == 'retry':
            with (home/'state/.away-decision-age-claims').open('a') as f: f.write(f'{task}\tapi\t{opened}\t1\tpage-pending\t{opened}\n')
        if kind == 'council-results':
            run = home/f'data/{task}/council'
            write(run/'exit','0\n')
            with (home/'state/.away-gate-council-claims').open('a') as f: f.write(f'{task}\t{key}\t{opened}\trunning\t{opened}\t{run}\n')
    if kind.startswith('council'):
        write(home/'roster.json','{}\n')
        write(home/'config/gate-council',f'roster={home}/roster.json\nprojects=allowed\nak=/usr/bin/true\nafter-secs=60\n')
        env['FM_AWAY_DECISION_OVERDUE_SECS'] = '999999999'
    # Use the real queue writer. This is an owed event, present before the cycle.
    call(['bash','-c','. "$1/bin/fm-wake-lib.sh"; fm_wake_append check validation-owed "check: validation owed event"','_',str(ROOT)], env)
    owed = (home/'state/.wake-queue').read_bytes()
    watcher = 'bin/.validation-watch-base.sh' if baseline else 'bin/fm-watch.sh'
    observations = []
    proc = None
    try:
        with (EVIDENCE/f'{name}.stdout').open('w') as out, (EVIDENCE/f'{name}.stderr').open('w') as err:
            proc = subprocess.Popen(['bash',watcher], env=env, stdout=out, stderr=err, start_new_session=True)
            for n in range(1, limit+1):
                entry = home/f'entered-{n}.json'
                wait_for(entry.exists, proc, f'{name} read {n}')
                row = json.loads(entry.read_text())
                # Guard emits warnings on stderr; retain both channels below.
                guard = subprocess.run(['bash','bin/fm-guard.sh'],env=env,text=True,capture_output=True,timeout=90)
                row['guard_fresh'] = guard.stdout + guard.stderr
                assert guard.returncode == 0
                if not baseline:
                    assert row['beacon_age'] < 300, row
                    assert 'WATCHER DOWN' not in row['guard_fresh'], row
                elif n > 1:
                    assert row['beacon_age'] >= 300, row
                if n == 1 and not baseline:
                    lock_before = (home/'state/.watch.lock/pid').read_text()
                    dupe_env = env.copy(); dupe_env.pop('FM_STATUS_IDENTITY_READER')
                    duplicate = subprocess.run(['bash',watcher],env=dupe_env,text=True,capture_output=True,timeout=90)
                    row['duplicate'] = {'exit':duplicate.returncode,'output':duplicate.stdout+duplicate.stderr,'owner':lock_before.strip()}
                    assert (home/'state/.watch.lock/pid').read_text() == lock_before
                beat = home/'state/.last-watcher-beat'
                old = time.time()-400
                os.utime(beat,(old,old))
                frozen = beat.stat().st_mtime_ns
                time.sleep(1.1)
                assert beat.stat().st_mtime_ns == frozen, 'blocked read emitted a beat'
                guard = subprocess.run(['bash','bin/fm-guard.sh'],env=env,text=True,capture_output=True,timeout=90)
                row['guard_blocked'] = guard.stdout+guard.stderr
                assert guard.returncode == 0 and ('WATCHER DOWN' in row['guard_blocked'] or 'watcher still down' in row['guard_blocked']), row
                assert env['PROBE_STAGE'] in row['guard_blocked'], row
                row['blocked_beacon_age'] = time.time()-beat.stat().st_mtime
                observations.append(row)
                (home/f'release-{n}').touch()
            rc = proc.wait(timeout=120)
            assert rc == 0, f'{name}: watcher exit {rc}'
        assert owed in (home/'state/.wake-queue').read_bytes(), 'owed queue row lost or rewritten'
        if kind == 'retry': assert (home/'state/.away-decision-age-claims').read_text().count('\n') == 4
        if kind == 'council-results': assert (home/'state/.away-gate-council-claims').read_text().count('\tgate-closed\t') == 4
        if kind == 'council-main':
            exitfile = home/f'data/a/gate-council-nm-r1-review-{opened}/exit'
            wait_for(exitfile.exists, type('P',(),{'poll':lambda self:None})(), 'disposable council command exit')
            assert exitfile.read_text().strip() == '0'
        for filename in ('.away-decision-age-claims','.away-gate-council-claims','.wake-queue'):
            if (home/'state'/filename).exists(): shutil.copyfile(home/'state'/filename,EVIDENCE/f'{name}{filename}.txt')
        RESULTS.append({'name':name,'result':'counterfactual-reproduced' if baseline else 'pass','watcher_exit':rc,'observations':observations,'owed_event_preserved':True})
        print(f'{name}: {RESULTS[-1]["result"]}; {len(observations)} real I/O boundaries; watcher exit={rc}', flush=True)
    finally:
        if proc is not None: stop_group(proc)
        (EVIDENCE/f'{name}-observations.json').write_text(json.dumps(observations,indent=2))
        shutil.rmtree(home)

if __name__ == '__main__':
    try:
        for kind in ('age-main','retry','council-results','council-main'): scenario(kind)
        for kind in ('age-main','retry'): scenario(kind, baseline=True)
    finally:
        (EVIDENCE/'live-results.json').write_text(json.dumps(RESULTS,indent=2))
