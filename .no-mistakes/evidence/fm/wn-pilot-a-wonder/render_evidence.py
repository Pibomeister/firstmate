from pathlib import Path
import json,html
E=Path('~/.no-mistakes/evidence/01M8WC3MY6931FJHFQ8J6V4ADY')
rows=[]
for f in ['live-results.json','followup-results.json','budget-results.json','unreadable-results.json']:
    if (E/f).exists(): rows.extend(json.loads((E/f).read_text()))
parts=['''<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Failover Test evidence</title><style>
:root{color-scheme:light dark;--bg:#FAF9F5;--surface:#F0EEE6;--border:#E8E6DC;--text:#141413;--muted:#5E5D59;--accent:#D97757}@media(prefers-color-scheme:dark){:root{--bg:#1F1E1D;--surface:#262624;--border:#3D3D3A;--text:#FAF9F5;--muted:#B7B5A9}}*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--text);font:16px/1.6 system-ui,sans-serif}main{max-width:1080px;margin:auto;padding:32px 24px 64px}h1,h2{font-family:Georgia,serif;line-height:1.2}h1{font-size:36px}h2{font-size:25px}p{max-width:68ch}.context{color:var(--muted)}section{margin-top:48px;padding:24px;background:var(--surface);border:1px solid var(--border);border-radius:12px}pre{font:13px/1.55 ui-monospace,monospace;white-space:pre-wrap;overflow-wrap:anywhere;background:var(--bg);padding:16px;border:1px solid var(--border);border-radius:6px}.result{color:var(--accent);font-weight:650}summary{cursor:pointer}a{color:var(--accent)}</style><main><h1>Failover Test evidence</h1><p><strong>TL;DR.</strong> This report records the isolated Test phase for <code>fm/wn-pilot-a-wonder</code> at <code>b0b62693aa2335be30e190cf4c46767af8241ef8</code>. It shows the CLI status and operator messages produced by the running Firstmate scripts. The Test verdict is NO-GO because viewport observation did not return when the private backend stopped responding. No merge or deployment is performed here.</p><p class="context">The live runs use a marked disposable home, a private tmux server with a 150×40 terminal, and an installed Codex executable launched by the real control and spawn scripts. Its owned process is paused before synthetic terminal bytes are written over its private PTY. These runs prove local failover observation and reporting against synthetic inputs. They do not prove provider quota, actual provider refusal screens, or tenant behavior. The stall watcher uses its real HTTP client against a localhost classifier emulator.</p>''']
for r in rows:
    name=r['name']
    if name=='empty-history': continue
    parts.append('<section><h2>'+html.escape(name)+'</h2><p class="result">'+r['result'].upper()+' · local live execution · exit '+str(r['exit_code'])+'</p><p>Expected observable output: <code>'+html.escape(r['oracle'])+'</code></p><h3>Actual CLI output and persisted wake</h3><pre>'+html.escape(r['output'])+'</pre><details><summary>Captured visible viewport</summary><pre>'+html.escape(r['viewport'])+'</pre></details>')
    for suffix,label in [('-history.txt','Captured scrollback'),('-persisted-state.json','Retained work and gates'),('-replacement-record.txt','Replacement refusal record'),('-operator-report.txt','Stall watcher operator message'),('-wake-message.txt','Persisted watcher message')]:
        f=E/(name+suffix)
        if f.exists(): parts.append('<details><summary>'+label+'</summary><pre>'+html.escape(f.read_text())+'</pre></details>')
    parts.append('</section>')
parts.append('</main></html>')
(E/'failover-live-evidence.html').write_text(''.join(parts))
print('Rendered',len(rows),'local executions')
