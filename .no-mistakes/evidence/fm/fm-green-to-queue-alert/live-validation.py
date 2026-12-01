import json, os, pathlib, shutil, subprocess, tempfile, time
ROOT = pathlib.Path.cwd()
EVIDENCE = pathlib.Path('/home/epicazo/.no-mistakes/evidence/01M8SB59QB6GD8Z5NQ4QW00PVX')
READY = 'https://github.com/cli/cli/pull/13665'
HEAD = json.loads((EVIDENCE / 'public-green-pr.json').read_text())['headRefOid']
log = (EVIDENCE / 'live-cli-transcript.log').open('w', buffering=1)
results = []
homes = []
def run(args, home=None, expect=0, extra=None):
    env = os.environ.copy()
    for key in list(env):
        if key.startswith('FM_') or key.startswith('TASKS_AXI_') or key in ('TMUX','TMUX_PANE'):
            env.pop(key)
    if home:
        env['FM_HOME'] = str(home)
    if extra: env.update(extra)
    log.write('\n$ ' + ' '.join(map(str,args)) + (' [isolated lab]' if home else '') + '\n')
    p = subprocess.run(list(map(str,args)), cwd=ROOT, env=env, text=True, capture_output=True, timeout=70)
    log.write(p.stdout + p.stderr + f'[exit={p.returncode}]\n')
    if expect is not None: assert p.returncode == expect, p.stderr
    return p.stdout

def home(name, owners, enabled=True):
    h = pathlib.Path(tempfile.mkdtemp(prefix='.fm-live-'+name+'-', dir=ROOT)); homes.append(h)
    run(['bin/fm-lab-home.sh','create',h])
    (h/'data/backlog.md').write_text('# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n')
    (h/'config/backlog-backend').write_text('manual\n')
    for task,url in owners.items():
        meta = h/'state'/f'{task}.meta'
        meta.write_text(f'kind=ship\npr={url}\n'); meta.chmod(0o600)
    if enabled:
        (h/'config/pr-health-monitor').touch()
        run(['bin/fm-pr-health.sh','arm'],h)
    return h

def poll(h): return run(['bash',h/'state/pr-health.check.sh'],h)
def snapshot(h,name):
    state=json.loads((h/'state/pr-health.json').read_text())
    (EVIDENCE/(name+'-state.json')).write_text(json.dumps(state,indent=2)+'\n')
    return state

def passed(name):
    results.append({'name':name,'result':'pass','live':True})
    log.write('SCENARIO PASS: '+name+'\n')
try:
    h=home('ready',{'ship2':READY,'ship1':READY})
    out=poll(h)
    assert out.count(' merge-ready ') == 1, out
    assert f'bin/fm-pr-merge.sh ship1 {READY} --expected-head {HEAD}' in out, out
    assert 'past the 60m window' in out and '(task ship1, ship2)' in out, out
    assert snapshot(h,'ready')['prs'][READY]['ready'] == [HEAD]
    assert poll(h) == ''
    passed('An overdue approved green PR alerts once with its exact head and sorted owners; a fresh CLI process does not repeat it')

    h=home('surviving-owner',{'ship2':READY,'ship1':READY})
    run(['bin/fm-contributions.sh','enroll','ship1',READY],h)
    run(['bin/fm-contributions.sh','enroll','ship2',READY],h)
    (h/'state/ship1.meta').unlink()
    out=poll(h)
    assert f'bin/fm-pr-merge.sh ship2 {READY} --expected-head {HEAD}' in out and '(task ship1, ship2)' in out, out
    snapshot(h,'surviving-owner')
    assert poll(h) == ''
    passed('After the first owner is removed, an overdue PR names the surviving owner and retains every owner in its suffix')

    h=home('no-owner',{'ship1':READY})
    run(['bin/fm-contributions.sh','enroll','ship1',READY],h)
    (h/'state/ship1.meta').unlink()
    out=poll(h)
    assert ' merge-ready ' in out and f'no live owning task exists; a task record with pr={READY} must exist before bin/fm-pr-merge.sh can merge it' in out, out
    assert '--expected-head' not in out and '(task ship1)' in out, out
    assert poll(h) == ''
    snapshot(h,'no-owner')
    passed('After every owner is removed, the overdue PR still alerts once and explains the required task record')

    guards={'required':'https://github.com/cli/cli/pull/15193','changes':'https://github.com/cli/cli/pull/13899','draft':'https://github.com/cli/cli/pull/14044','empty':'https://github.com/cli/cli/pull/15192','conflict':'https://github.com/cli/cli/pull/15108','failure':'https://github.com/cli/cli/pull/14927'}
    h=home('blockers',guards)
    out=poll(h)
    assert ' merge-ready ' not in out, out
    assert 'conflicts with its base' in out and 'has failing' in out, out
    state=snapshot(h,'blockers')
    assert all(not fp['ready'] for fp in state['prs'].values()), state
    assert len(state['prs']) == len(guards), state
    assert poll(h) == ''
    passed('Drafts, missing checks, required or requested reviews, conflicts and failures cannot consume a merge-ready alert; conflict and failure notifications still work')

    h=home('disabled',{'ship1':READY},False)
    before=sorted(p.name for p in (h/'state').iterdir())
    assert run(['bin/fm-pr-health.sh','poll'],h) == ''
    assert sorted(p.name for p in (h/'state').iterdir()) == before
    passed('With the monitor opt-in absent, polling stays silent and creates no health record')
finally:
    for h in homes:
        shutil.rmtree(h)
    log.write('\nAll disposable lab homes removed. No forge writes or merge commands were executed.\n')
    (EVIDENCE/'live-results.json').write_text(json.dumps(results,indent=2)+'\n')
    log.close()
