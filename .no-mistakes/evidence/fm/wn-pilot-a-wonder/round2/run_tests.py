import os, pathlib, subprocess, json, time
R=pathlib.Path.cwd(); E=pathlib.Path(__file__).parent
results=[]
env=os.environ.copy()
for k in list(env):
 if k.startswith(('FM_','NO_MISTAKES_','ORCA_','REX_','TASKS_AXI_')) or k in ['TMUX','TMUX_PANE']: env.pop(k,None)
env['FM_TEST_QUEUE_REMOTE_DISABLE']='1'
for name in ['fm-failover.test.sh','fm-stall-watch.test.sh','fm-failover-relaunch.test.sh']:
 command=['bash','bin/fm-test-queue.sh','run','--label','failover-round2-'+name,'--','bash','tests/'+name]
 start=time.monotonic()
 with (E/(name+'.log')).open('w') as f: p=subprocess.run(command,env=env,stdout=f,stderr=subprocess.STDOUT)
 results.append(dict(command=command,exit_code=p.returncode,elapsed_seconds=time.monotonic()-start))
 (E/'test-results.json').write_text(json.dumps(results,indent=2))
 print(name,p.returncode,flush=True)
