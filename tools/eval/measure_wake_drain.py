#!/usr/bin/env python3
"""
Hermetic measurement harness for the `wake-drain-presentation-overhead` ce-optimize spec.

Measures CPU seconds and wall-clock seconds of `bin/fm-wake-drain.sh` across:
  - Warm steady-state empty-queue drain (`wake_drain_empty_cpu_s`, `wake_drain_empty_wall_s`)
  - Active-queue drain + acknowledgement (`wake_drain_active_*`, `wake_drain_ack_*`)
  - Combined cycle total (`wake_drain_total_cpu_s`, `wake_drain_total_wall_s`)
  - Cold empty-queue drain diagnostic (`wake_drain_cold_*`)
  - Per-phase timing diagnostics on the warm steady-state home

Runs completely inside an ephemeral /tmp directory with a staged copy of `bin/` and
`tests/`, synthetic git repo on `main`, and scrubbed environment variables so host
Firstmate daemons, state, and terminals are never touched.
"""

from __future__ import annotations

import argparse
import hashlib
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
    "bin/fm-wake-drain.sh",
    "bin/fm-classify-lib.sh",
    "bin/fm-wake-lib.sh",
    "bin/fm-guard.sh",
    "bin/fm-captain-hold.sh",
    "bin/fm-supervision-lib.sh",
    "bin/fm-tangle-lib.sh",
]

PRIMARY_CONTRACT_TESTS = [
    "tests/fm-wake-drain-latency.test.sh",
    "tests/fm-wake-drain-open-decisions.test.sh",
    "tests/fm-classify-decision-key.test.sh",
    "tests/fm-classify-corr-token.test.sh",
    "tests/fm-wake-ledger.test.sh",
    "tests/fm-guard-stale-banner.test.sh",
]

HOLDOUT_EXTRA_CONTRACT_TESTS = [
    "tests/fm-wake-drain-open-decisions-cursor.test.sh",
]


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


def clean_env(
    home: Path,
    repo: Path,
    *,
    supervision_model: str = "autoarm",
) -> dict[str, str]:
    """Build a hermetic environment free of ambient host Firstmate/terminal vars."""
    drop_prefixes = (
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
    env: dict[str, str] = {}
    for k, v in os.environ.items():
        if k.startswith(drop_prefixes) or k in ("TERM_PROGRAM",):
            continue
        env[k] = v
    local_bin = os.path.expanduser("~/.local/bin")
    base_path = env.get("PATH", "/usr/bin:/bin")
    env["PATH"] = f"{local_bin}:{base_path}" if os.path.isdir(local_bin) else base_path
    env["HOME"] = str(home)
    env["FM_HOME"] = str(home)
    env["FM_ROOT_OVERRIDE"] = str(repo)
    env["FM_STATE_OVERRIDE"] = str(home / "state")
    env["FM_DATA_OVERRIDE"] = str(home / "data")
    env["FM_CONFIG_OVERRIDE"] = str(home / "config")
    env["FM_PROJECTS_OVERRIDE"] = str(home / "projects")
    env["FM_SUPERVISION_MODEL"] = supervision_model
    return env


def clean_test_env(repo: Path) -> dict[str, str]:
    """Clean environment for running repo contract tests against the staged repo."""
    drop_prefixes = (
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
    env: dict[str, str] = {}
    for k, v in os.environ.items():
        if k.startswith(drop_prefixes) or k in ("TERM_PROGRAM",):
            continue
        env[k] = v
    local_bin = os.path.expanduser("~/.local/bin")
    base_path = env.get("PATH", "/usr/bin:/bin")
    env["PATH"] = f"{local_bin}:{base_path}" if os.path.isdir(local_bin) else base_path
    env["FM_ROOT_OVERRIDE"] = str(repo)
    return env


def stage_repo(src_repo: Path, dst_repo: Path) -> None:
    """Copy bin/ and tests/ into /tmp and init a clean git repo on main."""
    dst_repo.mkdir(parents=True, exist_ok=True)
    shutil.copytree(src_repo / "bin", dst_repo / "bin")
    shutil.copytree(src_repo / "tests", dst_repo / "tests")
    subprocess.run(["git", "init", "-q", "-b", "main", str(dst_repo)], check=True)
    subprocess.run(["git", "-C", str(dst_repo), "config", "user.email", "bench@example.com"], check=True)
    subprocess.run(["git", "-C", str(dst_repo), "config", "user.name", "Bench"], check=True)
    (dst_repo / ".gitignore").write_text("*\n!.gitignore\n", encoding="utf-8")
    subprocess.run(["git", "-C", str(dst_repo), "add", ".gitignore"], check=True)
    subprocess.run(["git", "-C", str(dst_repo), "commit", "-q", "-m", "init"], check=True)


def init_empty_home(home: Path, *, healthy_beacon: bool = True) -> int:
    """Create a clean isolated Firstmate home directory under /tmp."""
    for sub in ("state", "data", "config", "projects"):
        (home / sub).mkdir(parents=True, exist_ok=True)
    now = int(time.time())
    (home / "state" / ".lock").write_text(f"{os.getpid()}\nprimary-sess-001\n", encoding="utf-8")
    (home / "state" / ".wake-queue").write_text("", encoding="utf-8")
    if healthy_beacon:
        (home / "state" / ".last-watcher-beat").write_text(f"{now}\n", encoding="utf-8")
    (home / "config" / "primary-harness").write_text("claude\n", encoding="utf-8")
    return now


def snapshot_status_hashes(state_dir: Path) -> dict[str, str]:
    out: dict[str, str] = {}
    for p in sorted(state_dir.glob("*.status")):
        out[p.name] = hashlib.sha256(p.read_bytes()).hexdigest()
    return out


def parse_ack_command(stderr_text: str) -> tuple[str | None, str | None]:
    """Extract (--ack-through, --recovery-generation) from WAKE_ACK_REQUIRED stderr."""
    m = re.search(
        r"WAKE_ACK_REQUIRED:.*--ack-through\s+(\d+)\s+--recovery-generation\s+([A-Za-z0-9._-]+)",
        stderr_text,
    )
    if not m:
        return None, None
    return m.group(1), m.group(2)


def build_primary_home(home: Path) -> dict[str, Any]:
    """Build deterministic 12-task primary home fixture (10 ships + 2 scouts)."""
    now = init_empty_home(home, healthy_beacon=True)
    backlog_lines = ["# Backlog\n", "\n## In flight\n"]

    for i in range(1, 11):
        tid = f"ship-{i:02d}"
        (home / "state" / f"{tid}.meta").write_text(
            f"kind=ship\nharness=claude\nmode=pr\nproject=demo\nbranch=feat/{tid}\n"
            f"worktree={home}/wt-{tid}\nbackend=tmux\ntarget=fm-{tid}\nspawn_gen=s{now-1800}.{i}\n",
            encoding="utf-8",
        )
        lines = [f"working: step {k} for {tid}" for k in range(1, 45)]
        if i in (3, 7):
            lines.append(f"needs-decision [key=open-{i}]: pick approach for {tid}")
            lines.append(f"working: continuing unrelated work on {tid}")
        if i == 5:
            lines.append("needs-decision [key=closed-5]: old question")
            lines.append("resolved [key=closed-5]: answered earlier")
            lines.append("note: implemented agreed option for ship-05")
        (home / "state" / f"{tid}.status").write_text("\n".join(lines) + "\n", encoding="utf-8")
        backlog_lines.append(f"- [ ] {tid} - Implement feature {i} (repo: demo) (kind: ship)\n")

    for i in range(1, 3):
        tid = f"scout-{i:02d}"
        (home / "state" / f"{tid}.meta").write_text(
            f"kind=scout\nharness=claude\nmode=pr\nproject=demo\nbranch=scout/{tid}\n"
            f"worktree={home}/wt-{tid}\nbackend=tmux\ntarget=fm-{tid}\nspawn_gen=s{now-1800}.{20+i}\n",
            encoding="utf-8",
        )
        lines = [f"working: scouting area {k}" for k in range(1, 40)]
        if i == 1:
            lines.append("done: scout report ready")
        else:
            lines.append("blocked [key=blk-2]: awaiting credentials")
        (home / "state" / f"{tid}.status").write_text("\n".join(lines) + "\n", encoding="utf-8")
        backlog_lines.append(f"- [ ] {tid} - Scout area {i} (repo: demo) (kind: scout)\n")

    backlog_lines.append("\n## Queued\n")
    backlog_lines.append("- [ ] cap-hold-1 - Decide deployment region (hold: captain: region choice)\n")
    (home / "data" / "backlog.md").write_text("".join(backlog_lines), encoding="utf-8")

    return {
        "now": now,
        "task_count": 12,
        "initial_open_keys": [
            "ship-03 [key=open-3] needs-decision:",
            "ship-07 [key=open-7] needs-decision:",
            "scout-02 [key=blk-2] blocked:",
        ],
        "closed_key": "closed-5",
        "initial_note": "implemented agreed option for ship-05",
    }


def build_holdout_home(home: Path) -> dict[str, Any]:
    """Build distinct 20-task holdout home (14 ships + 4 scouts + 2 secondmates, deeper logs)."""
    now = init_empty_home(home, healthy_beacon=True)
    backlog_lines = ["# Backlog\n", "\n## In flight\n"]

    for i in range(1, 15):
        tid = f"hship-{i:02d}"
        (home / "state" / f"{tid}.meta").write_text(
            f"kind=ship\nharness=claude\nmode=pr\nproject=alpha\nbranch=feat/{tid}\n"
            f"worktree={home}/wt-{tid}\nbackend=tmux\ntarget=fm-{tid}\nspawn_gen=s{now-2400}.{i}\n",
            encoding="utf-8",
        )
        lines = [f"working: stage {k} for {tid}" for k in range(1, 80)]
        if i in (2, 9):
            lines.append(f"needs-decision [key=hopen-{i}]: select migration strategy for {tid}")
            lines.append(f"working: continuing tests on {tid}")
        if i in (4, 11):
            lines.append(f"needs-decision [key=hclosed-{i}]: old question {i}")
            lines.append(f"resolved [key=hclosed-{i}]: resolved earlier {i}")
        if i == 6:
            lines.append("note: initial holdout note for hship-06")
        (home / "state" / f"{tid}.status").write_text("\n".join(lines) + "\n", encoding="utf-8")
        backlog_lines.append(f"- [ ] {tid} - Holdout ship {i} (repo: alpha) (kind: ship)\n")

    for i in range(1, 5):
        tid = f"hscout-{i:02d}"
        (home / "state" / f"{tid}.meta").write_text(
            f"kind=scout\nharness=claude\nmode=pr\nproject=alpha\nbranch=scout/{tid}\n"
            f"worktree={home}/wt-{tid}\nbackend=tmux\ntarget=fm-{tid}\nspawn_gen=s{now-2400}.{30+i}\n",
            encoding="utf-8",
        )
        lines = [f"working: holdout scout pass {k}" for k in range(1, 60)]
        if i == 1:
            lines.append("done: holdout scout report ready")
        elif i == 2:
            lines.append("blocked [key=hblk-2]: holdout credentials required")
        (home / "state" / f"{tid}.status").write_text("\n".join(lines) + "\n", encoding="utf-8")
        backlog_lines.append(f"- [ ] {tid} - Holdout scout {i} (repo: alpha) (kind: scout)\n")

    for i, mname in enumerate(("mate-alpha", "mate-beta"), start=1):
        (home / "state" / f"{mname}.meta").write_text(
            f"kind=secondmate\nharness=claude\nmode=pr\nproject=alpha\nbranch=main\n"
            f"worktree={home}/{mname}\nbackend=tmux\ntarget=fm-{mname}\nspawn_gen=s{now-3600}.{50+i}\n",
            encoding="utf-8",
        )
        lines = [f"working: persistent secondmate log line {k}" for k in range(1, 250)]
        if mname == "mate-alpha":
            lines.append("needs-decision [key=mate-q1]: approve secondmate rollout")
            lines.append("working: routine heartbeat after decision")
        (home / "state" / f"{mname}.status").write_text("\n".join(lines) + "\n", encoding="utf-8")

    backlog_lines.append("\n## Queued\n")
    backlog_lines.append("- [ ] hcap-hold-1 - Holdout release window (hold: captain: pick window)\n")
    (home / "data" / "backlog.md").write_text("".join(backlog_lines), encoding="utf-8")

    return {
        "now": now,
        "task_count": 20,
        "initial_open_keys": [
            "hship-02 [key=hopen-2] needs-decision:",
            "hship-09 [key=hopen-9] needs-decision:",
            "hscout-02 [key=hblk-2] blocked:",
            "mate-alpha [key=mate-q1] needs-decision:",
        ],
        "closed_key": "hclosed-4",
        "initial_note": "initial holdout note for hship-06",
    }


def measure_phases(repo: Path, home: Path, env: dict[str, str]) -> dict[str, float]:
    """Measure per-phase breakdown on the warm home for diagnostics (never gated)."""
    probe = f"""
set -u
SCRIPT_DIR="{repo}/bin"
. "$SCRIPT_DIR/fm-wake-lib.sh"
. "$SCRIPT_DIR/fm-classify-lib.sh"
. "$SCRIPT_DIR/fm-line-cap-lib.sh"
. "$SCRIPT_DIR/fm-timeout-lib.sh"
. "$SCRIPT_DIR/fm-lease-lib.sh"
. "$SCRIPT_DIR/fm-supervision-engine-lib.sh"
. "$SCRIPT_DIR/fm-afk-contract.sh"
. "$SCRIPT_DIR/fm-wake-ledger-lib.sh"

t() {{ date +%s%N; }}
t0=$(t)
snap=$(status_presentation_snapshot "$STATE")
t1=$(t)
_unread=$(scan_unread_surface_snapshot "$STATE" "$snap")
t2=$(t)
while IFS=$'\\t' read -r task ep ident; do
  [ -n "$task" ] || continue
  receipt=$(status_outcome_backstop_cursor_offset "$STATE/$task.status")
  if [ "$receipt" -lt "$ep" ]; then
    status_snapshot_latest_event "$STATE/$task.status" "$ep" "$ident" || true
  fi
done <<< "$snap"
t3=$(t)
_open=$(scan_open_decisions_snapshot "$STATE" "$snap")
t4=$(t)
_div=$(fm_run_timed 20 "$SCRIPT_DIR/fm-captain-hold.sh" diverged 2>/dev/null || true)
t5=$(t)
ack=$(status_acknowledge_presented_snapshot "$STATE" "$snap" "")
status_commit_presentation_snapshot "$STATE" "$ack"
t6=$(t)
"$SCRIPT_DIR/fm-guard.sh" >/dev/null 2>&1 || true
t7=$(t)
printf '%s %s %s %s %s %s %s %s\\n' "$t0" "$t1" "$t2" "$t3" "$t4" "$t5" "$t6" "$t7"
"""
    rc, out, _err, _w, _c = run_timed(["bash", "-c", probe], env, repo, timeout=60)
    keys = [
        "phase_snapshot_ms",
        "phase_unread_ms",
        "phase_backstop_ms",
        "phase_open_decisions_ms",
        "phase_divergence_ms",
        "phase_ack_commit_ms",
        "phase_guard_ms",
    ]
    if rc != 0 or not out.strip():
        return {k: -1.0 for k in keys}
    parts = [int(x) for x in out.strip().splitlines()[-1].split()]
    if len(parts) != 8:
        return {k: -1.0 for k in keys}
    return {k: round((b - a) / 1e6, 2) for k, a, b in zip(keys, parts, parts[1:])}


def check_divergence_parity(repo: Path, tmp: Path) -> tuple[bool, str]:
    """Verify RECORD DIVERGENCE fires when a captain-held task is resolved in status log."""
    home = tmp / "parity-divergence"
    init_empty_home(home, healthy_beacon=True)
    (home / "state" / "ship-div.meta").write_text("kind=ship\nharness=claude\n", encoding="utf-8")
    env = clean_env(home, repo, supervision_model="autoarm")
    rc_h, _out_h, err_h, _wh, _ch = run_timed(
        [
            "bash",
            str(repo / "bin/fm-captain-hold.sh"),
            "hold",
            "cap-div-1",
            "--title",
            "Choose storage engine",
            "--reason",
            "engine choice",
            "--origin",
            "ship-div",
        ],
        env,
        repo,
        timeout=60,
    )
    if rc_h != 0:
        return False, f"hold setup rc={rc_h} err={err_h[:200]!r}"
    (home / "state" / "ship-div.status").write_text(
        "needs-decision [key=cap-div-1]: choose storage engine\n"
        "resolved [key=cap-div-1]: picked sqlite locally\n",
        encoding="utf-8",
    )
    rc, out, err, _w, _c = run_timed(["bash", str(repo / "bin/fm-wake-drain.sh")], env, repo, timeout=60)
    ok = (
        rc == 0
        and "RECORD DIVERGENCE" in out
        and "cap-div-1 [key=cap-div-1] reads resolved in ship-div's status log" in out
    )
    reason = "" if ok else f"rc={rc} out={out[:240]!r} err={err[:200]!r}"
    return ok, reason


def check_branch_outcomes_parity(repo: Path, tmp: Path) -> tuple[bool, str]:
    """Verify BRANCH OUTCOMES presentation and mark-read cursor under supervision-host."""
    home = tmp / "parity-branch-outcomes"
    now = init_empty_home(home, healthy_beacon=True)
    (home / "config" / "supervision-host").write_text("codex\n", encoding="utf-8")
    (home / "state" / "ship-bo.meta").write_text("kind=ship\nharness=claude\n", encoding="utf-8")
    (home / "state" / "ship-bo.status").write_text("working: active\n", encoding="utf-8")
    rows = [
        json.dumps({
            "seq": 1,
            "epoch": now - 120,
            "task": "ship-bo",
            "wake": "signal:ship-bo.status",
            "verdict": "captain",
            "summary": "PR ready for captain merge approval",
            "silent": False,
        }),
        json.dumps({
            "seq": 2,
            "epoch": now - 60,
            "task": "ship-bo",
            "wake": "signal:ship-bo.status",
            "verdict": "routine",
            "summary": "routine visible progress update",
            "silent": False,
        }),
        json.dumps({
            "seq": 3,
            "epoch": now - 30,
            "task": "ship-bo",
            "wake": "signal:ship-bo.status",
            "verdict": "routine",
            "summary": "silent internal check",
            "silent": True,
        }),
    ]
    (home / "state" / "branch-outcomes.jsonl").write_text("\n".join(rows) + "\n", encoding="utf-8")
    env = clean_env(home, repo, supervision_model="autoarm")
    rc1, out1, err1, _w, _c = run_timed(["bash", str(repo / "bin/fm-wake-drain.sh")], env, repo, timeout=60)
    if rc1 != 0:
        return False, f"drain1 rc={rc1} err={err1[:200]!r}"
    cond1 = (
        "BRANCH OUTCOMES (" in out1
        and "PR ready for captain merge approval" in out1
        and "mark-processed --through 1" in out1
        and "routine visible progress update" in out1
        and "silent internal check" not in out1
    )
    if not cond1:
        return False, f"drain1 missing expected branch outcomes: out={out1[:300]!r}"

    # Second drain: routine row must not repeat; unprocessed captain row must persist
    rc2, out2, err2, _w, _c = run_timed(["bash", str(repo / "bin/fm-wake-drain.sh")], env, repo, timeout=60)
    cond2 = (
        rc2 == 0
        and "PR ready for captain merge approval" in out2
        and "routine visible progress update" not in out2
    )
    if not cond2:
        return False, f"drain2 failed cursor semantics: rc={rc2} out={out2[:300]!r} err={err2[:200]!r}"
    return True, ""


def check_watcher_guard_parity(repo: Path, tmp: Path) -> tuple[bool, str]:
    """Verify WATCHER DOWN fires on absent beacon and stays quiet when healthy."""
    home = tmp / "parity-guard"
    now = init_empty_home(home, healthy_beacon=False)
    (home / "state" / "ship-g1.meta").write_text("kind=ship\nharness=claude\n", encoding="utf-8")
    (home / "state" / "ship-g1.status").write_text("working: busy\n", encoding="utf-8")
    env = clean_env(home, repo, supervision_model="autoarm")
    rc1, _out1, err1, _w, _c = run_timed(["bash", str(repo / "bin/fm-wake-drain.sh")], env, repo, timeout=60)
    if rc1 != 0 or "WATCHER DOWN" not in err1:
        return False, f"expected WATCHER DOWN on absent beacon: rc={rc1} err={err1[:200]!r}"

    # Now restore fresh beacon -> guard must stay quiet
    (home / "state" / ".last-watcher-beat").write_text(f"{now}\n", encoding="utf-8")
    rc2, _out2, err2, _w, _c = run_timed(["bash", str(repo / "bin/fm-wake-drain.sh")], env, repo, timeout=60)
    if rc2 != 0 or "WATCHER DOWN" in err2 or "WARNING: watcher" in err2:
        return False, f"expected quiet stderr on healthy beacon: rc={rc2} err={err2[:200]!r}"
    return True, ""


def check_shellcheck(repo: Path) -> tuple[bool, str]:
    """Run pinned ShellCheck 0.11.0 with local-branch ruleset matching bin/fm-lint.sh."""
    sc = shutil.which("shellcheck") or os.path.expanduser("~/.local/bin/shellcheck")
    if not os.path.isfile(sc):
        return False, "shellcheck binary not found"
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
    """Run selected repo contract tests against the staged /tmp repo."""
    env = clean_test_env(repo)
    case_results: dict[str, bool] = {}
    failures: list[dict[str, str]] = []
    all_ok = True
    for rel in test_list:
        case_id = Path(rel).name
        try:
            p = subprocess.run(
                ["bash", str(repo / rel)],
                env=env,
                cwd=str(repo),
                capture_output=True,
                text=True,
                timeout=120,
            )
            ok = p.returncode == 0
            case_results[case_id] = ok
            if not ok:
                all_ok = False
                tail = (p.stdout + "\n" + p.stderr).strip().splitlines()[-3:]
                failures.append({"case_id": case_id, "score": f"rc={p.returncode}", "reason": " | ".join(tail)[:240]})
        except subprocess.TimeoutExpired:
            case_results[case_id] = False
            all_ok = False
            failures.append({"case_id": case_id, "score": "timeout", "reason": "exceeded 120s"})
    return all_ok, case_results, failures


def run_eval(repo_root: Path, mode: str, skip_tests: bool) -> dict[str, Any]:
    cases: dict[str, bool] = {}
    worst_cases: list[dict[str, str]] = []

    with tempfile.TemporaryDirectory(prefix="fm-wake-eval-") as td:
        tmp = Path(td)
        repo = tmp / "repo"
        stage_repo(repo_root, repo)

        home = tmp / "home-main"
        spec_fx = build_holdout_home(home) if mode == "holdout" else build_primary_home(home)
        env = clean_env(home, repo, supervision_model="autoarm")
        drain_bin = str(repo / "bin/fm-wake-drain.sh")

        # Step A: Cold empty-queue drain (primes presentation & decision cursors)
        rc_cold, out_cold, err_cold, cold_wall, cold_cpu = run_timed(["bash", drain_bin], env, repo)
        cold_ok = rc_cold == 0 and spec_fx["initial_note"] in out_cold and "UNREAD STATUS" in out_cold
        cases["cold_drain_primes_cursors"] = cold_ok
        if not cold_ok:
            worst_cases.append({
                "case_id": "cold_drain_primes_cursors",
                "score": f"rc={rc_cold}",
                "reason": f"cold drain failed or missed initial unread note; err={err_cold[:180]!r}",
            })

        # Step B: Warm steady-state empty-queue drain (PRIMARY/REQUIRED TIMED)
        hashes_before = snapshot_status_hashes(home / "state")
        rc_empty, out_empty, err_empty, empty_wall, empty_cpu = run_timed(["bash", drain_bin], env, repo)
        hashes_after = snapshot_status_hashes(home / "state")

        empty_reasons: list[str] = []
        if rc_empty != 0:
            empty_reasons.append(f"rc={rc_empty}")
        if err_empty.strip():
            empty_reasons.append(f"unexpected stderr={err_empty.strip()[:140]!r}")
        if "OPEN DECISIONS" not in out_empty:
            empty_reasons.append("missing OPEN DECISIONS header")
        for expected_key in spec_fx["initial_open_keys"]:
            if expected_key not in out_empty:
                empty_reasons.append(f"missing {expected_key}")
        if spec_fx["closed_key"] in out_empty:
            empty_reasons.append(f"closed key {spec_fx['closed_key']} resurfaced")
        if "UNREAD STATUS" in out_empty or spec_fx["initial_note"] in out_empty:
            empty_reasons.append("already-presented unread note replayed")
        if (home / "state" / ".wake-queue").read_bytes() != b"":
            empty_reasons.append("empty queue mutated")
        if hashes_before != hashes_after:
            empty_reasons.append("status files mutated")
        cursor_path = home / "state" / ".status-presentation-cursor"
        if not cursor_path.is_file() or len(cursor_path.read_text(encoding="utf-8").splitlines()) != spec_fx["task_count"]:
            empty_reasons.append("presentation cursor missing or wrong task count")

        parity_empty_ok = len(empty_reasons) == 0 and cold_ok
        cases["parity_empty"] = parity_empty_ok
        if not parity_empty_ok:
            worst_cases.append({
                "case_id": "parity_empty",
                "score": "fail",
                "reason": "; ".join(empty_reasons)[:240] or "cold drain failed",
            })

        # Step C: Active-queue drain + Step D: Active-queue ack (PRIMARY/REQUIRED TIMED)
        now = int(time.time())
        if mode == "holdout":
            with open(home / "state" / "hship-01.status", "a", encoding="utf-8") as fh:
                fh.write("note: holdout unread note during active wake\n")
            with open(home / "state" / "hship-03.status", "a", encoding="utf-8") as fh:
                fh.write("needs-decision [key=hapi-v2]: pick holdout schema\n")
            q_lines = [
                f"{now}\t1\tsignal\thship-01.status\thship-01.status",
                f"{now}\t2\tsignal\thship-01.status\thship-01.status",
                f"{now}\t3\tsignal\thship-03.status\thship-03.status",
                f"{now}\t4\tsignal\thship-02.status\thship-02.status",
                f"{now}\t5\tcheck\tcustom:holdout-ping\tholdout health ping",
                f"{now}\t6\tsignal\tmate-alpha.status\tmate-alpha.status",
                f"{now}\t7\tsignal\thscout-01.status\thscout-01.status",
                f"{now}\t8\tsignal\thship-05.status\thship-05.status",
            ]
            # Reserve rows 7 & 8 for a live branch grant so main must preserve them
            pid_ident = subprocess.check_output(
                ["bash", "-c", f'. "{repo}/bin/fm-wake-lib.sh"; fm_pid_identity "{os.getpid()}"'],
                env=env,
                cwd=str(repo),
                text=True,
            ).strip()
            (home / "state" / ".branch-eligible-rows").write_text("7\n8\n", encoding="utf-8")
            (home / "state" / ".branch-eligible-owner").write_text(
                f"fm-branch-eligible-owner-v1\n{os.getpid()}\n{pid_ident}\nhgen-001\n",
                encoding="utf-8",
            )
            expected_ack_seq = "6"
            expected_unread = "hship-01 note: holdout unread note during active wake"
            expected_new_decision = "hship-03 [key=hapi-v2] needs-decision:"
        else:
            with open(home / "state" / "ship-01.status", "a", encoding="utf-8") as fh:
                fh.write("note: progress update for active wake\n")
            with open(home / "state" / "ship-02.status", "a", encoding="utf-8") as fh:
                fh.write("needs-decision [key=api-v2]: pick payload format\n")
            q_lines = [
                f"{now}\t1\tsignal\tship-01.status\tship-01.status",
                f"{now}\t2\tsignal\tship-01.status\tship-01.status",
                f"{now}\t3\tsignal\tship-02.status\tship-02.status",
                f"{now}\t4\tcheck\tcustom:health\tperiodic health ping",
                f"{now}\t5\tsignal\tscout-01.status\tscout-01.status",
            ]
            expected_ack_seq = "5"
            expected_unread = "ship-01 note: progress update for active wake"
            expected_new_decision = "ship-02 [key=api-v2] needs-decision:"

        (home / "state" / ".wake-queue").write_text("\n".join(q_lines) + "\n", encoding="utf-8")
        rc_act, out_act, err_act, act_wall, act_cpu = run_timed(["bash", drain_bin], env, repo)
        ack_seq, ack_gen = parse_ack_command(err_act)

        active_reasons: list[str] = []
        if rc_act != 0:
            active_reasons.append(f"active drain rc={rc_act}")
        if ack_seq != expected_ack_seq or not ack_gen:
            active_reasons.append(f"bad WAKE_ACK_REQUIRED: seq={ack_seq!r} gen={ack_gen!r} err={err_act[:160]!r}")
        if "UNREAD STATUS" not in out_act or expected_unread not in out_act:
            active_reasons.append("active drain missed unread status note")
        if expected_new_decision not in out_act:
            active_reasons.append("active drain missed newly appended open decision")
        for expected_key in spec_fx["initial_open_keys"]:
            if expected_key not in out_act:
                active_reasons.append(f"active drain lost open decision {expected_key}")
        if mode == "holdout" and "hscout-01.status" in out_act.splitlines()[:8]:
            active_reasons.append("main drained branch-reserved row 7")

        ack_wall = 0.0
        ack_cpu = 0.0
        if ack_seq and ack_gen:
            rc_ack, _out_ack, err_ack, ack_wall, ack_cpu = run_timed(
                ["bash", drain_bin, "--ack-through", ack_seq, "--recovery-generation", ack_gen],
                env,
                repo,
            )
            if rc_ack != 0:
                active_reasons.append(f"ack rc={rc_ack} err={err_ack[:140]!r}")
            remaining_q = (home / "state" / ".wake-queue").read_text(encoding="utf-8").splitlines()
            if mode == "holdout":
                if len(remaining_q) != 2:
                    active_reasons.append(f"holdout ack left {len(remaining_q)} rows instead of 2 branch-held rows")
                # Clear branch grant so follow-up verification drain can see quiet state cleanly
                (home / "state" / ".branch-eligible-rows").unlink(missing_ok=True)
                (home / "state" / ".branch-eligible-owner").unlink(missing_ok=True)
                (home / "state" / ".wake-queue").write_text("", encoding="utf-8")
            else:
                if remaining_q:
                    active_reasons.append(f"ack left {len(remaining_q)} unconsumed rows")
            ledger = home / "state" / "wake-ledger.tsv"
            if not ledger.is_file() or "\tack\t" not in ledger.read_text(encoding="utf-8"):
                active_reasons.append("wake ledger missing ack entry")

            # Verify non-replay on follow-up drain
            rc_post, out_post, _err_post, _pw, _pc = run_timed(["bash", drain_bin], env, repo)
            if rc_post != 0 or expected_unread in out_post or expected_new_decision not in out_post:
                active_reasons.append("post-ack drain replayed unread note or dropped open decision")

        parity_active_ok = len(active_reasons) == 0
        cases["parity_active"] = parity_active_ok
        if not parity_active_ok:
            worst_cases.append({
                "case_id": "parity_active",
                "score": "fail",
                "reason": "; ".join(active_reasons)[:240],
            })

        # Step E: Diagnostic phase breakdown on warm steady-state home
        phase_diag = measure_phases(repo, home, env)

        # Step F: Edge-case parity gates
        div_ok, div_reason = check_divergence_parity(repo, tmp)
        cases["parity_divergence"] = div_ok
        if not div_ok:
            worst_cases.append({"case_id": "parity_divergence", "score": "fail", "reason": div_reason[:240]})

        bo_ok, bo_reason = check_branch_outcomes_parity(repo, tmp)
        cases["parity_branch_outcomes"] = bo_ok
        if not bo_ok:
            worst_cases.append({"case_id": "parity_branch_outcomes", "score": "fail", "reason": bo_reason[:240]})

        guard_ok, guard_reason = check_watcher_guard_parity(repo, tmp)
        cases["parity_watcher_guard"] = guard_ok
        if not guard_ok:
            worst_cases.append({"case_id": "parity_watcher_guard", "score": "fail", "reason": guard_reason[:240]})

        sc_ok, sc_reason = check_shellcheck(repo)
        cases["shellcheck_mutable"] = sc_ok
        if not sc_ok:
            worst_cases.append({"case_id": "shellcheck_mutable", "score": "fail", "reason": sc_reason[:240]})

        # Step G: Repo contract tests
        test_list = list(PRIMARY_CONTRACT_TESTS)
        if mode == "holdout":
            test_list.extend(HOLDOUT_EXTRA_CONTRACT_TESTS)
        if skip_tests:
            tests_ok = True
            test_cases = {}
            test_failures = []
        else:
            tests_ok, test_cases, test_failures = run_contract_tests(repo, test_list)
        cases.update(test_cases)
        worst_cases.extend(test_failures)

        total_cpu = round(empty_cpu + act_cpu + ack_cpu, 6)
        total_wall = round(empty_wall + act_wall + ack_wall, 6)

        if not worst_cases:
            # Report the 3 slowest phases so Phase 2 hypotheses see cost centers directly
            ranked = sorted(phase_diag.items(), key=lambda kv: kv[1], reverse=True)[:3]
            for pname, pms in ranked:
                worst_cases.append({
                    "case_id": pname,
                    "score": f"{pms:.1f}ms",
                    "reason": f"top warm empty-queue phase ({pms:.1f} ms)",
                })

        return {
            "mode": mode,
            "wake_drain_total_cpu_s": total_cpu,
            "wake_drain_total_wall_s": total_wall,
            "wake_drain_empty_cpu_s": round(empty_cpu, 6),
            "wake_drain_empty_wall_s": round(empty_wall, 6),
            "wake_drain_active_cpu_s": round(act_cpu, 6),
            "wake_drain_active_wall_s": round(act_wall, 6),
            "wake_drain_ack_cpu_s": round(ack_cpu, 6),
            "wake_drain_ack_wall_s": round(ack_wall, 6),
            "wake_drain_cold_cpu_s": round(cold_cpu, 6),
            "wake_drain_cold_wall_s": round(cold_wall, 6),
            "parity_empty_ok": 1 if parity_empty_ok else 0,
            "parity_active_ok": 1 if parity_active_ok else 0,
            "parity_divergence_ok": 1 if div_ok else 0,
            "parity_branch_outcomes_ok": 1 if bo_ok else 0,
            "parity_watcher_guard_ok": 1 if guard_ok else 0,
            "contract_tests_passed": 1 if tests_ok else 0,
            "shellcheck_passed": 1 if sc_ok else 0,
            "contract_tests_count": len(test_cases),
            **phase_diag,
            "cases": cases,
            "worst_cases": worst_cases[:5],
        }


def main() -> int:
    parser = argparse.ArgumentParser(description="Hermetic wake-drain measurement harness")
    parser.add_argument("--repo-root", default=".", help="Path to firstmate repository root")
    parser.add_argument("--mode", choices=("primary", "holdout"), default="primary")
    parser.add_argument("--skip-tests", action="store_true", help="Skip repo contract tests (debug only)")
    args = parser.parse_args()

    repo_root = Path(args.repo_root).resolve()
    result = run_eval(repo_root, args.mode, args.skip_tests)
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
