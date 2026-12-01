import json, os, pathlib, shutil, subprocess, tempfile
ROOT=pathlib.Path.cwd()
EVIDENCE=pathlib.Path('/home/epicazo/.no-mistakes/evidence/01M8SB59QB6GD8Z5NQ4QW00PVX')
log=(EVIDENCE/'live-window-watcher.log').open('w',buffering=1)
homes=[]
def run(args,h=None,extra=None):
    env=os.environ.copy()
    for key in list(env):
        if key.startswith(('FM_','TASKS_AXI_')) or key in ('TMUX','TMUX_PANE'):
            env.pop(key)
    if h:
        env.update(FM_HOME=str(h),TMUX_TMPDIR=str(h/'tmux'))
    if extra:env.update(extra)
    log.write('\n$ '+' '.join(map(str,args))+'\n')
    p=subprocess.run(list(map(str,args)),cwd=ROOT,env=env,text=True,capture_output=True,timeout=65)
    log.write(p.stdout+p.stderr+f'[exit={p.returncode}]\n')
    assert p.returncode==0,p.stderr
    return p.stdout

def home():
    h=pathlib.Path(tempfile.mkdtemp(prefix='.fm-live-window-',dir=ROOT)); homes.append(h)
    run(['bin/fm-lab-home.sh','create',h])
    (h/'tmux').mkdir()
    (h/'data/backlog.md').write_text('# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n')
    (h/'config/backlog-backend').write_text('manual\n')
    (h/'config/pr-health-monitor').touch()
    (h/'config/supervision-host-off').touch()
    return h
try:
    h=home()
    url='https://github.com/astral-sh/ruff/pull/31150'
    (h/'state/recent.meta').write_text('kind=ship\npr='+url+'\n')
    (h/'state/recent.meta').chmod(0o600)
    run(['bin/fm-pr-health.sh','arm'],h)
    assert run(['bash',h/'state/pr-health.check.sh'],h)==''
    state=json.loads((h/'state/pr-health.json').read_text())
    assert state['prs'][url]['ready']==[],state
    (EVIDENCE/'recent-review-state.json').write_text(json.dumps(state,indent=2)+'\n')
    log.write('SCENARIO PASS: A recent approving review on old green checks restarts the 60-minute window and consumes no alert.\n')

    h=home()
    url='https://github.com/cli/cli/pull/13665'
    run(['bin/fm-contributions.sh','enroll','ship1',url],h)
    run(['bin/fm-pr-health.sh','arm'],h)
    out=run(['bin/fm-watch-checkpoint.sh','--seconds','25'],h,{'FM_POLL':'1','FM_SIGNAL_GRACE':'0','FM_CHECK_INTERVAL':'0','FM_HEARTBEAT':'999999'})
    queue=(h/'state/.wake-queue').read_text()
    log.write('\nPersisted wake queue:\n'+queue)
    rows=[row for row in queue.splitlines() if '\tcheck\t'+str(h/'state/pr-health.check.sh')+'\t' in row and ' merge-ready ' in row]
    assert len(rows)==1,(out,queue)
    (EVIDENCE/'watcher-wake-queue.tsv').write_text(queue)
    log.write('SCENARIO PASS: The actual watcher queues one merge-ready wake from the registered health check.\n')
finally:
    for h in homes: shutil.rmtree(h)
    log.write('\nAll disposable lab homes removed. No forge writes or merge commands executed.\n')
    log.close()
