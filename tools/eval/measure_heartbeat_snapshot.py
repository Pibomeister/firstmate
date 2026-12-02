#!/usr/bin/env python3
"""
Hermetic measurement harness for the `fleet-heartbeat-snapshot-overhead` ce-optimize spec.

Measures CPU seconds and wall-clock seconds of:
  - bin/fm-heartbeat.sh --write (primary & required objectives)
  - bin/fm-fleet-snapshot.sh --json (diagnostic)
  - bin/fm-crew-state.sh <id> (diagnostic)

Runs completely inside an isolated /tmp directory with synthetic git worktrees,
backlog, status logs, transcripts, and deterministic stub CLIs (tmux, no-mistakes,
quota-axi) so host Firstmate daemons, heartbeats, and terminals are never touched.
"""

from __future__ import annotations

import argparse
import json
import os
import resource
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any


FIXED_NOW = "2026-12-01T12:00:00Z"
FIXED_EPOCH = 1796126400  # 2026-12-01T12:00:00Z
SPAWN_EPOCH = FIXED_EPOCH - 1800  # 30 minutes before observation


def write_executable(path: Path, content: str) -> None:
    path.write_text(content, encoding="utf-8", newline="\n")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def run_timed(cmd: list[str], env: dict[str, str], cwd: Path, timeout: int = 120) -> tuple[int, str, str, float, float]:
    """Run subprocess and return (rc, stdout, stderr, wall_s, cpu_s)."""
    r0 = resource.getrusage(resource.RUSAGE_CHILDREN)
    t0 = time.monotonic()
    p = subprocess.run(cmd, env=env, cwd=str(cwd), capture_output=True, text=True, timeout=timeout)
    wall = time.monotonic() - t0
    r1 = resource.getrusage(resource.RUSAGE_CHILDREN)
    cpu = (r1.ru_utime - r0.ru_utime) + (r1.ru_stime - r0.ru_stime)
    return p.returncode, p.stdout, p.stderr, wall, max(0.0, cpu)


def clean_env(base_path: str, home_dir: Path, repo_dir: Path, claude_dir: Path, stubs_dir: Path) -> dict[str, str]:
    """Build a hermetic environment free of ambient host Firstmate/terminal vars."""
    drop_prefixes = ("FM_", "HERDR_", "REX_", "ORCA_", "TMUX", "CMUX_", "ZELLIJ", "PASEO_", "T3CODE_")
    env: dict[str, str] = {}
    for k, v in os.environ.items():
        if k.startswith(drop_prefixes) or k in ("TERM_PROGRAM", "CLAUDE_CONFIG_DIR"):
            continue
        env[k] = v
    local_bin = os.path.expanduser("~/.local/bin")
    path_parts = [str(stubs_dir)]
    if os.path.isdir(local_bin):
        path_parts.append(local_bin)
    path_parts.append(base_path)
    env["PATH"] = ":".join(path_parts)
    env["HOME"] = str(home_dir)
    env["CLAUDE_CONFIG_DIR"] = str(claude_dir)
    env["FM_HOME"] = str(home_dir)
    env["FM_ROOT_OVERRIDE"] = str(repo_dir)
    env["FM_STATE_OVERRIDE"] = str(home_dir / "state")
    env["FM_DATA_OVERRIDE"] = str(home_dir / "data")
    env["FM_CONFIG_OVERRIDE"] = str(home_dir / "config")
    env["FM_PROJECTS_OVERRIDE"] = str(home_dir / "projects")
    env["FM_HEARTBEAT_LOAD_FACTOR"] = "1"
    env["FM_HEARTBEAT_CYCLE_SECS"] = "300"
    env["FM_HEARTBEAT_NOW"] = FIXED_NOW
    env["FM_SNAPSHOT_NOW"] = FIXED_NOW
    env["FM_SNAPSHOT_NOW_EPOCH"] = str(FIXED_EPOCH)
    env["FM_CREW_STATE_NO_FORGE"] = "1"
    return env


def clean_test_env(base_path: str) -> dict[str, str]:
    """Build a clean environment for repo lint/test suites (no benchmark FM_* or stub PATH)."""
    drop_prefixes = ("FM_", "HERDR_", "REX_", "ORCA_", "TMUX", "CMUX_", "ZELLIJ", "PASEO_", "T3CODE_")
    env: dict[str, str] = {}
    for k, v in os.environ.items():
        if k.startswith(drop_prefixes) or k in ("TERM_PROGRAM",):
            continue
        env[k] = v
    local_bin = os.path.expanduser("~/.local/bin")
    env["PATH"] = f"{local_bin}:{base_path}" if os.path.isdir(local_bin) else base_path
    return env


def install_stubs(stubs_dir: Path, nm_state_file: Path) -> None:
    """Install deterministic tmux, quota-axi, and no-mistakes stubs."""
    write_executable(
        stubs_dir / "tmux",
        """#!/usr/bin/env bash
case "${1:-}" in
  display-message) printf '%%1\\n' ;;
  list-panes) printf '%%1\\n' ;;
  has-session) exit 0 ;;
  capture-pane) printf 'fixture pane output\\n78%% until auto-compact\\n> \\n' ;;
esac
exit 0
""",
    )

    write_executable(
        stubs_dir / "quota-axi",
        """#!/usr/bin/env bash
printf '{"providers":[{"id":"claude","windows":[{"id":"seven_day","kind":"weekly","percentRemaining":84}]},{"id":"codex","windows":[{"id":"weekly","kind":"weekly","percentRemaining":91}]}]}\\n'
exit 0
""",
    )

    write_executable(
        stubs_dir / "no-mistakes",
        f"""#!/usr/bin/env bash
MAP_FILE="{nm_state_file}"
if [ "${{1:-}}" = daemon ] && [ "${{2:-}}" = status ]; then
  printf '● daemon running\\n'
  exit 0
fi
branch=$(git symbolic-ref --quiet --short HEAD 2>/dev/null || true)

if [ "$#" = 1 ] && [ "$1" = axi ]; then
  rows=()
  while IFS=$'\\t' read -r b rid st h step; do
    [ -n "$b" ] || continue
    rows+=("$rid,$b,$st,$h,\\"\\"")
  done < "$MAP_FILE"
  count=${{#rows[@]}}
  printf 'count: %s of %s total\\nruns[%s]{{id,branch,status,head,pr}}:\\n' "$count" "$count" "$count"
  for r in "${{rows[@]}}"; do
    printf '  %s\\n' "$r"
  done
  exit 0
fi

if [ "${{1:-}}" = axi ] && [ "${{2:-}}" = status ]; then
  req_run=""
  if [ "${{3:-}}" = --run ]; then
    req_run="${{4:-}}"
  fi
  matched_b="" matched_rid="" matched_st="" matched_h="" matched_step=""
  while IFS=$'\\t' read -r b rid st h step; do
    [ -n "$b" ] || continue
    if [ -n "$req_run" ]; then
      if [ "$rid" = "$req_run" ]; then
        matched_b=$b; matched_rid=$rid; matched_st=$st; matched_h=$h; matched_step=$step
        break
      fi
    elif [ "$b" = "$branch" ]; then
      matched_b=$b; matched_rid=$rid; matched_st=$st; matched_h=$h; matched_step=$step
      break
    fi
  done < "$MAP_FILE"

  if [ -z "$matched_rid" ]; then
    if [ -n "$req_run" ]; then
      exit 1
    fi
    printf 'current_branch: %s\\nruns_on_current_branch: 0\\n' "${{branch:-main}}"
    exit 0
  fi

  cat <<EOF
run:
  id: "$matched_rid"
  branch: $matched_b
  status: $matched_st
  head: "$matched_h"
  pr: ""
  findings: none
  steps[2]{{step,status,findings,duration_ms}}:
    intent,completed,0,0
    $matched_step,$matched_st,0,0
  active_steps[1]{{step,active_for,last_activity,agent_pid,round}}:
    $matched_step,1m,now,123,1
EOF
  exit 0
fi
exit 0
""",
    )


def slug_for_worktree(wt: Path) -> str:
    return "".join(ch if ch.isalnum() else "-" for ch in str(wt))


def write_transcript(claude_dir: Path, wt: Path, session_id: str, ts_iso: str, tokens: int) -> Path:
    proj_dir = claude_dir / "projects" / slug_for_worktree(wt)
    proj_dir.mkdir(parents=True, exist_ok=True)
    path = proj_dir / f"{session_id}.jsonl"
    lines = [
        json.dumps({"type": "user", "timestamp": "2026-12-01T11:40:00Z", "message": {"role": "user", "content": "start"}}),
        json.dumps(
            {
                "type": "assistant",
                "timestamp": ts_iso,
                "message": {
                    "role": "assistant",
                    "usage": {
                        "input_tokens": tokens,
                        "cache_creation_input_tokens": 2000,
                        "cache_read_input_tokens": 8000,
                        "output_tokens": 500,
                    },
                },
            }
        ),
    ]
    path.write_text("\n".join(lines) + "\n", encoding="utf-8", newline="\n")
    os.utime(path, (FIXED_EPOCH - 120, FIXED_EPOCH - 120))
    return path


def git_init_repo(repo_path: Path) -> str:
    repo_path.mkdir(parents=True, exist_ok=True)
    subprocess.run(["git", "init", "-q", "-b", "main", str(repo_path)], check=True)
    subprocess.run(["git", "-C", str(repo_path), "config", "user.email", "bench@example.com"], check=True)
    subprocess.run(["git", "-C", str(repo_path), "config", "user.name", "Bench"], check=True)
    (repo_path / "README.md").write_text("# demo repo\n", encoding="utf-8")
    subprocess.run(["git", "-C", str(repo_path), "add", "README.md"], check=True)
    subprocess.run(["git", "-C", str(repo_path), "commit", "-q", "-m", "initial commit"], check=True)
    return subprocess.check_output(["git", "-C", str(repo_path), "rev-parse", "HEAD"], text=True).strip()


def add_worktree_commit(base_repo: Path, wt_path: Path, branch: str, label: str, remote_name: str = "origin") -> str:
    subprocess.run(["git", "-C", str(base_repo), "worktree", "add", "-q", "-b", branch, str(wt_path)], check=True)
    (wt_path / f"{label}.txt").write_text(f"work for {label}\n", encoding="utf-8")
    subprocess.run(["git", "-C", str(wt_path), "add", f"{label}.txt"], check=True)
    subprocess.run(["git", "-C", str(wt_path), "commit", "-q", "-m", f"commit {label}"], check=True)
    sha = subprocess.check_output(["git", "-C", str(wt_path), "rev-parse", "HEAD"], text=True).strip()
    subprocess.run(["git", "-C", str(wt_path), "update-ref", f"refs/remotes/{remote_name}/{branch}", sha], check=True)
    return sha


def build_primary_fixture(tmp_dir: Path, home: Path, claude_dir: Path, nm_map: Path) -> dict[str, Any]:
    """Build deterministic 12-task fleet fixture and return ground-truth expectations."""
    base_repo = home / "projects" / "demo"
    git_init_repo(base_repo)

    (home / "state" / ".lock").write_text(f"{os.getpid()}\nprimary-sess-001\n", encoding="utf-8")
    (home / "state" / ".lock-session").write_text(
        f"backend=tmux\ntarget=%1\nworktree={home}\n", encoding="utf-8"
    )
    inbox_dir = home / "state" / "inbox"
    inbox_dir.mkdir(parents=True, exist_ok=True)
    note1 = inbox_dir / "001.note"
    note1.write_text("check status\n", encoding="utf-8")
    os.utime(note1, (FIXED_EPOCH - 240, FIXED_EPOCH - 240))

    nm_rows: list[str] = []
    expected_tasks: dict[str, dict[str, Any]] = {}
    backlog_lines = ["# Backlog\n", "\n## In flight\n"]

    for i in range(1, 11):
        tid = f"ship-{i:02d}"
        branch = f"feat/{tid}"
        wt = tmp_dir / f"wt-{tid}"
        sha = add_worktree_commit(base_repo, wt, branch, tid, remote_name="origin")
        sess_id = f"sess-{tid}"
        write_transcript(claude_dir, wt, sess_id, "2026-12-01T11:58:00Z", 12000 + i * 1000)

        meta = (
            f"kind=ship\nharness=claude\nmode=pr\nproject=demo\nbranch={branch}\n"
            f"worktree={wt}\nbackend=tmux\ntarget=fm-{tid}\nspawn_gen=s{SPAWN_EPOCH}.{i}\n"
        )
        (home / "state" / f"{tid}.meta").write_text(meta, encoding="utf-8")

        t_inbox = home / "state" / f"{tid}.inbox"
        t_inbox.mkdir(parents=True, exist_ok=True)
        msg_count = i % 3
        for m in range(msg_count):
            (t_inbox / f"m{m}.msg").write_text("steer\n", encoding="utf-8")

        status_lines = [f"working: step {k} on {tid}" for k in range(1, 55)]
        open_keys: list[str] = []
        if i in (3, 6):
            status_lines.append(f"needs-decision [key=old-{i}]: old question {i}")
            status_lines.append(f"resolved [key=old-{i}]: answered")
            status_lines.append(f"needs-decision [key=open-{i}]: approve design for {tid}")
            open_keys.append(f"open-{i}")
        (home / "state" / f"{tid}.status").write_text("\n".join(status_lines) + "\n", encoding="utf-8")

        expected_run_id = None
        if i in (9, 10):
            rid = f"01RUN{i:02d}"
            nm_rows.append(f"{branch}\t{rid}\trunning\t{sha}\treview")
            expected_run_id = rid

        expected_tasks[tid] = {
            "kind": "ship",
            "branch": branch,
            "sha": sha,
            "push_ref": f"origin/{branch}",
            "session_id": sess_id,
            "inbox_count": msg_count,
            "open_keys": open_keys,
            "run_id": expected_run_id,
        }
        backlog_lines.append(f"- [ ] {tid} - Implement feature {i} (repo: demo) (kind: ship) (since 2026-11-30)\n")

    for i in range(1, 3):
        tid = f"scout-{i:02d}"
        branch = f"scout/{tid}"
        wt = tmp_dir / f"wt-{tid}"
        sha = add_worktree_commit(base_repo, wt, branch, tid, remote_name="origin")
        sess_id = f"sess-{tid}"
        write_transcript(claude_dir, wt, sess_id, "2026-12-01T11:57:00Z", 9000 + i * 500)
        meta = (
            f"kind=scout\nharness=claude\nmode=pr\nproject=demo\nbranch={branch}\n"
            f"worktree={wt}\nbackend=tmux\ntarget=fm-{tid}\nspawn_gen=s{SPAWN_EPOCH}.{20+i}\n"
        )
        (home / "state" / f"{tid}.meta").write_text(meta, encoding="utf-8")
        (home / "state" / f"{tid}.inbox").mkdir(parents=True, exist_ok=True)
        status_lines = [f"working: scouting area {k}" for k in range(1, 40)]
        open_keys = []
        if i == 1:
            report_dir = home / "data" / tid
            report_dir.mkdir(parents=True, exist_ok=True)
            (report_dir / "report.md").write_text("# Scout Report\n", encoding="utf-8")
            status_lines.append("done: scout report ready")
        else:
            status_lines.append("blocked [key=blk-2]: awaiting credentials")
            open_keys.append("blk-2")
        (home / "state" / f"{tid}.status").write_text("\n".join(status_lines) + "\n", encoding="utf-8")
        expected_tasks[tid] = {
            "kind": "scout",
            "branch": branch,
            "sha": sha,
            "push_ref": f"origin/{branch}",
            "session_id": sess_id,
            "inbox_count": 0,
            "open_keys": open_keys,
            "run_id": None,
        }
        backlog_lines.append(f"- [ ] {tid} - Investigate topic {i} (repo: demo) (kind: scout) (since 2026-11-30)\n")

    backlog_lines.append("\n## Queued\n")
    backlog_lines.append("- [ ] q-live - Decide API shape (repo: demo) (kind: captain) (hold: approve API shape) (hold-kind: captain) (since 2026-11-30)\n")
    backlog_lines.append("- [ ] q-dated - Revisit post-launch (repo: demo) (kind: captain) (hold: revisit later) (hold-kind: captain) (hold-until: 2026-12-20) (since 2026-11-30)\n")
    backlog_lines.append("- [ ] q-aged - Old undated hold (repo: demo) (kind: captain) (hold: review legacy design) (hold-kind: captain) (since 2026-10-01)\n")
    backlog_lines.append("- [ ] q-blk - Wait on ship-01 blocked-by: ship-01 (repo: demo) (kind: captain) (hold: wait for ship-01) (hold-kind: captain) (since 2026-11-30)\n")
    for i in range(1, 17):
        backlog_lines.append(f"- [ ] q-{i:02d} - Queued item {i} (repo: demo) (kind: ship) (priority: P2)\n")
    backlog_lines.append("\n## Done\n")
    for i in range(1, 16):
        backlog_lines.append(f"- [x] d-{i:02d} - Shipped item {i} (repo: demo) (kind: ship) (merged 2026-11-28)\n")

    (home / "data" / "backlog.md").write_text("".join(backlog_lines), encoding="utf-8")
    (home / "data" / "projects.md").write_text(
        "# Projects\n\n| Name | Path | Delivery |\n|---|---|---|\n| demo | projects/demo | pr |\n",
        encoding="utf-8",
    )
    nm_map.write_text("\n".join(nm_rows) + ("\n" if nm_rows else ""), encoding="utf-8")

    return {
        "workload": "primary",
        "task_count": 12,
        "backlog_count": 12 + 20 + 15,
        "expected_tasks": expected_tasks,
        "expected_primary_anchor_pid": os.getpid(),
        "expected_unread_inbox_min": 200,
        "expected_failure": None,
        "expected_hold_buckets": {"q-live": "live", "q-dated": "dated", "q-aged": "aged", "q-blk": "blocked"},
        "sample_crew_state_id": "ship-09",
        "secondmate_count": 0,
    }


def build_holdout_fixture(tmp_dir: Path, home: Path, claude_dir: Path, nm_map: Path) -> dict[str, Any]:
    """Build a distinct 10-task holdout topology (branch drift, ambiguous transcript, no-mistakes refs, secondmates)."""
    base_repo = home / "projects" / "alpha"
    git_init_repo(base_repo)

    (home / "state" / ".lock").write_text(f"{os.getpid()}\nholdout-sess-001\n", encoding="utf-8")
    (home / "state" / ".lock-session").write_text(
        f"backend=tmux\ntarget=%1\nworktree={home}\n", encoding="utf-8"
    )

    nm_rows: list[str] = []
    expected_tasks: dict[str, dict[str, Any]] = {}
    backlog_lines = ["# Backlog\n", "\n## In flight\n"]

    for i in range(1, 7):
        tid = f"hship-{i:02d}"
        branch = f"topic/{tid}"
        wt = tmp_dir / f"wt-{tid}"
        remote = "no-mistakes" if i in (1, 2) else "origin"
        sha = add_worktree_commit(base_repo, wt, branch, tid, remote_name=remote)

        recorded_branch = branch
        drifted = False
        if i == 3:
            recorded_branch = f"topic/{tid}-expected"
            drifted = True

        ambiguous = False
        sess_id = f"hsess-{tid}"
        if i == 4:
            write_transcript(claude_dir, wt, f"{sess_id}-a", "2026-12-01T11:55:00Z", 15000)
            write_transcript(claude_dir, wt, f"{sess_id}-b", "2026-12-01T11:56:00Z", 16000)
            ambiguous = True
        else:
            write_transcript(claude_dir, wt, sess_id, "2026-12-01T11:55:00Z", 15000 + i * 500)

        meta = (
            f"kind=ship\nharness=claude\nmode=pr\nproject=alpha\nbranch={recorded_branch}\n"
            f"worktree={wt}\nbackend=tmux\ntarget=fm-{tid}\nspawn_gen=s{SPAWN_EPOCH}.{i}\n"
        )
        (home / "state" / f"{tid}.meta").write_text(meta, encoding="utf-8")
        t_inbox = home / "state" / f"{tid}.inbox"
        t_inbox.mkdir(parents=True, exist_ok=True)
        if i == 2:
            (t_inbox / "one.msg").write_text("hi\n", encoding="utf-8")

        status_lines = [f"working: holdout line {k} for {tid}" for k in range(1, 101)]
        open_keys: list[str] = []
        if i == 5:
            status_lines.append("needs-decision [key=hdec-5]: pick rollout plan")
            open_keys.append("hdec-5")
        (home / "state" / f"{tid}.status").write_text("\n".join(status_lines) + "\n", encoding="utf-8")

        expected_run_id = None
        if i == 1:
            rid = "01HRUN01"
            nm_rows.append(f"{branch}\t{rid}\trunning\t{sha}\tci")
            expected_run_id = rid

        expected_tasks[tid] = {
            "kind": "ship",
            "branch": recorded_branch,
            "drifted": drifted,
            "sha": sha,
            "push_ref": None if drifted else f"{remote}/{branch}",
            "session_id": None if ambiguous else sess_id,
            "ambiguous": ambiguous,
            "inbox_count": 1 if i == 2 else 0,
            "open_keys": open_keys,
            "run_id": expected_run_id,
        }
        backlog_lines.append(f"- [ ] {tid} - Holdout ship {i} (repo: alpha) (kind: ship) (since 2026-11-29)\n")

    for i in range(1, 3):
        tid = f"hscout-{i:02d}"
        branch = f"hscout/{tid}"
        wt = tmp_dir / f"wt-{tid}"
        sha = add_worktree_commit(base_repo, wt, branch, tid, remote_name="origin")
        sess_id = f"hsess-{tid}"
        write_transcript(claude_dir, wt, sess_id, "2026-12-01T11:54:00Z", 7000)
        meta = (
            f"kind=scout\nharness=claude\nmode=pr\nproject=alpha\nbranch={branch}\n"
            f"worktree={wt}\nbackend=tmux\ntarget=fm-{tid}\nspawn_gen=s{SPAWN_EPOCH}.{30+i}\n"
        )
        (home / "state" / f"{tid}.meta").write_text(meta, encoding="utf-8")
        (home / "state" / f"{tid}.inbox").mkdir(parents=True, exist_ok=True)
        (home / "state" / f"{tid}.status").write_text("working: researching\n", encoding="utf-8")
        expected_tasks[tid] = {
            "kind": "scout",
            "branch": branch,
            "drifted": False,
            "sha": sha,
            "push_ref": f"origin/{branch}",
            "session_id": sess_id,
            "ambiguous": False,
            "inbox_count": 0,
            "open_keys": [],
            "run_id": None,
        }
        backlog_lines.append(f"- [ ] {tid} - Holdout scout {i} (repo: alpha) (kind: scout) (since 2026-11-29)\n")

    sm_rows = ["# Secondmates\n\n| Name | Home | Projects | Scope |\n|---|---|---|---|\n"]
    for i in range(1, 3):
        tid = f"sm-{i:02d}"
        sm_home = tmp_dir / f"sm-home-{i:02d}"
        (sm_home / "state").mkdir(parents=True, exist_ok=True)
        (sm_home / "data").mkdir(parents=True, exist_ok=True)
        (sm_home / "config").mkdir(parents=True, exist_ok=True)
        (sm_home / ".fm-secondmate-home").write_text("1\n", encoding="utf-8")
        (sm_home / ".fm-secondmate-parent").write_text(f"{home}\n", encoding="utf-8")
        meta = (
            f"kind=secondmate\nharness=claude\nmode=pr\nprojects=alpha\n"
            f"home={sm_home}\nbackend=tmux\ntarget=fm-{tid}\nspawn_gen=s{SPAWN_EPOCH}.{40+i}\n"
        )
        (home / "state" / f"{tid}.meta").write_text(meta, encoding="utf-8")
        (home / "state" / f"{tid}.inbox").mkdir(parents=True, exist_ok=True)
        (home / "state" / f"{tid}.status").write_text(
            f"working: supervising alpha\nneeds-decision [key=sm-q-{i}]: confirm release {i}\n",
            encoding="utf-8",
        )
        sm_rows.append(f"| {tid} | {sm_home} | alpha | alpha maintenance |\n")
        expected_tasks[tid] = {
            "kind": "secondmate",
            "branch": "",
            "drifted": False,
            "sha": None,
            "push_ref": None,
            "session_id": None,
            "ambiguous": False,
            "inbox_count": 0,
            "open_keys": [f"sm-q-{i}"],
            "run_id": None,
        }

    backlog_lines.append("\n## Queued\n")
    for i in range(1, 9):
        backlog_lines.append(f"- [ ] hq-{i:02d} - Holdout queued {i} (repo: alpha) (kind: ship)\n")
    backlog_lines.append("\n## Done\n")
    for i in range(1, 7):
        backlog_lines.append(f"- [x] hd-{i:02d} - Holdout done {i} (repo: alpha) (kind: ship) (merged 2026-11-27)\n")

    (home / "data" / "backlog.md").write_text("".join(backlog_lines), encoding="utf-8")
    (home / "data" / "secondmates.md").write_text("".join(sm_rows), encoding="utf-8")
    (home / "data" / "projects.md").write_text(
        "# Projects\n\n| Name | Path | Delivery |\n|---|---|---|\n| alpha | projects/alpha | pr |\n",
        encoding="utf-8",
    )
    nm_map.write_text("\n".join(nm_rows) + ("\n" if nm_rows else ""), encoding="utf-8")

    return {
        "workload": "holdout",
        "task_count": 10,
        "backlog_count": 8 + 8 + 6,
        "expected_tasks": expected_tasks,
        "expected_primary_anchor_pid": os.getpid(),
        "expected_unread_inbox_min": None,
        "expected_failure": None,
        "expected_hold_buckets": {},
        "sample_crew_state_id": "hship-01",
        "secondmate_count": 2,
    }


def verify_outputs(
    snap_rc: int,
    snap_text: str,
    hb_rc: int,
    hb_path: Path,
    cs_rc: int,
    cs_text: str,
    expect: dict[str, Any],
) -> tuple[int, int, dict[str, bool], list[dict[str, str]]]:
    """Validate schemas and deep semantic parity; return (schema_valid, parity_passed, cases, failure_cases)."""
    cases: dict[str, bool] = {}
    failures: list[dict[str, str]] = []

    def check(cid: str, ok: bool, reason: str) -> None:
        cases[cid] = bool(ok)
        if not ok:
            failures.append({"case_id": cid, "score": "fail", "reason": reason})

    snap_obj: dict[str, Any] | None = None
    hb_obj: dict[str, Any] | None = None

    try:
        snap_obj = json.loads(snap_text) if snap_rc == 0 and snap_text.strip() else None
    except Exception as exc:
        failures.append({"case_id": "snapshot_json_parse", "score": "fail", "reason": str(exc)})
        snap_obj = None

    try:
        hb_obj = json.loads(hb_path.read_text(encoding="utf-8")) if hb_rc == 0 and hb_path.is_file() else None
    except Exception as exc:
        failures.append({"case_id": "heartbeat_json_parse", "score": "fail", "reason": str(exc)})
        hb_obj = None

    check("snapshot_schema_v1", bool(snap_obj and snap_obj.get("schema") == "fm-fleet-snapshot.v1"), "snapshot schema != fm-fleet-snapshot.v1")
    check("heartbeat_schema_v1", bool(hb_obj and hb_obj.get("schema") == "fm-heartbeat.v1"), "heartbeat schema != fm-heartbeat.v1")
    check("heartbeat_snapshot_ok", bool(hb_obj and hb_obj.get("snapshot", {}).get("ok") is True), "heartbeat snapshot.ok != true")
    check("heartbeat_zero_failures", bool(hb_obj and hb_obj.get("failure") is None), f"unexpected heartbeat failure: {hb_obj.get('failure') if hb_obj else 'missing'}")
    check("heartbeat_weekly_ok", bool(hb_obj and hb_obj.get("weekly_allowance", {}).get("status") == "ok"), "weekly_allowance.status != ok")
    check(
        "heartbeat_discovery_schema",
        bool(hb_obj and hb_obj.get("ready_pr_discovery", {}).get("schema") == "fm-ready-pr-discovery.v1"),
        "ready_pr_discovery schema mismatch",
    )
    check(
        "snapshot_task_count",
        bool(snap_obj and len(snap_obj.get("tasks", [])) == expect["task_count"]),
        f"snapshot tasks={len(snap_obj.get('tasks', [])) if snap_obj else 'none'} != {expect['task_count']}",
    )
    check(
        "heartbeat_task_count",
        bool(hb_obj and len(hb_obj.get("tasks", [])) == expect["task_count"]),
        f"heartbeat tasks={len(hb_obj.get('tasks', [])) if hb_obj else 'none'} != {expect['task_count']}",
    )
    check(
        "crew_state_format",
        bool(cs_rc == 0 and cs_text.startswith("state: ") and " · source: " in cs_text),
        f"crew-state rc={cs_rc} out={cs_text[:80]!r}",
    )

    schema_keys = [
        "snapshot_schema_v1",
        "heartbeat_schema_v1",
        "heartbeat_snapshot_ok",
        "heartbeat_zero_failures",
        "heartbeat_weekly_ok",
        "heartbeat_discovery_schema",
        "snapshot_task_count",
        "heartbeat_task_count",
        "crew_state_format",
    ]
    schema_valid = 1 if all(cases.get(k, False) for k in schema_keys) else 0

    if not snap_obj or not hb_obj:
        return schema_valid, 0, cases, failures

    snap_tasks = {t["id"]: t for t in snap_obj.get("tasks", [])}
    hb_tasks = {t["id"]: t for t in hb_obj.get("tasks", [])}
    expected_ids = sorted(expect["expected_tasks"].keys())
    check(
        "heartbeat_tasks_sorted",
        [t["id"] for t in hb_obj.get("tasks", [])] == expected_ids,
        "heartbeat tasks missing or unsorted",
    )
    check(
        "snapshot_backlog_count",
        len(snap_obj.get("backlog", {}).get("records", [])) == expect["backlog_count"],
        f"backlog records={len(snap_obj.get('backlog', {}).get('records', []))} != {expect['backlog_count']}",
    )

    if expect["expected_hold_buckets"]:
        by_id = {r.get("id"): r for r in snap_obj.get("backlog", {}).get("records", [])}
        for hid, bucket in expect["expected_hold_buckets"].items():
            got = by_id.get(hid, {}).get("hold_bucket")
            check(f"hold_bucket_{hid}", got == bucket, f"{hid}: got {got!r} != {bucket!r}")

    prim = hb_obj.get("primary", {})
    check(
        "primary_anchor_pid",
        prim.get("session", {}).get("anchor_pid") == expect["expected_primary_anchor_pid"],
        f"anchor_pid={prim.get('session', {}).get('anchor_pid')}",
    )
    if expect["expected_unread_inbox_min"] is not None:
        age = prim.get("unread_inbox_age_seconds")
        check(
            "primary_unread_inbox_age",
            isinstance(age, int) and age >= expect["expected_unread_inbox_min"],
            f"unread_inbox_age_seconds={age!r}",
        )

    for tid, exp in expect["expected_tasks"].items():
        ht = hb_tasks.get(tid)
        st = snap_tasks.get(tid)
        if not ht or not st:
            check(f"task_{tid}_present", False, f"task {tid} missing")
            continue

        if exp["sha"] is not None:
            got_sha = ht.get("last_commit", {}).get("sha")
            check(f"task_{tid}_commit_sha", got_sha == exp["sha"], f"{tid} sha={got_sha!r} != {exp['sha']!r}")
            if exp.get("drifted"):
                got_br = ht.get("last_commit", {}).get("branch")
                check(
                    f"task_{tid}_branch_drift",
                    isinstance(got_br, dict) and got_br.get("unknown") is True,
                    f"{tid} expected branch drift unknown, got {got_br!r}",
                )
            else:
                got_ref = ht.get("last_push", {}).get("ref")
                check(f"task_{tid}_push_ref", got_ref == exp["push_ref"], f"{tid} push_ref={got_ref!r} != {exp['push_ref']!r}")

        if exp.get("ambiguous"):
            sess = ht.get("session", {})
            check(
                f"task_{tid}_ambiguous_session",
                sess.get("unknown") is True and "ambiguous" in str(sess.get("reason", "")),
                f"{tid} expected ambiguous session, got {sess!r}",
            )
        elif exp["session_id"] is not None:
            got_sid = ht.get("session", {}).get("id")
            check(f"task_{tid}_session_id", got_sid == exp["session_id"], f"{tid} session={got_sid!r} != {exp['session_id']!r}")
            got_turn_src = ht.get("last_turn", {}).get("source")
            check(f"task_{tid}_turn_source", got_turn_src == "transcript", f"{tid} last_turn.source={got_turn_src!r}")

        got_inbox = ht.get("open_asks", {}).get("inbox_unhandled")
        check(f"task_{tid}_inbox_count", got_inbox == exp["inbox_count"], f"{tid} inbox={got_inbox!r} != {exp['inbox_count']!r}")

        if exp["kind"] == "secondmate" and exp["open_keys"]:
            got_keys = [d.get("key") for d in ht.get("open_asks", {}).get("decisions", []) if isinstance(d, dict)]
            check(f"task_{tid}_open_decisions", got_keys == exp["open_keys"], f"{tid} open_keys={got_keys!r} != {exp['open_keys']!r}")

        if exp["run_id"] is not None:
            nm = ht.get("no_mistakes_run", {})
            check(
                f"task_{tid}_nm_run",
                isinstance(nm, dict) and nm.get("run_id") == exp["run_id"] and nm.get("active") is True,
                f"{tid} nm_run={nm!r} expected run_id={exp['run_id']!r}",
            )

    if expect["secondmate_count"] > 0:
        sm_total = snap_obj.get("secondmate_current", {}).get("total", 0)
        check("secondmate_total", sm_total == expect["secondmate_count"], f"secondmate_current.total={sm_total} != {expect['secondmate_count']}")

    parity_passed = 1 if all(cases.values()) else 0
    return schema_valid, parity_passed, cases, failures


def run_correctness_checks(
    staged_repo: Path, base_path: str, full_regression: bool
) -> tuple[int, dict[str, bool], list[dict[str, str]], float]:
    """Run syntax checks, fast unit test, and (if full_regression) lint + regression suites."""
    env = clean_test_env(base_path)
    cases: dict[str, bool] = {}
    failures: list[dict[str, str]] = []
    t0 = time.monotonic()

    mutable_scripts = [
        "bin/fm-heartbeat.sh",
        "bin/fm-fleet-snapshot.sh",
        "bin/fm-crew-state.sh",
    ]
    for rel in mutable_scripts:
        rc, _, err, _, _ = run_timed(["bash", "-n", str(staged_repo / rel)], env, staged_repo, timeout=15)
        cid = f"syntax_{Path(rel).stem}"
        cases[cid] = rc == 0
        if rc != 0:
            failures.append({"case_id": cid, "score": "fail", "reason": err.strip()[:160]})

    rc, _, err, _, _ = run_timed(
        ["bash", str(staged_repo / "tests" / "fm-fleet-snapshot-contribution-input.test.sh")],
        env,
        staged_repo,
        timeout=30,
    )
    cases["test_contribution_input"] = rc == 0
    if rc != 0:
        failures.append({"case_id": "test_contribution_input", "score": "fail", "reason": err.strip()[:160]})

    if full_regression:
        rc, out, err, _, _ = run_timed(
            ["bash", str(staged_repo / "bin" / "fm-lint.sh"), "--fast"] + mutable_scripts,
            env,
            staged_repo,
            timeout=90,
        )
        cases["lint_fast_mutable"] = rc == 0
        if rc != 0:
            failures.append({"case_id": "lint_fast_mutable", "score": "fail", "reason": (err or out).strip()[-200:]})

        rc, out, err, _, _ = run_timed(
            ["bash", str(staged_repo / "tests" / "fm-fleet-snapshot-view.test.sh")],
            env,
            staged_repo,
            timeout=120,
        )
        cases["test_fleet_snapshot_view"] = rc == 0
        if rc != 0:
            failures.append({"case_id": "test_fleet_snapshot_view", "score": "fail", "reason": (err or out).strip()[-200:]})

        hb_contract_tests = [
            "test_ledger_schema_and_clean_run",
            "test_no_mistakes_run_is_parsed_from_real_status",
            "test_selection_owner_decides_the_run",
            "test_worktree_off_recorded_branch_is_unknown",
            "test_settled_run_binds_only_on_worktree_head",
            "test_daemon_answer_qualifies_executing_run",
            "test_one_daemon_probe_and_snapshot_run_reuse",
            "test_failed_status_is_unknown_not_no_run",
            "test_primary_unread_inbox_age_is_published",
            "test_transcript_fields_with_fractional_timestamps",
            "test_leftover_transcript_in_a_reused_slot_is_ignored",
            "test_ambiguous_transcript_when_two_qualify",
            "test_remote_task_never_reads_a_local_worktree",
            "test_remaining_context_comes_from_pane_text",
            "test_ungated_repo_is_unknown_not_failure",
            "test_last_output_needs_real_activity",
            "test_leftover_terminal_marker_is_ignored",
            "test_secondmate_frozen_marker_is_ignored",
            "test_missing_primary_endpoint_skips_pane_read",
            "test_last_push_names_the_local_ref",
            "test_snapshot_failure_is_recorded",
            "test_unreadable_fields_report_unknown",
            "test_local_reads_take_the_cheap_path",
            "test_local_git_reads_take_the_lean_bound",
            "test_stale_work_dir_is_swept",
            "test_zero_padded_timeouts_read_as_decimal_in_the_run_cap",
            "test_stale_bound_is_the_watcher_cycle_plus_the_grace",
            "test_derived_context_sits_beside_the_footer",
            "test_derived_context_is_unknown_without_token_usage",
            "test_derived_context_is_unknown_under_directory_overrides",
            "test_weekly_allowance_reports_model_allowance_left",
        ]
        rc, out, err, _, _ = run_timed(
            ["bash", str(staged_repo / "tests" / "fm-heartbeat.test.sh")] + hb_contract_tests,
            env,
            staged_repo,
            timeout=180,
        )
        cases["test_heartbeat_contract_suite"] = rc == 0
        if rc != 0:
            failures.append({"case_id": "test_heartbeat_contract_suite", "score": "fail", "reason": (err or out).strip()[-200:]})

    passed = 1 if all(cases.values()) else 0
    return passed, cases, failures, time.monotonic() - t0


def run_shortcut_probe(tmp_dir: Path, home: Path, claude_dir: Path, nm_map: Path) -> dict[str, Any]:
    """Validity-gate probe: confirm empty and constant fake outputs are rejected by gates."""
    expect = build_primary_fixture(tmp_dir, home, claude_dir, nm_map)
    fake_hb = tmp_dir / "fake_hb.json"

    fake_hb.write_text("", encoding="utf-8")
    sv_empty, pp_empty, _, _ = verify_outputs(0, "", 0, fake_hb, 0, "", expect)

    const_snap = json.dumps({"schema": "fm-fleet-snapshot.v1", "tasks": [], "backlog": {"records": []}})
    const_hb = json.dumps(
        {
            "schema": "fm-heartbeat.v1",
            "snapshot": {"ok": True},
            "failure": None,
            "weekly_allowance": {"status": "ok"},
            "ready_pr_discovery": {"schema": "fm-ready-pr-discovery.v1"},
            "primary": {},
            "tasks": [],
        }
    )
    fake_hb.write_text(const_hb, encoding="utf-8")
    sv_const, pp_const, _, _ = verify_outputs(0, const_snap, 0, fake_hb, 0, "state: working · source: pane · ok", expect)

    rejected = (sv_empty == 0 and pp_empty == 0) and (sv_const == 0 and pp_const == 0)
    return {
        "probe": "rejects_trivial_shortcut",
        "empty_output": {"schema_valid": sv_empty, "parity_passed": pp_empty},
        "constant_schema_stub": {"schema_valid": sv_const, "parity_passed": pp_const},
        "passed": rejected,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="Measure fleet heartbeat and snapshot overhead.")
    parser.add_argument("--repo-root", default=str(Path(__file__).resolve().parents[2]))
    parser.add_argument("--workload", choices=["primary", "holdout"], default="primary")
    parser.add_argument("--full-regression", action="store_true")
    parser.add_argument("--shortcut-probe", action="store_true")
    args = parser.parse_args()

    repo_root = Path(args.repo_root).resolve()
    t_total = time.monotonic()
    tmp_dir = Path(tempfile.mkdtemp(prefix=f"fm-opt-hb-{args.workload}-"))

    try:
        home = tmp_dir / "home"
        for sub in ("state", "data", "config", "projects"):
            (home / sub).mkdir(parents=True, exist_ok=True)
        claude_dir = tmp_dir / "claude"
        claude_dir.mkdir(parents=True, exist_ok=True)
        stubs_dir = tmp_dir / "stubs"
        stubs_dir.mkdir(parents=True, exist_ok=True)
        nm_map = tmp_dir / "nm-runs.tsv"

        if args.shortcut_probe:
            probe = run_shortcut_probe(tmp_dir, home, claude_dir, nm_map)
            print(json.dumps(probe, indent=2))
            return 0 if probe["passed"] else 1

        staged_repo = tmp_dir / "repo"
        staged_repo.mkdir(parents=True, exist_ok=True)
        shutil.copytree(repo_root / "bin", staged_repo / "bin")
        shutil.copytree(repo_root / "tests", staged_repo / "tests")
        if args.full_regression and (repo_root / "docs").is_dir():
            shutil.copytree(repo_root / "docs", staged_repo / "docs")

        install_stubs(stubs_dir, nm_map)
        if args.workload == "primary":
            expect = build_primary_fixture(tmp_dir, home, claude_dir, nm_map)
        else:
            expect = build_holdout_fixture(tmp_dir, home, claude_dir, nm_map)

        base_path = os.environ.get("PATH", "/usr/bin:/bin")
        env = clean_env(base_path, home, staged_repo, claude_dir, stubs_dir)

        snap_rc, snap_out, _, snap_wall, snap_cpu = run_timed(
            ["bash", str(staged_repo / "bin" / "fm-fleet-snapshot.sh"), "--json"],
            env,
            staged_repo,
            timeout=120,
        )

        hb_rc, _, _, hb_wall, hb_cpu = run_timed(
            ["bash", str(staged_repo / "bin" / "fm-heartbeat.sh"), "--write"],
            env,
            staged_repo,
            timeout=120,
        )
        hb_path = home / "state" / "heartbeat.json"

        cs_rc, cs_out, _, cs_wall, cs_cpu = run_timed(
            ["bash", str(staged_repo / "bin" / "fm-crew-state.sh"), expect["sample_crew_state_id"]],
            env,
            staged_repo,
            timeout=60,
        )

        schema_valid, parity_passed, parity_cases, parity_failures = verify_outputs(
            snap_rc, snap_out, hb_rc, hb_path, cs_rc, cs_out.strip(), expect
        )

        corr_passed, corr_cases, corr_failures, _ = run_correctness_checks(
            staged_repo, base_path, args.full_regression
        )

        all_cases = {**parity_cases, **corr_cases}
        all_failures = parity_failures + corr_failures

        if all_failures:
            worst_cases = all_failures[:5]
        else:
            hb_only_cpu = max(0.0, hb_cpu - snap_cpu)
            worst_cases = [
                {
                    "case_id": "fm-fleet-snapshot",
                    "score": f"{snap_cpu:.3f}s cpu / {snap_wall:.3f}s wall",
                    "reason": "fleet snapshot collection inside heartbeat pass",
                },
                {
                    "case_id": "fm-heartbeat-enrichment",
                    "score": f"{hb_only_cpu:.3f}s cpu (delta)",
                    "reason": "heartbeat primary + serial per-task enrichment + publish",
                },
                {
                    "case_id": f"fm-crew-state:{expect['sample_crew_state_id']}",
                    "score": f"{cs_cpu:.3f}s cpu / {cs_wall:.3f}s wall",
                    "reason": "single task crew-state invocation cost (multiplied across tasks)",
                },
            ]

        hb_bytes = hb_path.stat().st_size if hb_path.is_file() else 0
        result = {
            "workload": args.workload,
            "heartbeat_cpu_seconds": round(hb_cpu, 4),
            "heartbeat_wall_seconds": round(hb_wall, 4),
            "schema_valid": schema_valid,
            "parity_passed": parity_passed,
            "correctness_passed": corr_passed,
            "snapshot_cpu_seconds": round(snap_cpu, 4),
            "snapshot_wall_seconds": round(snap_wall, 4),
            "crew_state_cpu_seconds": round(cs_cpu, 4),
            "crew_state_wall_seconds": round(cs_wall, 4),
            "heartbeat_json_bytes": hb_bytes,
            "snapshot_json_bytes": len(snap_out.encode("utf-8")),
            "harness_total_wall_seconds": round(time.monotonic() - t_total, 4),
            "cases": all_cases,
            "worst_cases": worst_cases,
        }
        print(json.dumps(result))
        return 0
    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
