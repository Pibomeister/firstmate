import json, os, pathlib, shutil, subprocess, tempfile
root=pathlib.Path.cwd()
evidence=pathlib.Path('/home/epicazo/.no-mistakes/evidence/01M8SB59QB6GD8Z5NQ4QW00PVX')
url='https://github.com/cli/cli/pull/13665'
head=json.loads((evidence/'public-green-pr.json').read_text())['headRefOid']
h=pathlib.Path(tempfile.mkdtemp(prefix='.fm-live-history-',dir=root))
log=(evidence/'live-persisted-history.log').open('w',buffering=1)
env=os.environ.copy()
for key in list(env):
    if key.startswith(('FM_','TASKS_AXI_')) or key in ('TMUX','TMUX_PANE'):env.pop(key)
env['FM_HOME']=str(h)
def run(args):
    log.write('\n$ '+' '.join(map(str,args))+'\n')
    p=subprocess.run(list(map(str,args)),cwd=root,env=env,text=True,capture_output=True,timeout=40)
    log.write(p.stdout+p.stderr+f'[exit={p.returncode}]\n')
    assert p.returncode==0,p.stderr
    return p.stdout
try:
    run(['bin/fm-lab-home.sh','create',h])
    (h/'data/backlog.md').write_text('# Backlog\n\n## Queued\n')
    (h/'config/backlog-backend').write_text('manual\n')
    (h/'config/pr-health-monitor').touch()
    (h/'state/ship1.meta').write_text('kind=ship\npr='+url+'\n')
    (h/'state/ship1.meta').chmod(0o600)
    run(['bin/fm-pr-health.sh','arm'])
    health=h/'state/pr-health.json'
    old='0'*40
    initial={'schema':'fm-pr-health.v1','prs':{url:{'conflicts':[],'checks':[],'ready':[old]}},'branches':{},'ownership_error':False}
    health.write_text(json.dumps(initial)); health.chmod(0o600)
    log.write('Setup: persisted public fingerprint contract has a synthetic previously alerted head '+old+'; current GitHub head is read live.\n')
    out=run(['bash',h/'state/pr-health.check.sh'])
    assert ' merge-ready ' in out and '--expected-head '+head in out,out
    assert json.loads(health.read_text())['prs'][url]['ready']==[old,head]
    assert run(['bash',h/'state/pr-health.check.sh'])==''
    log.write('SCENARIO PASS: A previous-head fingerprint does not suppress the current live head; the current head then deduplicates.\n')
    health.write_text(json.dumps({'schema':'fm-pr-health.v1','prs':{url:{'conflicts':[],'checks':[]}},'branches':{},'ownership_error':False}))
    out=run(['bash',h/'state/pr-health.check.sh'])
    assert ' merge-ready ' in out and 'unreadable fingerprint' not in out,out
    log.write('SCENARIO PASS: A legacy fingerprint without ready history remains readable and alerts for the live PR.\n')
    health.write_text('{"schema":"fm-pr-health.v1","prs":{'+json.dumps(url)+':{"conflicts":[],"checks":[],"ready":false}},"branches":{}}')
    out=run(['bash',h/'state/pr-health.check.sh'])
    assert 'unreadable fingerprint record replaced' in out and ' merge-ready ' in out,out
    assert run(['bash',h/'state/pr-health.check.sh'])==''
    (evidence/'recovered-fingerprint-state.json').write_text(health.read_text())
    log.write('SCENARIO PASS: An invalid fingerprint produces an explicit recovery notice, alerts the actual overdue PR, and then deduplicates.\n')
finally:
    shutil.rmtree(h)
    log.write('Disposable history lab removed.\n');log.close()
