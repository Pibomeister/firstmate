import os, pathlib, shutil, subprocess, tempfile

ROOT = pathlib.Path.cwd()
EVIDENCE = pathlib.Path('/home/epicazo/.no-mistakes/evidence/01M8SC9FV0V824KYTS25DHZ226')
OPENING = 'If your diagnosis split the reported bug'
DONE = 'Then append `done [at=<epoch>]: PR {url}'
REPORT = []
DOCS = []
ENV = os.environ.copy()
for key in ('FM_HOME', 'FM_ROOT_OVERRIDE', 'FM_STATE_OVERRIDE', 'FM_DATA_OVERRIDE', 'FM_CONFIG_OVERRIDE', 'FM_PROJECTS_OVERRIDE', 'TASKS_AXI_FILE', 'TASKS_AXI_BACKEND', 'FM_GATE_REFUSE_BYPASS', 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR'):
    ENV.pop(key, None)
ENV.update(GIT_CONFIG_GLOBAL='/dev/null', GIT_CONFIG_NOSYSTEM='1')

def command(args, home):
    env = dict(ENV, FM_HOME=str(home))
    p = subprocess.run(args, cwd=ROOT, env=env, text=True, capture_output=True, timeout=60)
    REPORT.append('$ FM_HOME=<disposable-home> ' + ' '.join(args) + '\n' + p.stdout + p.stderr + f'exit={p.returncode}\n')
    assert p.returncode == 0, REPORT[-1]

def check(text, kind):
    if kind == 'absent':
        assert OPENING not in text and 'split from <original url>' not in text
        return
    assert text.count(OPENING) == 1
    start = text.index(OPENING)
    done = text.index(DONE, start)
    block = text[start:done]
    assert 'earlier open PR for the same report' in block
    assert 'one named in your instructions or one you met while diagnosing' in block
    assert 'no forge search is required' in block
    assert 'immediately before your ready `done:` line or your draft-hold `paused:` line' in block
    if kind == 'manual':
        assert 'Never post a comment or review' in text
        assert 'Do not close it or comment on it: link it through your own PR body instead' in block
        assert "naming the original's full URL and which defect each PR fixes" in block
        assert '`note [at=<epoch>]: split from <original url> linked`' in block
        assert 'Otherwise link the two' not in block
        assert 'closed|linked' not in block
    else:
        assert 'only when your PR fully replaces it and it is this task\'s own PR or the PR this task was dispatched to carry' in block
        assert 'Otherwise link the two: comment on the original naming your PR and which defect each PR fixes, and comment on your PR naming the original.' in block
        assert '`note [at=<epoch>]: split from <original url> closed|linked`' in block
    assert 'If you deliberately keep the PR a draft' in text[done:]

cases = [
    ('direct-github', ['--mode', 'direct-PR'], 'standard'),
    ('direct-forgejo', ['--mode', 'direct-PR', '--forge', 'forgejo'], 'standard'),
    ('pipeline-github', ['--mode', 'no-mistakes'], 'standard'),
    ('pipeline-forgejo', ['--mode', 'no-mistakes', '--forge', 'forgejo'], 'standard'),
    ('manual', ['--mode', 'no-mistakes', '--pr', 'manual'], 'manual'),
    ('local-only', ['--mode', 'local-only'], 'absent'),
    ('direct-gerrit', ['--mode', 'direct-PR', '--forge', 'gerrit'], 'absent'),
    ('pipeline-gerrit', ['--mode', 'no-mistakes', '--forge', 'gerrit'], 'absent'),
    ('external', ['--mode', 'direct-PR', '--forge', 'external'], 'absent'),
    ('scout', ['--scout'], 'absent'),
]
try:
    with tempfile.TemporaryDirectory(prefix='.split-dod-live-', dir=ROOT) as temp:
        fixture = pathlib.Path(temp)
        home = fixture / 'home'
        for part in ('data', 'state', 'config'):
            (home / part).mkdir(parents=True, exist_ok=True)
        (home / 'config/external-review.md').write_text('Publish through the configured external review tool.\n')
        for name, args, kind in cases:
            command(['bash', 'bin/fm-brief.sh', name, 'disposable-project', *args], home)
            text = (home / 'data' / name / 'brief.md').read_text()
            check(text, kind)
            DOCS.append(f'# Generated brief: {name}\n\n' + text)
            REPORT.append(f'PASS {name}: emitted contract {kind}; rule occurrences={text.count(OPENING)}\n')

        for name, mode, forge, pr, kind in [
            ('promote-direct', 'direct-PR', 'none', 'auto', 'standard'),
            ('promote-pipeline', 'no-mistakes', 'none', 'auto', 'standard'),
            ('promote-forgejo', 'no-mistakes', 'forgejo', 'auto', 'standard'),
            ('promote-manual', 'no-mistakes', 'none', 'manual', 'manual'),
            ('promote-local', 'local-only', 'none', 'auto', 'absent'),
        ]:
            command(['bash', 'bin/fm-brief.sh', name, 'disposable-project', '--scout'], home)
            brief = home / 'data' / name / 'brief.md'
            brief.write_text(brief.read_text().replace('{TASK}', 'Fix the split diagnosis report.').replace('{FIRSTMATE_SPEC}', 'Keep each defect and its PR identified.'))
            project = fixture / 'disposable-project'
            if not project.exists():
                command(['git', 'init', '-q', str(project)], home)
            work = fixture / (name + '-work')
            work.mkdir()
            tokens = [mode] + ([f'forge={forge}'] if forge != 'none' else []) + ([f'pr={pr}'] if pr != 'auto' else [])
            (home / 'data/projects.md').write_text('- disposable-project [' + ' '.join(tokens) + '] - disposable test project\n')
            meta = home / 'state' / (name + '.meta')
            meta.write_text(f'window=fm-{name}\nkind=scout\nworktree={work}\nproject={project}\n')
            command(['bash', 'bin/fm-promote.sh', name, '--mode', mode, '--yolo', 'off'], home)
            text = (home / 'data' / name / 'ship-instructions.md').read_text()
            check(text, kind)
            assert 'kind=ship' in meta.read_text()
            check(brief.read_text(), kind)
            assert text[text.index('# Current delivery mode contract'):] in brief.read_text(), 'promotion did not persist the delivered contract in the brief'
            DOCS.append(f'# Generated promotion instructions: {name}\n\n' + text)
            REPORT.append(f'PASS {name}: emitted and persisted contract {kind}; rule occurrences={text.count(OPENING)}\n')
        REPORT.append('Disposable homes and project records removed on context exit.\n')
finally:
    (EVIDENCE / 'split-contract-cli.log').write_text('\n'.join(REPORT))
    (EVIDENCE / 'generated-worker-contracts.md').write_text('\n\n'.join(DOCS))
print('\n'.join(line for line in REPORT if line.startswith('PASS') or line.startswith('Disposable')))
