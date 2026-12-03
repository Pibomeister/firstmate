import subprocess,pathlib,os,json,time,signal
R=pathlib.Path.cwd();E=pathlib.Path('~/.no-mistakes/evidence/01M8WZ5YQBXYYE1Z0JNG3B3TYX');env=os.environ.copy();env['TMPDIR']=str(R/'.validation/tmp');records=[]
checks=[('fm-watcher-lock','test_watch_identity_transient_empty_recovers'),('fm-watcher-lock','test_watch_identity_all_empty_fails_without_empty_record'),('fm-watcher-lock','test_stop_tree_preserves_verified_identity'),('fm-watcher-lock','test_stop_tree_stops_verified_descendants'),('fm-watch-arm','test_arm_replaces_live_watcher_with_empty_identity'),('fm-watch-arm','test_arm_empty_identity_recovery_modes'),('fm-watch-arm','test_arm_empty_identity_proof_refusals'),('fm-watch-arm','test_arm_preserves_identity_published_during_recovery'),('fm-watch-arm','test_arm_preserves_successor_after_marker_publication'),('fm-watch-arm','test_arm_recovers_effective_home_state_defaults'),('fm-watch-arm','test_arm_stop_refusal_is_bounded'),('fm-watch-arm','test_arm_refuses_unrelated_pid_with_empty_identity'),('fm-watch-arm','test_arm_ps_empty_identity_recovery')]
for suite,selector in checks:
 name=selector+'.log';cmd=['bash','tests/'+suite+'.test.sh',selector];start=time.monotonic()
 with open(E/name,'w') as f:
  f.write('$ '+' '.join(cmd)+'\n');f.flush();p=subprocess.Popen(cmd,env=env,stdout=f,stderr=subprocess.STDOUT,start_new_session=True)
  try:rc=p.wait(timeout=420)
  except subprocess.TimeoutExpired:
   os.killpg(p.pid,signal.SIGTERM)
   try:p.wait(timeout=30)
   except subprocess.TimeoutExpired:os.killpg(p.pid,signal.SIGKILL);p.wait()
   rc=124
  f.write(f'\nexit={rc}\n')
 records.append(dict(command=' '.join(cmd),exit=rc,seconds=round(time.monotonic()-start,1),log=name));(E/'focused-results.json').write_text(json.dumps(records,indent=2)+'\n');print(records[-1],flush=True)
 if rc:break
