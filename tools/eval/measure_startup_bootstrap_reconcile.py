#!/usr/bin/env python3
"""
Hermetic measurement harness for the `startup-bootstrap-reconcile-overhead` ce-optimize spec.

Measures total CPU seconds (user + sys across all child processes via RUSAGE_CHILDREN)
and wall-clock seconds across Firstmate's non-colliding startup, local bootstrap, and
inactive-outcome reconciliation pipeline:
  1. Local Bootstrap (`bin/fm-bootstrap.sh`, `FM_BOOTSTRAP_NETWORK=skip`)
     - Full local reconcile + tool/config checks + ledger/contributions arming
     - Detect-only bootstrap diagnostic (`FM_BOOTSTRAP_DETECT_ONLY=1`)
  2. Session-Start Digest (`bin/fm-session-start.sh`, `FM_BOOTSTRAP_NETWORK=skip`)
     - Ordered digest, work-under-way 1-line-per-task table, compact tasks-axi backlog,
       supervision instructions, context rendering, and next-step guidance
  3. Inactive-Outcome Reconciliation (`bin/fm-inactive-reconcile.sh`)
     - Startup scan (`scan --startup`) + steady-state watcher poll scan (`scan`)

Runs completely inside an ephemeral /tmp directory with a staged copy of `bin/`,
`tests/`, `docs/`, and `.agents/`, synthetic git repos on `main`, a deterministic
fakebin toolchain, and scrubbed environment variables so live host Firstmate daemons,
state, and terminals are never touched.
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import json
import os
import re
import resource
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any


MUTABLE_SHELL_FILES = [
    "bin/fm-bootstrap.sh",
    "bin/fm-backlog-transition-lib.sh",
    "bin/fm-session-start.sh",
    "bin/fm-inactive-reconcile.sh",
    "bin/fm-tasks-axi-lib.sh",
    "bin/fm-quota-axi-lib.sh",
    "bin/fm-harness.sh",
    "bin/fm-supervision-instructions.sh",
    "bin/fm-cursor-lib.sh",
    "bin/fm-line-cap-lib.sh",
    "bin/fm-hold-reason-lib.sh",
    "bin/fm-startup-memory-budget-lib.sh",
    "bin/fm-ledger.sh",
]

PRIMARY_CONTRACT_TESTS = [
    "tests/fm-tasks-axi.test.sh",
    "tests/fm-supervision-instructions.test.sh",
    "tests/fm-session-start-drift.test.sh",
    "tests/fm-harness-precedence.test.sh",
    "tests/fm-startup-memory-budget.test.sh",
    "tests/fm-backlog-read-bound.test.sh",
    "tests/fm-inactive-reconcile.test.sh",
    "tests/fm-bootstrap-network-parallel.test.sh",
    "tests/fm-quota-guard.test.sh",
]

HOLDOUT_EXTRA_CONTRACT_TESTS = [
    "tests/fm-cursor-harness.test.sh",
    "tests/fm-procevent-quota.test.sh",
]

BASH4_CONSTRUCT_PATTERNS: list[tuple[str, re.Pattern[str]]] = [
    ("declare -A (associative array)", re.compile(r"\bdeclare\s+-[a-zA-Z]*A\b")),
    ("declare -n (nameref)", re.compile(r"\bdeclare\s+-[a-zA-Z]*n\b")),
    ("mapfile/readarray", re.compile(r"\b(?:mapfile|readarray)\b")),
    ("printf '%(%' time format", re.compile(r"""printf\s+(?:-v\s+\S+\s+)?['"][^'"]*%\(""")),
    ("$EPOCHSECONDS/$EPOCHREALTIME", re.compile(r"\$\{?EPOCH(?:SECONDS|REALTIME)\b")),
    ("Bash 4+ case conversion (${var,,}/${var^^})", re.compile(r"\$\{[A-Za-z_][A-Za-z0-9_]*(?:\^\^|,,)[^}]*\}")),
    ("|& pipe stderr shorthand", re.compile(r"(?:^|[^|])\|&")),
    ("&>> append both shorthand", re.compile(r"&>>")),
    ("wait -n", re.compile(r"\bwait\s+-n\b")),
]

UUTILS_PATTERNS: list[tuple[str, re.Pattern[str]]] = [
    ("closed-stdout cat >&-", re.compile(r"\bcat\b[^\n]*>&-")),
    ("raw mkdir lock pattern", re.compile(r"(?:\bif\s+mkdir\b|\bmkdir\b[^\n]*lock)")),
]

STAT_C_RE = re.compile(r"\bstat\b[^\n]*-c\b")
STAT_F_RE = re.compile(r"\bstat\b[^\n]*-f\b")
HEREDOC_START_RE = re.compile(r"<<-?\s*'([A-Za-z_][A-Za-z0-9_]*)'")

DROP_PREFIXES = (
    "FM_",
    "HERDR_",
    "REX_",
    "ORCA_",
    "TMUX",
    "CMUX_",
    "ZELLIJ",
    "PASEO_",
    "T3CODE_",
    "CLAUDE",
    "CODEX",
    "PI_",
)


def run_timed(
    cmd: list[str],
    env: dict[str, str],
    cwd: Path,
    timeout: int = 120,
) -> tuple[int, str, str, float, float]:
    """Run subprocess and return (rc, stdout, stderr, wall_s, cpu_s)."""
    r0 = resource.getrusage(resource.RUSAGE_CHILDREN)
    t0 = time.monotonic()
    p = subprocess.run(cmd, env=env, cwd=str(cwd), capture_output=True, text=True, timeout=timeout)
    wall = time.monotonic() - t0
    r1 = resource.getrusage(resource.RUSAGE_CHILDREN)
    cpu = (r1.ru_utime - r0.ru_utime) + (r1.ru_stime - r0.ru_stime)
    return p.returncode, p.stdout, p.stderr, wall, max(0.0, cpu)


def clean_env(home: Path, repo: Path, fakebin: Path) -> dict[str, str]:
    """Build a hermetic environment free of ambient host Firstmate/terminal vars."""
    env: dict[str, str] = {}
    for k, v in os.environ.items():
        if k.startswith(DROP_PREFIXES) or k in ("TERM_PROGRAM",):
            continue
        env[k] = v
    env["PATH"] = f"{fakebin}:/usr/bin:/bin:/usr/sbin:/sbin"
    env["HOME"] = str(home)
    env["FM_HOME"] = str(home)
    env["FM_ROOT_OVERRIDE"] = str(repo)
    env["FM_STATE_OVERRIDE"] = str(home / "state")
    env["FM_DATA_OVERRIDE"] = str(home / "data")
    env["FM_CONFIG_OVERRIDE"] = str(home / "config")
    env["FM_PROJECTS_OVERRIDE"] = str(home / "projects")
    env["FM_BACKEND"] = "tmux"
    env["FM_BOOTSTRAP_NETWORK"] = "skip"
    return env


def clean_test_env(repo: Path) -> dict[str, str]:
    """Clean environment for running repo contract tests against the staged repo."""
    env: dict[str, str] = {}
    for k, v in os.environ.items():
        if k.startswith(DROP_PREFIXES) or k in ("TERM_PROGRAM",):
            continue
        env[k] = v
    local_bin = os.path.expanduser("~/.local/bin")
    base_path = env.get("PATH", "/usr/bin:/bin")
    env["PATH"] = f"{local_bin}:{base_path}" if os.path.isdir(local_bin) else base_path
    env["FM_ROOT_OVERRIDE"] = str(repo)
    return env


def stage_repo(src_repo: Path, dst_repo: Path) -> None:
    """Copy bin/, tests/, docs/, .agents/ into /tmp and init a clean git repo on main."""
    dst_repo.mkdir(parents=True, exist_ok=True)
    for sub in ("bin", "tests", "docs", ".agents"):
        src = src_repo / sub
        if src.exists():
            shutil.copytree(src, dst_repo / sub)
    subprocess.run(["git", "init", "-q", "-b", "main", str(dst_repo)], check=True)
    subprocess.run(["git", "-C", str(dst_repo), "config", "user.email", "bench@example.com"], check=True)
    subprocess.run(["git", "-C", str(dst_repo), "config", "user.name", "Bench"], check=True)
    (dst_repo / ".gitignore").write_text("*\n!.gitignore\n", encoding="utf-8")
    subprocess.run(["git", "-C", str(dst_repo), "add", ".gitignore"], check=True)
    subprocess.run(["git", "-C", str(dst_repo), "commit", "-q", "-m", "init"], check=True)


def make_fakebin(fakebin: Path) -> None:
    """Create deterministic, hermetic CLI stubs matching tests/fm-bootstrap.test.sh."""
    fakebin.mkdir(parents=True, exist_ok=True)
    scripts = {
        "tmux": "#!/usr/bin/env bash\nexit 0\n",
        "node": "#!/usr/bin/env bash\nexit 0\n",
        "chrome-devtools-axi": "#!/usr/bin/env bash\nexit 0\n",
        "lavish-axi": (
            "#!/usr/bin/env bash\n"
            'if [ "${1:-}" = --version ]; then\n'
            '  printf "%s\\n" "${FM_FAKE_LAVISH_AXI_VERSION:-0.1.80}"\n'
            "  exit 0\n"
            "fi\n"
            "exit 0\n"
        ),
        "gh-axi": (
            "#!/usr/bin/env bash\n"
            'if [ "${1:-}" = --version ]; then\n'
            '  printf "%s\\n" "${FM_FAKE_GH_AXI_VERSION:-0.1.29}"\n'
            "  exit 0\n"
            "fi\n"
            "exit 0\n"
        ),
        "gh": "#!/usr/bin/env bash\nexit 0\n",
        "treehouse": (
            "#!/usr/bin/env bash\n"
            'if [ "${1:-}" = get ] && [ "${2:-}" = --help ]; then\n'
            '  printf "%s\\n" "Usage: treehouse get [--lease] [--lease-holder <holder>]"\n'
            "  exit 0\n"
            "fi\n"
            "exit 0\n"
        ),
        "no-mistakes": (
            "#!/usr/bin/env bash\n"
            'if [ "${1:-}" = --version ]; then\n'
            '  printf "%s\\n" "${FM_FAKE_NO_MISTAKES_VERSION:-no-mistakes version v1.46.0 (fake)}"\n'
            "  exit 0\n"
            "fi\n"
            "exit 0\n"
        ),
        "quota-axi": (
            "#!/usr/bin/env bash\n"
            'if [ "${1:-}" = --version ]; then\n'
            '  printf "%s\\n" "${FM_FAKE_QUOTA_AXI_VERSION:-0.1.51}"\n'
            "  exit 0\n"
            "fi\n"
            "exit 0\n"
        ),
        "tasks-axi": r'''#!/usr/bin/env bash
set -u
cmd=${1:-}
case "$cmd" in
  --version)
    printf '%s\n' "${FM_FAKE_TASKS_AXI_VERSION:-0.2.6}"
    exit 0
    ;;
  update)
    if [ "${2:-}" = --help ]; then
      printf '%s\n' 'usage: tasks-axi update <id> [flags]'
      printf '%s\n' '  --body-file <path>'
      printf '%s\n' '  --archive-body'
      exit 0
    fi
    exit 0
    ;;
  mv)
    if [ "${2:-}" = --help ]; then
      printf '%s\n' 'usage: tasks-axi mv <id> [<id>...] --to <path-or-dir>'
      exit 0
    fi
    exit 0
    ;;
  show)
    id=${2:-}
    db="${FM_DATA_OVERRIDE:-${FM_HOME:-.}/data}/.fake-tasks-state.tsv"
    if [ -f "$db" ]; then
      line=$(awk -F '\t' -v id="$id" '$1 == id { print; found=1; exit } END { if (!found) exit 1 }' "$db" 2>/dev/null) || {
        printf 'code: NOT_FOUND\nmessage: task %s not found\n' "$id"
        exit 1
      }
      IFS=$'\t' read -r _id st held blocked hold_kind <<< "$line"
      printf 'task:\n'
      printf '  id: %s\n' "$_id"
      printf '  state: %s\n' "$st"
      printf '  held: %s\n' "$held"
      printf '  blocked: %s\n' "$blocked"
      printf '  hold_kind: %s\n' "$hold_kind"
      exit 0
    fi
    printf 'code: NOT_FOUND\n'
    exit 1
    ;;
  start)
    id=${2:-}
    db="${FM_DATA_OVERRIDE:-${FM_HOME:-.}/data}/.fake-tasks-state.tsv"
    [ -f "$db" ] || { printf 'code: NOT_FOUND\n'; exit 1; }
    tmp="${db}.tmp.$$"
    awk -F '\t' -v OFS='\t' -v id="$id" '
      $1 == id { $2 = "in_flight"; found = 1 }
      { print }
      END { if (!found) exit 1 }
    ' "$db" > "$tmp" || { rm -f "$tmp"; printf 'code: NOT_FOUND\n'; exit 1; }
    mv -f "$tmp" "$db"
    printf 'started %s\n' "$id"
    exit 0
    ;;
  list)
    shift
    want_state=""
    want_blocked=0
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --state) want_state=${2:-}; shift 2 ;;
        --blocked) want_blocked=1; shift ;;
        *) shift ;;
      esac
    done
    db="${FM_DATA_OVERRIDE:-${FM_HOME:-.}/data}/.fake-tasks-state.tsv"
    printf 'items:\n'
    [ -f "$db" ] || exit 0
    awk -F '\t' -v st="$want_state" -v blk="$want_blocked" '
      {
        id=$1; s=$2; h=$3; b=$4; hk=$5; proj=$6; title=$7
        if (st == "held") {
          if (h == "yes") printf "  %s,%s,%s,%s,%s\n", id, s, hk, proj, title
        } else if (st == "queued" && blk == 1) {
          if (s == "queued" && b == "yes") printf "  %s,%s,none,%s,%s\n", id, s, proj, title
        } else if (st == "in_flight") {
          if (s == "in_flight") {
            if (b == "yes") printf "  %s,in_flight,none,task-01,%s\n", id, title
            else printf "  %s,in_flight,none,-,-\n", id
          }
        }
      }
    ' "$db"
    exit 0
    ;;
  ready)
    db="${FM_DATA_OVERRIDE:-${FM_HOME:-.}/data}/.fake-tasks-state.tsv"
    printf 'ready:\n'
    [ -f "$db" ] || exit 0
    awk -F '\t' '$2 == "queued" && $3 == "no" && $4 == "no" { printf "  %s,queued,p1,%s,%s\n", $1, $6, $7 }' "$db"
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
''',
    }
    for name, body in scripts.items():
        p = fakebin / name
        p.write_text(body, encoding="utf-8")
        p.chmod(p.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def build_home_fixture(home: Path, *, mode: str) -> dict[str, Any]:
    """Build an isolated primary (12-task) or holdout (20-task) Firstmate home fixture."""
    if home.exists():
        shutil.rmtree(home)
    for sub in ("state", "data", "config", "projects"):
        (home / sub).mkdir(parents=True, exist_ok=True)
    now = int(time.time())

    if mode == "holdout":
        projects = ["alpha-app", "beta-api", "gamma-cli", "delta-web"]
        task_count = 20
        queued_worker_ids = ["task-01", "task-05", "task-13"]
        extra_backlog = 10
    else:
        projects = ["alpha-app", "beta-api", "gamma-cli"]
        task_count = 12
        queued_worker_ids = ["task-01", "task-02"]
        extra_backlog = 6

    for proj in projects:
        pdir = home / "projects" / proj
        pdir.mkdir(parents=True, exist_ok=True)
        (pdir / "README.md").write_text(f"# {proj}\n", encoding="utf-8")

    proj_md = ["# Projects\n"]
    for idx, proj in enumerate(projects):
        delivery = "local-only" if idx == 2 else "pr"
        proj_md.append(f"\n## {proj}\n- Path: projects/{proj}\n- Delivery: {delivery}\n- Default branch: main\n")
    (home / "data" / "projects.md").write_text("".join(proj_md), encoding="utf-8")

    cap_lines = ["# Captain preferences\n\n- Keep updates concise.\n- Prefer small PRs.\n"]
    if mode == "holdout":
        cap_lines.extend([f"- Preference rule {i}: verify parity before merge.\n" for i in range(1, 18)])
    (home / "data" / "captain.md").write_text("".join(cap_lines), encoding="utf-8")

    learn_lines = ["# Learnings\n\n- Always run tests before merging.\n- Keep scripts Bash 3.2 portable.\n"]
    if mode == "holdout":
        learn_lines.extend([f"- Operational note {i}: avoid per-row forks in hot loops.\n" for i in range(1, 18)])
    (home / "data" / "learnings.md").write_text("".join(learn_lines), encoding="utf-8")

    sm_lines = [
        "# Secondmates\n\n",
        f"## mate-ops\n- Home: {home}/nonexistent-mate-ops\n- Scope: ops work\n- Projects: alpha-app\n",
    ]
    if mode == "holdout":
        sm_lines.append(f"\n## mate-web\n- Home: {home}/nonexistent-mate-web\n- Scope: frontend work\n- Projects: delta-web\n")
    (home / "data" / "secondmates.md").write_text("".join(sm_lines), encoding="utf-8")

    (home / "config" / "backend").write_text("tmux\n", encoding="utf-8")
    (home / "config" / "crew-harness").write_text("codex\n", encoding="utf-8")

    state = home / "state"
    db_rows: list[str] = []
    backlog_md = ["# Backlog\n"]
    expected_task_ids: list[str] = []
    expected_pr_urls: list[str] = []

    for i in range(1, task_count + 1):
        tid = f"task-{i:02d}"
        expected_task_ids.append(tid)
        proj = projects[(i - 1) % len(projects)]
        if mode == "holdout" and i in (19, 20):
            kind = "secondmate"
        elif i % 4 == 0:
            kind = "scout"
        else:
            kind = "ship"

        pr_url = ""
        if i in (7, 8) or (mode == "holdout" and i in (15, 16)):
            pr_url = f"https://github.com/example/{proj}/pull/{100 + i}"
            expected_pr_urls.append(pr_url)

        meta_lines = [
            f"task={tid}",
            f"kind={kind}",
            f"project={proj}",
            "harness=codex",
            "backend=tmux",
            f"window=fm-{tid}",
            f"branch=fm/{tid}",
            f"worktree={home}/projects/{proj}",
            f"spawn_gen=s{now - 3600 + i * 60}.1",
        ]
        if pr_url:
            meta_lines.append(f"pr={pr_url}")
        (state / f"{tid}.meta").write_text("\n".join(meta_lines) + "\n", encoding="utf-8")

        status_lines = [
            f"working: {tid} started implementation on {proj}",
            f"working: {tid} running unit verification",
        ]
        if pr_url:
            status_lines.append(f"done: PR ready at {pr_url}")
        elif i in (9, 10) or (mode == "holdout" and i == 17):
            status_lines.append("blocked: waiting on schema decision")
        elif i in (11, 12) or (mode == "holdout" and i == 18):
            status_lines.append("done: completed verification")
        (state / f"{tid}.status").write_text("\n".join(status_lines) + "\n", encoding="utf-8")

        # Backlog DB row for fake tasks-axi
        if kind != "secondmate":
            st = "queued" if tid in queued_worker_ids else "in_flight"
            held = "yes" if i == 9 else "no"
            blocked = "yes" if i == 10 else "no"
            hk = "captain" if held == "yes" else "-"
            db_rows.append(f"{tid}\t{st}\t{held}\t{blocked}\t{hk}\t{proj}\tWork item {tid}\n")
            backlog_md.append(f"- [ ] {tid}: Work item {tid} ({proj})\n")

    for j in range(1, extra_backlog + 1):
        bid = f"item-{j:02d}"
        proj = projects[(j - 1) % len(projects)]
        held = "yes" if j == 1 else "no"
        blocked = "yes" if j == 2 else "no"
        hk = "captain" if held == "yes" else "-"
        db_rows.append(f"{bid}\tqueued\t{held}\t{blocked}\t{hk}\t{proj}\tQueued backlog task {j}\n")
        backlog_md.append(f"- [ ] {bid}: Queued backlog task {j} ({proj})\n")

    (home / "data" / "backlog.md").write_text("".join(backlog_md), encoding="utf-8")
    (home / "data" / ".fake-tasks-state.tsv").write_text("".join(db_rows), encoding="utf-8")

    # Dispatch log
    dlog = ["goal_id\tstate\ttimestamp\tproject\tsummary\tdetail\n"]
    for i in range(1, 9):
        ts = now - 3000 + i * 120
        dlog.append(f"goal-{i:02d}\treceived\t{ts}\t{projects[i % len(projects)]}\tGoal {i}\t-\n")
        if i <= 6:
            dlog.append(f"goal-{i:02d}\tdispatched\t{ts + 30}\t{projects[i % len(projects)]}\tGoal {i}\ttask-{i:02d}\n")
    (state / "dispatch-log.tsv").write_text("".join(dlog), encoding="utf-8")

    # Orders
    orders_dir = state / "orders"
    orders_dir.mkdir(parents=True, exist_ok=True)
    for i in range(1, 5):
        (orders_dir / f"ord-{i:02d}.json").write_text(
            json.dumps({
                "id": f"ord-{i:02d}",
                "state": "open" if i <= 2 else "done",
                "created_at": now - 1000 + i * 50,
                "text": f"Captain order {i}",
                "from": "captain",
                "hold": i == 2,
            }) + "\n",
            encoding="utf-8",
        )

    if mode == "holdout":
        # Orphan status log without matching .meta
        (state / "orphan-99.status").write_text("done: orphan completed earlier\n", encoding="utf-8")
        # Home summary failure log to verify detect_home_summary_publication
        (state / ".home-summary-refresh.log").write_text(
            "[2026-12-02T10:00:00Z] refresh failed: timeout\n"
            "[2026-12-02T10:05:00Z] refresh failed: snapshot error\n",
            encoding="utf-8",
        )

    # Healthy watcher beacon
    (state / ".watch-heartbeat").write_text(f"{now}\n", encoding="utf-8")
    return {
        "projects": projects,
        "task_count": task_count,
        "queued_worker_ids": queued_worker_ids,
        "expected_task_ids": expected_task_ids,
        "expected_pr_urls": expected_pr_urls,
    }


def check_bootstrap_parity(
    repo: Path,
    home: Path,
    fakebin: Path,
    env: dict[str, str],
    boot_rc: int,
    boot_out: str,
    boot_err: str,
    det_rc: int,
    det_out: str,
    fixture: dict[str, Any],
    mode: str,
) -> tuple[bool, str]:
    """Verify strict functional parity of fm-bootstrap.sh and fm-backlog-transition-lib.sh."""
    if boot_rc != 0:
        return False, f"fm-bootstrap.sh exited {boot_rc}: {boot_err[:200]}"
    if "BACKLOG_RECONCILE:" in boot_out:
        return False, f"unexpected BACKLOG_RECONCILE error: {boot_out[:200]}"

    for qid in fixture["queued_worker_ids"]:
        expected_line = f"BOOTSTRAP_INFO: marked {qid} in flight to match the worker this home already owns"
        if expected_line not in boot_out:
            return False, f"missing reconcile line for {qid}: got {boot_out[:220]}"

    # Confirm .fake-tasks-state.tsv actually transitioned queued worker rows to in_flight
    db_text = (home / "data" / ".fake-tasks-state.tsv").read_text(encoding="utf-8")
    state_map = {}
    for ln in db_text.splitlines():
        parts = ln.split("\t")
        if len(parts) >= 2:
            state_map[parts[0]] = parts[1]
    for qid in fixture["queued_worker_ids"]:
        if state_map.get(qid) != "in_flight":
            return False, f"{qid} not moved to in_flight in backlog db (got {state_map.get(qid)})"
    if state_map.get("item-03") != "queued":
        return False, f"unowned queued item-03 unexpectedly mutated to {state_map.get('item-03')}"

    # Confirm startup-memory-budget materialized
    if not (home / "config" / "startup-memory-budget").is_file():
        return False, "config/startup-memory-budget was not materialized by bootstrap"

    if det_rc != 0:
        return False, f"detect-only bootstrap exited {det_rc}"
    if mode == "holdout":
        if "HOME_SUMMARY:" not in det_out:
            return False, f"holdout detect-only missing HOME_SUMMARY diagnostic: {det_out[:200]}"
    else:
        if det_out.strip() != "":
            return False, f"primary detect-only expected silent output, got: {det_out[:200]}"

    # Negative parity probes: outdated lavish-axi and missing gh-axi
    e_old_lavish = dict(env, FM_BOOTSTRAP_DETECT_ONLY="1", FM_FAKE_LAVISH_AXI_VERSION="0.1.50")
    p_old = subprocess.run(
        ["bash", str(repo / "bin" / "fm-bootstrap.sh")],
        env=e_old_lavish,
        cwd=str(repo),
        capture_output=True,
        text=True,
        timeout=30,
    )
    if p_old.returncode != 0 or "PRESENTATION_UNAVAILABLE: lavish-axi" not in p_old.stdout:
        return False, f"outdated lavish-axi negative probe failed: rc={p_old.returncode} out={p_old.stdout[:200]}"

    # Tangle check probe on a temporary feature branch repo
    tangle_repo = home.parent / "tangle-repo"
    if tangle_repo.exists():
        shutil.rmtree(tangle_repo)
    subprocess.run(["git", "init", "-q", "-b", "main", str(tangle_repo)], check=True)
    subprocess.run(["git", "-C", str(tangle_repo), "config", "user.email", "bench@example.com"], check=True)
    subprocess.run(["git", "-C", str(tangle_repo), "config", "user.name", "Bench"], check=True)
    subprocess.run(["git", "-C", str(tangle_repo), "commit", "-q", "--allow-empty", "-m", "init"], check=True)
    subprocess.run(["git", "-C", str(tangle_repo), "checkout", "-q", "-b", "feat/tangle-probe"], check=True)
    e_tangle = dict(env, FM_BOOTSTRAP_DETECT_ONLY="1", FM_ROOT_OVERRIDE=str(tangle_repo))
    p_tan = subprocess.run(
        ["bash", str(repo / "bin" / "fm-bootstrap.sh")],
        env=e_tangle,
        cwd=str(repo),
        capture_output=True,
        text=True,
        timeout=30,
    )
    if p_tan.returncode != 0 or "TANGLE: primary checkout on feature branch 'feat/tangle-probe'" not in p_tan.stdout:
        return False, f"tangle negative probe failed: rc={p_tan.returncode} out={p_tan.stdout[:200]}"

    return True, ""


def check_session_start_parity(
    repo: Path,
    env: dict[str, str],
    ss_rc: int,
    ss_out: str,
    ss_err: str,
    fixture: dict[str, Any],
    mode: str,
) -> tuple[bool, str]:
    """Verify strict functional parity of fm-session-start.sh."""
    if ss_rc != 0:
        return False, f"fm-session-start.sh exited {ss_rc}: {ss_err[:200]}"
    required_headers = [
        r"^SESSION START - ",
        r"^LOCK$",
        r"^HOME ROLE$",
        r"^BOOTSTRAP$",
        r"^WAKE QUEUE$",
        r"^READ-ONCE CONTRACT$",
        r"^FLEET STATE$",
        r"^Work under way \(state/\*\.meta\)$",
        r"^NETWORK CHECKS$",
        r"^CONTEXT$",
        r"^NEXT STEP$",
    ]
    last_pos = -1
    for hdr_re in required_headers:
        m = re.search(hdr_re, ss_out, re.M)
        if not m:
            return False, f"missing section header: {hdr_re}"
        pos = m.start()
        if pos <= last_pos:
            return False, f"section header out of order: {hdr_re}"
        last_pos = pos

    for tid in fixture["expected_task_ids"]:
        if tid not in ss_out:
            return False, f"task {tid} missing from Work under way digest"
    for pr in fixture["expected_pr_urls"]:
        if pr not in ss_out:
            return False, f"PR URL {pr} missing from Work under way digest"

    for token in ("in flight:", "held (", "blocked queued:", "ready queued (dispatchable now):", "item-03"):
        if token not in ss_out:
            return False, f"backlog token missing from digest: {token}"

    if mode == "holdout":
        if "orphan-99" not in ss_out:
            return False, "holdout orphan-99 status log missing from session-start digest"

    # Quick --reemit parity check
    p_re = subprocess.run(
        ["bash", str(repo / "bin" / "fm-session-start.sh"), "--reemit"],
        env=env,
        cwd=str(repo),
        capture_output=True,
        text=True,
        timeout=60,
    )
    if p_re.returncode != 0 or "SESSION START (CONTEXT RE-EMIT)" not in p_re.stdout:
        return False, f"--reemit parity failed: rc={p_re.returncode}"

    return True, ""


def check_inactive_reconcile_parity(
    repo: Path,
    home: Path,
    fakebin: Path,
    env: dict[str, str],
    ir_startup_rc: int,
    ir_startup_out: str,
    ir_startup_err: str,
    ir_poll_rc: int,
    ir_poll_out: str,
    ir_poll_err: str,
) -> tuple[bool, str]:
    """Verify strict functional parity of fm-inactive-reconcile.sh."""
    if ir_startup_rc != 0:
        return False, f"scan --startup exited {ir_startup_rc}: {ir_startup_err[:200]}"
    if ir_poll_rc != 0:
        return False, f"scan exited {ir_poll_rc}: {ir_poll_err[:200]}"
    if ir_startup_out.strip() != "":
        return False, f"unexpected stdout on clean scan --startup: {ir_startup_out[:200]}"
    if ir_poll_out.strip() != "":
        return False, f"unexpected stdout on clean steady-state scan: {ir_poll_out[:200]}"

    marker = home / "state" / ".inactive-outcome-reconcile"
    if not marker.is_file():
        return False, "missing state/.inactive-outcome-reconcile marker after scan"
    mtxt = marker.read_text(encoding="utf-8")
    m_ep = re.search(r"^epoch=([0-9]+)$", mtxt, re.M)
    if not m_ep:
        return False, f"invalid epoch= in scan marker: {mtxt[:120]}"
    now = int(time.time())
    if abs(now - int(m_ep.group(1))) > 300:
        return False, f"stale/bogus epoch= in scan marker: {m_ep.group(1)} vs now={now}"
    if not re.search(r"^cursor=", mtxt, re.M):
        return False, f"missing cursor= in scan marker: {mtxt[:120]}"

    # Positive actionable detection + durable record + wake-queue + dedup probe
    probe_home = home.parent / "home-ir-positive-probe"
    if probe_home.exists():
        shutil.rmtree(probe_home)
    for sub in ("state", "data", "config", "projects"):
        (probe_home / sub).mkdir(parents=True, exist_ok=True)
    proj_dir = probe_home / "projects" / "dead-child"
    proj_dir.mkdir(parents=True, exist_ok=True)
    subprocess.run(["git", "init", "-q", "-b", "main", str(proj_dir)], check=True)
    subprocess.run(["git", "-C", str(proj_dir), "config", "user.email", "bench@example.com"], check=True)
    subprocess.run(["git", "-C", str(proj_dir), "config", "user.name", "Bench"], check=True)
    subprocess.run(["git", "-C", str(proj_dir), "commit", "-q", "--allow-empty", "-m", "init"], check=True)
    sha = subprocess.check_output(["git", "-C", str(proj_dir), "rev-parse", "HEAD"], text=True).strip()
    subprocess.run(["git", "-C", str(proj_dir), "update-ref", "refs/remotes/origin/main", sha], check=True)

    aged_ts = now - 180
    meta_p = probe_home / "state" / "dead-child.meta"
    status_p = probe_home / "state" / "dead-child.status"
    turn_p = probe_home / "state" / "dead-child.turn-ended"
    meta_p.write_text(
        f"window=firstmate:fm-dead-child\n"
        f"worktree={proj_dir}\n"
        f"project={proj_dir}\n"
        f"harness=codex\n"
        f"kind=ship\n"
        f"mode=no-mistakes\n"
        f"yolo=off\n"
        f"spawn_gen=s{aged_ts}.1\n"
        f"pr=https://example.test/owner/repo/pull/1\n"
        f"pr_head={sha}\n",
        encoding="utf-8",
    )
    status_p.write_text("working: running tests\n", encoding="utf-8")
    turn_p.write_text("", encoding="utf-8")
    for fp in (meta_p, status_p, turn_p):
        os.utime(fp, (aged_ts, aged_ts))

    fake_cs = probe_home / "fake-crew-state.sh"
    fake_cs.write_text(
        "#!/usr/bin/env bash\n"
        "printf 'state: failed · source: fake\\n'\n",
        encoding="utf-8",
    )
    fake_cs.chmod(fake_cs.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)

    probe_env = clean_env(probe_home, repo, fakebin)
    probe_env["FM_INACTIVE_RECONCILE_SECS"] = "60"
    probe_env["FM_INACTIVE_CREW_STATE_BIN"] = str(fake_cs)

    p1 = subprocess.run(
        ["bash", str(repo / "bin" / "fm-inactive-reconcile.sh"), "scan", "--startup"],
        env=probe_env,
        cwd=str(repo),
        capture_output=True,
        text=True,
        timeout=30,
    )
    if p1.returncode != 0:
        return False, f"positive probe scan --startup exited {p1.returncode}: {p1.stderr[:200]}"
    if "actionable: inactive terminal outcome" not in p1.stdout or "dead-child" not in p1.stdout or "state=failed" not in p1.stdout:
        return False, f"positive probe missed actionable alert: stdout={p1.stdout[:220]}"

    pending_files = list((probe_home / "state" / "terminal-outcomes").glob("*.pending"))
    if len(pending_files) != 1:
        return False, f"positive probe expected 1 pending outcome record, found {len(pending_files)}"
    ptxt = pending_files[0].read_text(encoding="utf-8")
    if "task_id=dead-child" not in ptxt or "state=failed" not in ptxt:
        return False, f"positive probe pending record missing fields: {ptxt[:200]}"

    wq = probe_home / "state" / ".wake-queue"
    if not wq.is_file():
        return False, "positive probe did not append wake to state/.wake-queue"
    wq_lines_1 = [ln for ln in wq.read_text(encoding="utf-8").splitlines() if ln.strip()]
    if not any("inactive-outcome:" in ln for ln in wq_lines_1):
        return False, f"positive probe wake-queue missing inactive-outcome entry: {wq_lines_1[:3]}"

    # Second startup scan must deduplicate (no second actionable line or wake)
    p2 = subprocess.run(
        ["bash", str(repo / "bin" / "fm-inactive-reconcile.sh"), "scan", "--startup"],
        env=probe_env,
        cwd=str(repo),
        capture_output=True,
        text=True,
        timeout=30,
    )
    if p2.returncode != 0:
        return False, f"positive probe 2nd scan exited {p2.returncode}: {p2.stderr[:200]}"
    if p2.stdout.strip() != "":
        return False, f"positive probe 2nd scan emitted duplicate alert: {p2.stdout[:200]}"
    wq_lines_2 = [ln for ln in wq.read_text(encoding="utf-8").splitlines() if ln.strip()]
    if len(wq_lines_2) != len(wq_lines_1):
        return False, f"positive probe 2nd scan duplicated wake-queue rows ({len(wq_lines_1)} -> {len(wq_lines_2)})"

    return True, ""


def check_portability_guard(repo: Path) -> tuple[bool, str]:
    """Static Bash 3.2 / macOS / Ubuntu 26.04 uutils portability + bash -n syntax guard."""
    violations: list[str] = []
    for rel in MUTABLE_SHELL_FILES:
        fpath = repo / rel
        if not fpath.is_file():
            violations.append(f"{rel}: file missing")
            continue

        # 1. Verify bash -n syntax parse (covers Darwin stat -f / Linux stat -c branches too)
        pn = subprocess.run(["bash", "-n", str(fpath)], capture_output=True, text=True, timeout=15)
        if pn.returncode != 0:
            violations.append(f"{rel}: bash -n syntax error: {(pn.stderr or pn.stdout).strip()[:160]}")
            continue

        lines = fpath.read_text(encoding="utf-8", errors="replace").splitlines()
        in_quoted_heredoc: str | None = None
        has_stat_c = False
        has_stat_f = False
        recent_nonempty: list[str] = []

        for lineno, raw_line in enumerate(lines, 1):
            if in_quoted_heredoc is not None:
                if raw_line.lstrip("\t") == in_quoted_heredoc:
                    in_quoted_heredoc = None
                continue

            stripped = raw_line.strip()
            if not stripped or stripped.startswith("#"):
                continue

            # Detect start of single-quoted heredoc (e.g. <<'EOF' / <<'PERL') after scanning this shell line
            hd_match = HEREDOC_START_RE.search(raw_line)

            # Strip trailing inline comment outside quotes crudely (only after whitespace + #)
            code_part = re.split(r"(?<=\s)#", raw_line, maxsplit=1)[0]

            if STAT_C_RE.search(code_part):
                has_stat_c = True
            if STAT_F_RE.search(code_part):
                has_stat_f = True

            # Check BASH_VERSINFO guard on current line or within preceding 6 non-empty code lines
            guarded = ("BASH_VERSINFO" in code_part) or any("BASH_VERSINFO" in prev for prev in recent_nonempty[-6:])

            if not guarded:
                for label, rx in BASH4_CONSTRUCT_PATTERNS:
                    if rx.search(code_part):
                        violations.append(f"{rel}:{lineno}: unguarded Bash 4+/5+ construct ({label})")

            for label, rx in UUTILS_PATTERNS:
                if rx.search(code_part):
                    violations.append(f"{rel}:{lineno}: Ubuntu 26.04 uutils hazard ({label})")

            recent_nonempty.append(code_part)
            if hd_match:
                in_quoted_heredoc = hd_match.group(1)

        if has_stat_c and not has_stat_f:
            violations.append(f"{rel}: uses GNU 'stat -c' without a matching Darwin 'stat -f' branch")

    if violations:
        return False, "; ".join(violations[:5])
    return True, ""


def check_shellcheck(repo: Path) -> tuple[bool, str]:
    """Run pinned ShellCheck 0.11.0 with local-branch ruleset matching bin/fm-lint.sh."""
    sc = shutil.which("shellcheck") or os.path.expanduser("~/.local/bin/shellcheck")
    if not sc or not os.path.isfile(sc):
        return False, "shellcheck binary not found"
    pv = subprocess.run([sc, "--version"], capture_output=True, text=True, timeout=15)
    if "version: 0.11.0" not in pv.stdout:
        return False, f"expected pinned shellcheck 0.11.0, got: {pv.stdout.strip()[:120]}"
    cmd = [
        sc,
        "--norc",
        "--exclude=SC1091,SC2034,SC2153,SC2329",
        *[str(repo / rel) for rel in MUTABLE_SHELL_FILES],
    ]
    p = subprocess.run(cmd, cwd=str(repo), capture_output=True, text=True, timeout=60)
    if p.returncode != 0:
        return False, (p.stdout + p.stderr).strip()[:400]
    return True, ""


def run_contract_tests(repo: Path, test_list: list[str]) -> tuple[bool, dict[str, bool], list[dict[str, str]]]:
    """Run repo contract test suites in parallel inside the staged /tmp repo."""
    env = clean_test_env(repo)
    test_cases: dict[str, bool] = {}
    failures: list[dict[str, str]] = []

    def run_one(rel: str) -> tuple[str, bool, str]:
        try:
            p = subprocess.run(
                ["bash", str(repo / rel)],
                env=env,
                cwd=str(repo),
                capture_output=True,
                text=True,
                timeout=120,
            )
            if p.returncode == 0:
                return rel, True, ""
            tail = " | ".join([l.strip() for l in (p.stdout + "\n" + p.stderr).splitlines() if l.strip()][-3:])
            return rel, False, f"rc={p.returncode}: {tail[:240]}"
        except subprocess.TimeoutExpired:
            return rel, False, "timeout (>120s)"

    with ThreadPoolExecutor(max_workers=min(6, max(1, len(test_list)))) as ex:
        futs = [ex.submit(run_one, rel) for rel in test_list]
        for f in as_completed(futs):
            rel, ok, reason = f.result()
            cid = "test_" + Path(rel).stem.replace(".test", "").replace("-", "_")
            test_cases[cid] = ok
            if not ok:
                failures.append({"case_id": cid, "score": "fail", "reason": reason})

    return len(failures) == 0, test_cases, failures


def measure(repo_root: Path, *, mode: str, skip_tests: bool = False) -> dict[str, Any]:
    with tempfile.TemporaryDirectory(prefix=f"fm-sbr-eval-{mode}-") as td:
        base = Path(td)
        repo = base / "repo"
        fakebin = base / "fakebin"
        stage_repo(repo_root, repo)
        make_fakebin(fakebin)

        # Warm OS page cache once on throwaway home (not timed)
        warm_home = base / "warm-home"
        build_home_fixture(warm_home, mode=mode)
        warm_env = clean_env(warm_home, repo, fakebin)
        subprocess.run(
            ["bash", str(repo / "bin" / "fm-bootstrap.sh")],
            env=dict(warm_env, FM_BOOTSTRAP_DETECT_ONLY="1"),
            cwd=str(repo),
            capture_output=True,
            text=True,
            timeout=60,
        )

        # --- Stage 1: Local Bootstrap (fresh home so queued->in_flight reconcile runs) ---
        boot_home = base / "home-bootstrap"
        boot_fixture = build_home_fixture(boot_home, mode=mode)
        boot_env = clean_env(boot_home, repo, fakebin)
        boot_rc, boot_out, boot_err, boot_wall, boot_cpu = run_timed(
            ["bash", str(repo / "bin" / "fm-bootstrap.sh")],
            boot_env,
            repo,
        )
        # Detect-only diagnostic pass on the now-reconciled home
        det_env = dict(boot_env, FM_BOOTSTRAP_DETECT_ONLY="1")
        det_rc, det_out, _det_err, det_wall, det_cpu = run_timed(
            ["bash", str(repo / "bin" / "fm-bootstrap.sh")],
            det_env,
            repo,
        )

        # --- Stage 2: Session-Start Digest (fresh home) ---
        ss_home = base / "home-session-start"
        ss_fixture = build_home_fixture(ss_home, mode=mode)
        ss_env = clean_env(ss_home, repo, fakebin)
        ss_rc, ss_out, ss_err, ss_wall, ss_cpu = run_timed(
            ["bash", str(repo / "bin" / "fm-session-start.sh")],
            ss_env,
            repo,
        )

        # --- Stage 3: Inactive-Outcome Reconcile (startup scan + steady-state poll scan) ---
        ir_home = base / "home-inactive-reconcile"
        build_home_fixture(ir_home, mode=mode)
        ir_env = clean_env(ir_home, repo, fakebin)
        ir_s_rc, ir_s_out, ir_s_err, ir_s_wall, ir_s_cpu = run_timed(
            ["bash", str(repo / "bin" / "fm-inactive-reconcile.sh"), "scan", "--startup"],
            ir_env,
            repo,
        )
        ir_p_rc, ir_p_out, ir_p_err, ir_p_wall, ir_p_cpu = run_timed(
            ["bash", str(repo / "bin" / "fm-inactive-reconcile.sh"), "scan"],
            ir_env,
            repo,
        )
        ir_total_cpu = ir_s_cpu + ir_p_cpu
        ir_total_wall = ir_s_wall + ir_p_wall

        total_cpu = boot_cpu + ss_cpu + ir_total_cpu
        total_wall = boot_wall + ss_wall + ir_total_wall

        # --- Parity & Quality Degenerate Gates (untimed, after timed workload) ---
        cases: dict[str, bool] = {}
        worst_cases: list[dict[str, str]] = []

        boot_ok, boot_reason = check_bootstrap_parity(
            repo, boot_home, fakebin, boot_env, boot_rc, boot_out, boot_err, det_rc, det_out, boot_fixture, mode
        )
        cases["parity_bootstrap"] = boot_ok
        if not boot_ok:
            worst_cases.append({"case_id": "parity_bootstrap", "score": "fail", "reason": boot_reason[:240]})

        ss_ok, ss_reason = check_session_start_parity(repo, ss_env, ss_rc, ss_out, ss_err, ss_fixture, mode)
        cases["parity_session_start"] = ss_ok
        if not ss_ok:
            worst_cases.append({"case_id": "parity_session_start", "score": "fail", "reason": ss_reason[:240]})

        ir_ok, ir_reason = check_inactive_reconcile_parity(
            repo, ir_home, fakebin, ir_env, ir_s_rc, ir_s_out, ir_s_err, ir_p_rc, ir_p_out, ir_p_err
        )
        cases["parity_inactive_reconcile"] = ir_ok
        if not ir_ok:
            worst_cases.append({"case_id": "parity_inactive_reconcile", "score": "fail", "reason": ir_reason[:240]})

        port_ok, port_reason = check_portability_guard(repo)
        cases["portability_guard_mutable"] = port_ok
        if not port_ok:
            worst_cases.append({"case_id": "portability_guard_mutable", "score": "fail", "reason": port_reason[:240]})

        sc_ok, sc_reason = check_shellcheck(repo)
        cases["shellcheck_mutable"] = sc_ok
        if not sc_ok:
            worst_cases.append({"case_id": "shellcheck_mutable", "score": "fail", "reason": sc_reason[:240]})

        test_list = list(PRIMARY_CONTRACT_TESTS)
        if mode == "holdout":
            test_list.extend(HOLDOUT_EXTRA_CONTRACT_TESTS)
        if skip_tests:
            tests_ok = True
            test_cases: dict[str, bool] = {}
            test_failures: list[dict[str, str]] = []
        else:
            tests_ok, test_cases, test_failures = run_contract_tests(repo, test_list)
        cases.update(test_cases)
        worst_cases.extend(test_failures)

        return {
            "startup_reconcile_total_cpu_s": round(total_cpu, 6),
            "startup_reconcile_total_wall_s": round(total_wall, 6),
            "bootstrap_local_cpu_s": round(boot_cpu, 6),
            "bootstrap_local_wall_s": round(boot_wall, 6),
            "bootstrap_detect_cpu_s": round(det_cpu, 6),
            "bootstrap_detect_wall_s": round(det_wall, 6),
            "session_start_digest_cpu_s": round(ss_cpu, 6),
            "session_start_digest_wall_s": round(ss_wall, 6),
            "inactive_reconcile_startup_cpu_s": round(ir_s_cpu, 6),
            "inactive_reconcile_startup_wall_s": round(ir_s_wall, 6),
            "inactive_reconcile_poll_cpu_s": round(ir_p_cpu, 6),
            "inactive_reconcile_poll_wall_s": round(ir_p_wall, 6),
            "inactive_reconcile_total_cpu_s": round(ir_total_cpu, 6),
            "inactive_reconcile_total_wall_s": round(ir_total_wall, 6),
            "bootstrap_parity_passed": 1 if boot_ok else 0,
            "session_start_parity_passed": 1 if ss_ok else 0,
            "inactive_reconcile_parity_passed": 1 if ir_ok else 0,
            "portability_guard_passed": 1 if port_ok else 0,
            "contract_tests_passed": 1 if tests_ok else 0,
            "shellcheck_passed": 1 if sc_ok else 0,
            "contract_tests_count": len(test_cases),
            "cases": cases,
            "worst_cases": worst_cases[:5],
        }


def main() -> int:
    parser = argparse.ArgumentParser(description="Hermetic startup/bootstrap/reconcile CPU measurement harness")
    parser.add_argument("--repo-root", default=".", help="Path to firstmate repository root")
    parser.add_argument("--mode", choices=("primary", "holdout"), default="primary")
    parser.add_argument("--skip-tests", action="store_true", help="Skip repo contract tests (debug only)")
    args = parser.parse_args()
    result = measure(Path(args.repo_root).resolve(), mode=args.mode, skip_tests=args.skip_tests)
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
