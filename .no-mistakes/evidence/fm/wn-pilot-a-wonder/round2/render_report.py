from pathlib import Path
import json,html
E=Path(__file__).parent
rows=[]
for file in ['live-results.json','followup-results.json']:
 rows.extend(r for r in json.loads((E/file).read_text()) if r['name']!='capture-unreadable')
rows.extend(json.loads((E/'bounded-retry/followup-results.json').read_text()))
tests=json.loads((E/'test-results.json').read_text())
assert len(tests)==3, 'Await every required test file before rendering the verdict'
passed=all(r['result']=='pass' for r in rows) and all(t['exit_code']==0 for t in tests)
verdict='GO' if passed else 'NO-GO'
esc=html.escape
parts=['''<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Failover test evidence</title><style>
:root{color-scheme:light dark;--bg:#FAF9F5;--surface:#F0EEE6;--border:#E8E6DC;--text:#141413;--muted:#5E5D59;--accent:#D97757}@media(prefers-color-scheme:dark){:root{--bg:#1F1E1D;--surface:#262624;--border:#3D3D3A;--text:#FAF9F5;--muted:#B7B5A9}}*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--text);font:16px/1.6 system-ui,sans-serif}main{max-width:1080px;margin:auto;padding:32px 24px 64px}h1,h2{font-family:Georgia,serif;line-height:1.2}h1{font-size:36px}h2{font-size:25px}p{max-width:68ch}.context{color:var(--muted)}section{margin-top:48px;padding:24px;background:var(--surface);border:1px solid var(--border);border-radius:12px}pre{font:13px/1.55 ui-monospace,monospace;white-space:pre-wrap;overflow-wrap:anywhere;background:var(--bg);padding:16px;border:1px solid var(--border);border-radius:6px}.result{color:var(--accent);font-weight:650}summary{cursor:pointer}a{color:var(--accent)}</style><main><h1>Failover test evidence</h1>''']
parts.append('<p><strong>TL;DR.</strong> This report records the isolated Test phase for <code>fm/wn-pilot-a-wonder</code> at <code>9cb3e02392300f5091ba8526f2bd4fa40875291c</code>. The result is <strong>'+verdict+'</strong>. The transcripts below show actual CLI output and persisted operator messages. No decision is required in this report.</p>')
parts.append('<p class="context">The live runs execute Firstmate’s failover, control, spawn and terminal-backend paths in marked disposable homes. Installed Codex runs in private 150×40 tmux terminals. Its owned process is paused before synthetic screen bytes are sent over its PTY. These are local synthetic-input checks, not real provider-refusal or quota checks. The stall watcher uses its real HTTP client against a localhost classifier emulator. The two declined findings are outside this test repair scope.</p>')
for r in rows:
 name=r['name']
 source=E/'bounded-retry' if name=='capture-unreadable-retry' else E
 parts.append('<section><h2>'+esc(name)+'</h2><p class="result">'+r['result'].upper()+' · local live execution · exit '+str(r['exit_code'])+'</p><p>Expected observable output: <code>'+esc(r['oracle'])+'</code></p><h3>Actual CLI output and persisted wake</h3><pre>'+esc(r['output'])+'</pre><details><summary>Captured visible viewport</summary><pre>'+esc(r['viewport'])+'</pre></details>')
 if 'seconds_after_backend_stopped' in r: parts.append('<p>One run returned '+str(round(r['seconds_after_backend_stopped'],2))+' seconds after the private backend was paused. The configured settle window was 18 seconds; the driver allowed 35 seconds for observation and process cleanup.</p>')
 for suffix,label in [('-history.txt','Captured scrollback'),('-persisted-state.json','Retained work and gates'),('-replacement-record.txt','Replacement refusal record'),('-operator-report.txt','Stall watcher operator message'),('-wake-message.txt','Persisted watcher message')]:
  f=source/(name+suffix)
  if f.exists(): parts.append('<details><summary>'+label+'</summary><pre>'+esc(f.read_text())+'</pre></details>')
 parts.append('</section>')
parts.append('<section><h2>Observation setup correction</h2><p>The first paused-backend attempt observed the loading screen before the server was paused. It returned waiting=launch_screen within the bound. That attempt did not establish the no-successful-capture condition required for its unverified oracle. The controlled retry held the completed real control call, paused only the private server, and released control before observation. Its output and timing are shown above. The original attempt is retained in followup-results.json.</p></section>')
parts.append('<section><h2>Required targeted checks</h2>')
for t in tests: parts.append('<p><code>'+esc(' '.join(t['command']))+'</code> — exit '+str(t['exit_code'])+'</p>')
parts.append('</section></main></html>')
(E/'failover-live-evidence.html').write_text(''.join(parts))
print(verdict)
