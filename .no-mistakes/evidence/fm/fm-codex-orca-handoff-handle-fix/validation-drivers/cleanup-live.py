import json,os,signal,subprocess,time
from pathlib import Path
root=Path.cwd(); evidence=Path('~/.no-mistakes/evidence/01M8XKYE458MR5YXQFX73VAAFY')
table=subprocess.run(['ps','-axo','pid=,ppid=,comm='],capture_output=True,text=True,check=True).stdout
rows={}
for line in table.splitlines():
    parts=line.split(None,2)
    if len(parts)==3: rows[int(parts[0])]={'pid':int(parts[0]),'ppid':int(parts[1]),'comm':parts[2]}
owned=set(p for p in (40030,14404,40310) if p in rows)
while True:
    added={p for p,r in rows.items() if r['ppid'] in owned}
    if added<=owned: break
    owned |= added
report={'before':[rows[p] for p in sorted(owned)],'signalled':[]}
for p in (40030,14404,40310):
    if p not in owned: continue
    try: os.kill(p,signal.SIGTERM); report['signalled'].append({'pid':p,'signal':'TERM'})
    except ProcessLookupError: pass
def live():
    if not owned:return []
    out=subprocess.run(['ps','-p',','.join(map(str,owned)),'-o','pid=,stat='],capture_output=True,text=True).stdout
    return [int(x.split()[0]) for x in out.splitlines() if len(x.split())>1 and not x.split()[1].startswith('Z')]
end=time.monotonic()+15
while live() and time.monotonic()<end: time.sleep(.2)
for p in live():
    try: os.kill(p,signal.SIGKILL); report['signalled'].append({'pid':p,'signal':'KILL'})
    except ProcessLookupError: pass
end=time.monotonic()+5
while live() and time.monotonic()<end: time.sleep(.1)
report['remaining']=live()
(evidence/'live-process-cleanup.json').write_text(json.dumps(report,indent=2)+'\n')
print('run_owned_live_processes_remaining='+str(len(report['remaining'])))
raise SystemExit(bool(report['remaining']))
