#!/usr/bin/env python3
"""Real watcher: a slow local page, repeated cycles, and a durable captain hold."""
import importlib.util, pathlib, os, subprocess, json, time, shutil
spec = importlib.util.spec_from_file_location('driver', pathlib.Path(__file__).with_name('live-watcher.py'))
d = importlib.util.module_from_spec(spec); spec.loader.exec_module(d)
home = d.SCRATCH/'preservation'
env = d.BASE_ENV | {'FM_HOME':str(home),'FM_ROOT_OVERRIDE':str(d.ROOT),'FM_SUPERVISION_MODEL':'persistent','FM_HEARTBEAT_BIN':'true','FM_WATCH_ONCE':'1','FM_AWAY_DECISION_OVERDUE_SECS':'60'}
d.call(['bash','bin/fm-lab-home.sh','create',str(home)],env)
d.write(home/'state/home-summary.json','{}\n')
d.write(home/'.tasks.toml','backend = "markdown"\n[markdown]\npath = "data/backlog.md"\narchive = "data/archive.md"\n')
now = int(time.time())
for task, opened in [('held',now-8000),('free',now-7000)]:
    d.write(home/f'state/{task}.meta','kind=ship\nproject=/synthetic/allowed\n')
    d.write(home/f'state/{task}.status',f'needs-decision [at={opened}] [key=approval]: choose\n')
d.call(['bash','bin/fm-afk-contract.sh','enter','--words','isolated page validation'],env|{'FM_AFK_MODE':'away'})
hold = d.call(['bash','bin/fm-captain-hold.sh','hold','held','--title','Synthetic held work','--reason','waiting for owner decision'],env)
backlog_before = (home/'data/backlog.md').read_bytes()
d.write(home/'page-channel', '#!/bin/bash\nprintf "page accepted\\n" >> "$FM_HOME/pages"\ntouch "$FM_HOME/page-started"\nwhile [ ! -f "$FM_HOME/page-release" ]; do sleep 0.1; done\n')
(home/'page-channel').chmod(0o755)
env['FM_WEDGE_ALARM_CHANNEL'] = f'command:{home}/page-channel'
result = {'hold_output':hold}
proc = None
try:
    with (d.EVIDENCE/'preservation.stdout').open('w') as out, (d.EVIDENCE/'preservation.stderr').open('w') as err:
        proc = subprocess.Popen(['bash','bin/fm-watch.sh'],env=env,stdout=out,stderr=err,start_new_session=True)
        d.wait_for((home/'page-started').exists,proc,'local page starts')
        beat = home/'state/.last-watcher-beat'
        old=time.time()-400; os.utime(beat,(old,old)); frozen=beat.stat().st_mtime_ns
        time.sleep(1.1)
        assert beat.stat().st_mtime_ns==frozen, 'in-flight page refreshed beacon'
        guard = subprocess.run(['bash','bin/fm-guard.sh'],env=env,text=True,capture_output=True,timeout=90)
        result['blocked_page_guard']=guard.stdout+guard.stderr
        assert guard.returncode==0 and 'WATCHER DOWN' in result['blocked_page_guard'] and 'away-decision-age' in result['blocked_page_guard']
        (home/'page-release').touch()
        result['watcher_exit']=proc.wait(timeout=120)
        assert result['watcher_exit']==0
    d.stop_group(proc); proc=None
    claims=(home/'state/.away-decision-age-claims').read_text()
    assert '\tpage-sent\t' in claims and claims.startswith('free\t'),claims
    assert not any(row.startswith('held\t') for row in claims.splitlines()),claims
    # Another real watcher cycle must retain ownership of the same page episode.
    with (d.EVIDENCE/'preservation-repeat.stdout').open('w') as out, (d.EVIDENCE/'preservation-repeat.stderr').open('w') as err:
        proc=subprocess.Popen(['bash','bin/fm-watch.sh'],env=env,stdout=out,stderr=err,start_new_session=True)
        result['repeat_exit']=proc.wait(timeout=120)
        assert result['repeat_exit']==0
    assert (home/'pages').read_text()=='page accepted\n', 'duplicate page'
    assert (home/'data/backlog.md').read_bytes()==backlog_before, 'captain hold mutated'
    result |= {'result':'pass','claims':claims,'channel_output':(home/'pages').read_text(),'captain_hold_unchanged':True,'repeat_did_not_page':True}
    shutil.copyfile(home/'data/backlog.md',d.EVIDENCE/'preservation-backlog.md')
    print(json.dumps(result,indent=2))
finally:
    if proc is not None: d.stop_group(proc)
    (d.EVIDENCE/'preservation-result.json').write_text(json.dumps(result,indent=2))
    shutil.rmtree(home)
