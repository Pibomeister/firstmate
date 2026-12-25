#!/usr/bin/env python3
"""Read-only no-mistakes SQLite status snapshot helper.

Invoked by bin/fm-nm-run-lib.sh (load, overview, status-run, ci-log, batch) and
bin/fm-ready-pr-discovery.sh (ready-pr-preload). Opens <NM_HOME>/state.sqlite
strictly read-only (?mode=ro + PRAGMA query_only=ON) behind schema-version and
required-column guards, validates every row before caching, writes private
0600/0700 cache and preload artifacts without following symlinks, and exits
non-zero on any guard, readability, or ambiguity failure so callers fail closed
to the no-mistakes CLI.
"""

import datetime
import fcntl
import json
import os
import re
import sqlite3
import stat
import sys
import tempfile
import time
from contextlib import closing
from pathlib import Path

REQUIRED_COLUMNS = {
    "repos": {"id", "working_path"},
    "runs": {
        "id", "repo_id", "branch", "status", "head_sha", "pr_url",
        "gates_json", "error", "awaiting_agent_since", "created_at",
    },
    "step_results": {
        "run_id", "step_name", "step_order", "status", "duration_ms",
        "findings_json", "log_path", "last_activity_at", "last_activity",
        "override_reason", "skip_reason",
    },
}
KNOWN_RUN_STATUSES = {
    "pending", "running", "fixing", "ci", "awaiting_approval",
    "fix_review", "completed", "failed", "cancelled", "checks_passed_released",
    "handed_off",
}
TERMINAL_RUN_STATUSES = (
    "completed", "failed", "cancelled", "checks_passed_released", "handed_off",
)
KNOWN_STEP_STATUSES = {
    "pending", "running", "fixing", "awaiting_approval", "fix_review",
    "completed", "failed", "cancelled", "skipped",
}
GATE_STEP_STATUSES = ("awaiting_approval", "fix_review")
CI_MARKER_RE = re.compile(
    r"CI checks passed|repository declares no CI \(no_ci: true\)|"
    r"no CI checks reported - still monitoring|no CI checks reported yet|"
    r"checks failed|issues detected|CI checks running"
)
DEFAULT_STEP_QUIET_WARNING = "10m"
GO_DURATION_UNITS = {
    "ns": 1e-9, "us": 1e-6, "\u00b5s": 1e-6, "\u03bcs": 1e-6,
    "ms": 1e-3, "s": 1.0, "m": 60.0, "h": 3600.0,
}
GO_DURATION_PART_RE = re.compile(r"([0-9]*\.?[0-9]+)(ns|us|\u00b5s|\u03bcs|ms|s|m|h)")
RUN_ID_RE = re.compile(r"[A-Za-z0-9_-]+")
STATUS_RE = re.compile(r"[a-z_-]+")
HEAD_SHA_RE = re.compile(r"[a-fA-F0-9]{7,40}")
UNSAFE_TOKEN_RE = re.compile(r"[\x00-\x20\x7f]")
SECTION_PREFIX = "__FM_NM_SECTION_"
MAX_CI_LOG_FULL_BYTES = 1048576
MAX_CI_LOG_MARKER_BYTES = 8 * 1048576
MAX_SNAPSHOT_CACHE_BYTES = 16 * 1048576


def parse_go_duration(text: str) -> float:
    text = text.strip()
    if not text:
        raise ValueError("empty duration")
    pos, total = 0, 0.0
    for m in GO_DURATION_PART_RE.finditer(text):
        if m.start() != pos:
            raise ValueError("invalid duration")
        total += float(m.group(1)) * GO_DURATION_UNITS[m.group(2)]
        pos = m.end()
    if pos != len(text):
        raise ValueError("invalid duration")
    return total


def load_step_quiet_warning(db_path: str) -> float:
    value = DEFAULT_STEP_QUIET_WARNING
    config_path = os.path.join(os.path.dirname(db_path), "config.yaml")
    if os.path.isfile(config_path):
        with open(config_path, "r", encoding="utf-8") as fh:
            for raw in fh:
                m = re.match(r"step_quiet_warning\s*:\s*(.*?)\s*(?:#.*)?$", raw.rstrip("\n"))
                if m:
                    value = m.group(1).strip().strip("\"'")
    seconds = parse_go_duration(value)
    if seconds <= 0:
        raise ValueError("non-positive step_quiet_warning")
    return seconds


def is_fresh(captured_at, ttl: float, ref_now: float) -> bool:
    if ttl < 0 or isinstance(captured_at, bool) or not isinstance(captured_at, (int, float)):
        return False
    age = ref_now - float(captured_at)
    return -60 <= age <= ttl


def load_cached_snapshot(snap_path: str, db_real: str, expected_schema_ver: int, expected_user_ver: int):
    if not snap_path or os.path.islink(snap_path):
        return None
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(snap_path, flags)
    except OSError:
        return None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_size > MAX_SNAPSHOT_CACHE_BYTES:
            os.close(fd)
            return None
    except OSError:
        os.close(fd)
        return None
    try:
        with os.fdopen(fd, "rb") as fh:
            raw = fh.read(MAX_SNAPSHOT_CACHE_BYTES + 1)
        if len(raw) > MAX_SNAPSHOT_CACHE_BYTES:
            return None
        snap = json.loads(raw.decode("utf-8"))
    except (OSError, ValueError, UnicodeError):
        return None
    if (not isinstance(snap, dict)
            or snap.get("schema_version") != expected_schema_ver
            or snap.get("db_user_version") != expected_user_ver
            or snap.get("db_path") != db_real
            or not isinstance(snap.get("repos"), dict)
            or not isinstance(snap.get("repo_snapshots"), dict)):
        return None
    return snap


def summarize_findings(findings_json: str, gate: bool):
    try:
        data = json.loads(findings_json) if findings_json else []
        summary = ""
        if isinstance(data, dict):
            items = data.get("findings")
            if items is None:
                items = []
            if gate and isinstance(data.get("summary"), str):
                summary = data["summary"]
        else:
            items = data
        if not isinstance(items, list):
            raise ValueError("invalid findings list")
    except (ValueError, TypeError):
        return None, None, ""
    return len(items), (items if gate else []), summary


def overview_status_word(raw_st: str) -> str:
    if raw_st == "checks_passed_released":
        return "completed"
    if raw_st in ("fixing", "ci", "awaiting_approval", "fix_review"):
        return "running"
    return raw_st


def validate_repo_runs(repo_runs) -> None:
    if not isinstance(repo_runs, list):
        raise ValueError("invalid runs list")
    for r in repo_runs:
        if not isinstance(r, dict):
            raise ValueError("invalid run row")
        rid = r.get("id")
        br = r.get("branch")
        st = r.get("status")
        head_sha = r.get("head_sha")
        pr_url = r.get("pr_url")
        if (not isinstance(rid, str) or not RUN_ID_RE.fullmatch(rid)
                or not isinstance(br, str) or not br or UNSAFE_TOKEN_RE.search(br)
                or not isinstance(st, str) or not STATUS_RE.fullmatch(st)
                or st not in KNOWN_RUN_STATUSES
                or not isinstance(head_sha, str) or not HEAD_SHA_RE.fullmatch(head_sha)):
            raise ValueError("invalid run row")
        if pr_url is not None:
            if not isinstance(pr_url, str) or UNSAFE_TOKEN_RE.search(pr_url.strip()):
                raise ValueError("invalid run row")
            if re.search(r"[\x00-\x1f\x7f]", pr_url):
                raise ValueError("invalid run row")


def resolve_git_layout(wt: str):
    top = ""
    common = ""
    cur = os.path.abspath(wt)
    while True:
        dot_git = os.path.join(cur, ".git")
        if os.path.isdir(dot_git):
            top = cur
            common = dot_git
            break
        if os.path.isfile(dot_git):
            try:
                with open(dot_git, "r", encoding="utf-8", errors="replace") as fh:
                    first = fh.readline().strip()
                if first.startswith("gitdir:"):
                    gdir = first[7:].strip()
                    if not os.path.isabs(gdir):
                        gdir = os.path.normpath(os.path.join(cur, gdir))
                    top = cur
                    cfile = os.path.join(gdir, "commondir")
                    if os.path.isfile(cfile):
                        with open(cfile, "r", encoding="utf-8", errors="replace") as cfh:
                            crel = cfh.readline().strip()
                        common = crel if os.path.isabs(crel) else os.path.normpath(os.path.join(gdir, crel))
                    else:
                        common = gdir
                    break
            except OSError:
                pass
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent
    return top, common


def get_worktree_candidates(wt: str, git_layout):
    candidates = []

    def add_cand(p: str):
        if not p:
            return
        for v in (p, os.path.realpath(p)):
            if v and v not in candidates:
                candidates.append(v)

    top, common = git_layout
    add_cand(top)
    add_cand(wt)
    if common and os.path.basename(os.path.normpath(common)) == ".git":
        add_cand(os.path.dirname(os.path.normpath(common)))
    return candidates


def connect_ro(db_real: str):
    uri = Path(db_real).as_uri() + "?mode=ro"
    db = sqlite3.connect(uri, uri=True, timeout=30)
    try:
        db.execute("PRAGMA query_only = ON")
    except sqlite3.Error:
        db.close()
        raise
    return db


def nm_layout_repo_ids(candidates, git_layout):
    paths = [cand for cand in candidates if cand]
    _, common = git_layout
    if common:
        paths.append(common)
        try:
            paths.append(os.path.realpath(common))
        except OSError:
            pass
    ids = []
    for path in paths:
        parts = os.path.normpath(path).split(os.sep)
        for i, part in enumerate(parts):
            rid = ""
            if part == "worktrees" and i + 2 < len(parts):
                rid = parts[i + 1]
            elif part == "repos" and i + 1 < len(parts):
                name = parts[i + 1]
                if name.endswith(".git") and name != ".git":
                    rid = name[:-4]
            if rid and rid not in ids:
                ids.append(rid)
    return ids


def worktree_dir_confirms(db, repo_id: str, candidates) -> bool:
    cols = {
        row[1]
        for row in db.execute("PRAGMA table_info(runs)").fetchall()
        if len(row) > 1 and isinstance(row[1], str)
    }
    if "worktree_dir" not in cols:
        return False
    cand = set()
    for path in candidates:
        if not path:
            continue
        cand.add(os.path.normpath(path))
        try:
            cand.add(os.path.realpath(path))
        except OSError:
            pass
    if not cand:
        return False
    for (wdir,) in db.execute(
        "SELECT worktree_dir FROM runs WHERE repo_id = ? AND worktree_dir IS NOT NULL AND worktree_dir != ''",
        (repo_id,),
    ):
        if not isinstance(wdir, str) or not wdir:
            continue
        if os.path.normpath(wdir) in cand:
            return True
        try:
            if os.path.realpath(wdir) in cand:
                return True
        except OSError:
            continue
    return False


def resolve_repo_id(repos_map: dict, candidates, git_layout, db=None):
    by_exact = {}
    by_real = {}
    for rid, wpath in repos_map.items():
        if not isinstance(wpath, str) or not wpath:
            continue
        by_exact.setdefault(wpath, []).append(rid)
        by_real.setdefault(os.path.realpath(wpath), []).append(rid)

    ambiguous = False
    for cand in candidates:
        exact = by_exact.get(cand, [])
        if len(exact) > 1:
            ambiguous = True
        elif len(exact) == 1:
            return exact[0]
        real = by_real.get(cand, [])
        if len(real) > 1:
            ambiguous = True
        elif len(real) == 1:
            return real[0]
    if ambiguous or db is None:
        return None
    ids = nm_layout_repo_ids(candidates, git_layout)
    if len(ids) != 1 or ids[0] not in repos_map:
        return None
    if not worktree_dir_confirms(db, ids[0], candidates):
        return None
    return ids[0]


def capture_repo_from_sqlite(db_real: str, expected_user_ver: int, candidates, git_layout):
    with closing(connect_ro(db_real)) as db:
        db.execute("BEGIN")
        u_row = db.execute("PRAGMA user_version").fetchone()
        if not u_row or not isinstance(u_row[0], int) or u_row[0] != expected_user_ver:
            raise ValueError("schema user_version mismatch")
        for tbl_row in db.execute(
            "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('schema_version', 'schema_migrations')"
        ).fetchall():
            tname = tbl_row[0]
            v_rows = db.execute(f"SELECT * FROM {tname}").fetchall()
            for v_row in v_rows:
                if v_row and str(v_row[0]) != str(expected_user_ver):
                    raise ValueError("schema version table mismatch")
        for table_name, req_cols in REQUIRED_COLUMNS.items():
            cols = {
                row[1]
                for row in db.execute(f"PRAGMA table_info({table_name})").fetchall()
                if len(row) > 1 and isinstance(row[1], str)
            }
            if not req_cols.issubset(cols):
                raise ValueError(f"missing required columns on {table_name}")
        repos = {}
        for repo_id, working_path in db.execute("SELECT id, working_path FROM repos").fetchall():
            if not isinstance(repo_id, str) or not isinstance(working_path, str) or not working_path:
                raise ValueError("invalid repo row")
            repos[repo_id] = working_path

        repo_id = resolve_repo_id(repos, candidates, git_layout, db)
        if not repo_id:
            return repos, None, None

        runs = []
        newest_by_branch = {}
        newest_active_by_branch = {}
        for r in db.execute(
            "SELECT id, branch, status, head_sha, pr_url, gates_json, "
            "error, awaiting_agent_since, created_at "
            "FROM runs WHERE repo_id = ? ORDER BY created_at DESC, id DESC",
            (repo_id,),
        ).fetchall():
            rid, br, st, head_sha, pr_url, gates_json, err, awaiting, created_at = r
            runs.append({
                "id": rid,
                "repo_id": repo_id,
                "branch": br,
                "status": st,
                "head_sha": head_sha,
                "pr_url": pr_url if isinstance(pr_url, str) else "",
                "gates_json": gates_json if isinstance(gates_json, str) else "",
                "error": err if isinstance(err, str) else "",
                "awaiting_agent_since": int(awaiting) if isinstance(awaiting, int) else 0,
                "created_at": created_at,
            })
            if isinstance(rid, str) and isinstance(br, str):
                newest_by_branch.setdefault(br, rid)
                if isinstance(st, str) and overview_status_word(st) in ("pending", "running"):
                    newest_active_by_branch.setdefault(br, rid)

        rendered_ids = sorted(set(newest_by_branch.values()) | set(newest_active_by_branch.values()))
        steps_by_run = {rid: [] for rid in rendered_ids}
        for start in range(0, len(rendered_ids), 500):
            part = rendered_ids[start:start + 500]
            for srow in db.execute(
                "SELECT run_id, step_name, step_order, status, duration_ms, findings_json, "
                "log_path, last_activity_at, last_activity, override_reason, skip_reason "
                f"FROM step_results WHERE run_id IN ({','.join('?' * len(part))}) "
                "ORDER BY run_id, step_order ASC",
                part,
            ).fetchall():
                sstatus = srow[3] if isinstance(srow[3], str) else ""
                fcount, gate_findings, gate_summary = summarize_findings(
                    srow[5] if isinstance(srow[5], str) else "", sstatus in GATE_STEP_STATUSES
                )
                steps_by_run[srow[0]].append({
                    "step_name": srow[1] if isinstance(srow[1], str) else "",
                    "step_order": int(srow[2]) if isinstance(srow[2], int) else 0,
                    "status": sstatus,
                    "duration_ms": int(srow[4]) if isinstance(srow[4], int) and srow[4] >= 0 else 0,
                    "findings_count": fcount,
                    "gate_findings": gate_findings,
                    "gate_summary": gate_summary,
                    "log_path": srow[6] if isinstance(srow[6], str) else "",
                    "last_activity_at": int(srow[7]) if isinstance(srow[7], int) else 0,
                    "last_activity": srow[8] if isinstance(srow[8], str) else "",
                    "override_reason": srow[9] if isinstance(srow[9], str) else "",
                    "skip_reason": srow[10] if isinstance(srow[10], str) else "",
                })
        for run in runs:
            if run["id"] in steps_by_run:
                run["steps"] = steps_by_run[run["id"]]

    return repos, repo_id, runs


_NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)


def _ensure_private_dir(path: str) -> None:
    if os.path.islink(path):
        raise OSError(f"refusing symlinked directory: {path}")
    os.makedirs(path, mode=0o700, exist_ok=True)
    if os.path.islink(path) or not os.path.isdir(path):
        raise OSError(f"not a regular directory: {path}")


def _write_private_text(path: str, content: str) -> None:
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | _NOFOLLOW, 0o600)
    try:
        try:
            os.fchmod(fd, 0o600)
        except OSError:
            pass
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fd = -1
            fh.write(content)
    finally:
        if fd >= 0:
            os.close(fd)


def _open_private_lock(path: str):
    fd = os.open(path, os.O_RDWR | os.O_CREAT | _NOFOLLOW, 0o600)
    try:
        try:
            os.fchmod(fd, 0o600)
        except OSError:
            pass
        return os.fdopen(fd, "a+", encoding="utf-8")
    except Exception:
        os.close(fd)
        raise


def write_snapshot_atomic(snap_path: str, snap: dict) -> None:
    if not snap_path or os.path.islink(snap_path):
        return
    tmp_path = ""
    fd = -1
    try:
        parent = os.path.dirname(snap_path)
        if parent:
            os.makedirs(parent, exist_ok=True)
        base = os.path.basename(snap_path) or "nm-snapshot"
        fd, tmp_path = tempfile.mkstemp(prefix=f".{base}.tmp.", dir=parent or ".")
        try:
            os.fchmod(fd, 0o600)
        except OSError:
            pass
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fd = -1
            json.dump(snap, fh, ensure_ascii=False)
        os.replace(tmp_path, snap_path)
        tmp_path = ""
    except OSError:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass
        if tmp_path:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass


def read_fresh_repo(snapshot_file: str, db_real: str, candidates, git_layout,
                    expected_schema_ver: int, expected_user_ver: int, ttl: float):
    now = time.time()
    snap = load_cached_snapshot(snapshot_file, db_real, expected_schema_ver, expected_user_ver)
    if snap is None or not is_fresh(snap.get("repos_captured_at"), ttl, now):
        return None
    repo_id = resolve_repo_id(snap["repos"], candidates, git_layout)
    if not repo_id:
        try:
            with closing(connect_ro(db_real)) as confirm_db:
                repo_id = resolve_repo_id(snap["repos"], candidates, git_layout, confirm_db)
        except (sqlite3.Error, OSError, ValueError):
            return None
    entry = snap["repo_snapshots"].get(repo_id) if repo_id else None
    if not isinstance(entry, dict) or not is_fresh(entry.get("captured_at"), ttl, now) or not isinstance(entry.get("runs"), list):
        return None
    validate_repo_runs(entry["runs"])
    return snap["repos"], repo_id, entry["runs"], now


# Seconds this process may still spend waiting for the snapshot lock, across
# every repository it reads. Other homes share the lock, so a slow holder must
# not use up the caller's own time limit.
_lock_wait_left = 1.0


def acquire_snapshot_lock(snapshot_file: str):
    global _lock_wait_left
    if not snapshot_file:
        return None
    try:
        parent = os.path.dirname(snapshot_file)
        if parent:
            os.makedirs(parent, exist_ok=True)
        lock_fh = _open_private_lock(f"{snapshot_file}.lock")
    except OSError:
        return None
    while True:
        try:
            fcntl.flock(lock_fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            return lock_fh
        except BlockingIOError:
            if _lock_wait_left <= 0:
                break
        except OSError:
            break
        time.sleep(0.05)
        _lock_wait_left -= 0.05
    lock_fh.close()
    return None


def load_or_capture_repo(wt: str, snapshot_file: str, db_real: str,
                         expected_schema_ver: int, expected_user_ver: int, ttl: float):
    """Serve a fresh cached repository without the lock, else capture it.

    Only the lock holder writes the snapshot; a reader that cannot get the lock
    in time reads the database directly and leaves the snapshot alone.
    """
    git_layout = resolve_git_layout(wt)
    candidates = get_worktree_candidates(wt, git_layout)
    cache_args = (snapshot_file, db_real, candidates, git_layout, expected_schema_ver, expected_user_ver, ttl)
    cached = read_fresh_repo(*cache_args)
    if cached is not None:
        return cached
    lock_fh = acquire_snapshot_lock(snapshot_file)
    try:
        if lock_fh is not None:
            cached = read_fresh_repo(*cache_args)
            if cached is not None:
                return cached
        repos, repo_id, repo_runs = capture_repo_from_sqlite(db_real, expected_user_ver, candidates, git_layout)
        now = time.time()
        if not repo_id:
            return None, None, None, now
        validate_repo_runs(repo_runs)
        if lock_fh is not None:
            snap = load_cached_snapshot(snapshot_file, db_real, expected_schema_ver, expected_user_ver)
            kept = {}
            if snap is not None:
                for kid, kentry in snap["repo_snapshots"].items():
                    if kid != repo_id and kid in repos and isinstance(kentry, dict) and is_fresh(kentry.get("captured_at"), ttl, now):
                        kept[kid] = kentry
            kept[repo_id] = {"captured_at": now, "runs": repo_runs}
            write_snapshot_atomic(snapshot_file, {
                "schema_version": expected_schema_ver,
                "db_user_version": expected_user_ver,
                "db_path": db_real,
                "repos_captured_at": now,
                "repos": repos,
                "repo_snapshots": kept,
            })
        return repos, repo_id, repo_runs, now
    finally:
        if lock_fh is not None:
            lock_fh.close()


def clean_scalar(val: str) -> str:
    return val.replace("\r", " ").replace("\n", " ").replace(",", "_").replace('"', "'").strip()


def format_overview(repo_path: str, repo_runs: list) -> str:
    lines = [
        f"repo: {json.dumps(repo_path, ensure_ascii=False)}",
        f"count: {len(repo_runs)} of {len(repo_runs)} total",
        f"runs[{len(repo_runs)}]{{id,branch,status,head,pr}}:",
    ]
    for r in repo_runs:
        ov_st = overview_status_word(r["status"])
        row_vals = [r["id"], r["branch"], ov_st, r["head_sha"], r.get("pr_url") or ""]
        lines.append("  " + ",".join(json.dumps(v, ensure_ascii=False) for v in row_vals))
    return "\n".join(lines)


def format_run_detail(run: dict, step_quiet_after: float, now: float) -> str:
    rid = run["id"]
    br = run["branch"]
    raw_st = run["status"]
    if raw_st not in KNOWN_RUN_STATUSES:
        raise ValueError("invalid run row")
    st = "completed" if raw_st == "checks_passed_released" else raw_st
    head_sha = run["head_sha"]
    pr_url = run.get("pr_url") or ""
    awaiting = int(run.get("awaiting_agent_since") or 0)
    steps = run.get("steps")
    if not isinstance(steps, list):
        raise ValueError("run steps not captured")
    gates_json = run.get("gates_json") or ""

    lines = [
        f'id: {json.dumps(rid, ensure_ascii=False)}',
        f'branch: {json.dumps(br, ensure_ascii=False)}',
        f'status: {json.dumps(st, ensure_ascii=False)}',
    ]

    gate_step = ""
    gate_status = ""
    gate_findings = []
    gate_summary = ""
    for s in steps:
        sname = s.get("step_name") or ""
        sst = s.get("status") or ""
        if sst not in KNOWN_STEP_STATUSES or not sname:
            raise ValueError("invalid step row")
        if not isinstance(s.get("findings_count"), int):
            raise ValueError("invalid findings_json")
        if not gate_step and sst in GATE_STEP_STATUSES:
            gate_step = sname
            gate_status = sst
            gate_findings = s.get("gate_findings")
            gate_summary = s.get("gate_summary") or ""
            if not isinstance(gate_findings, list):
                raise ValueError("invalid findings_json")

    if not gate_step and gates_json and gates_json not in ("{}", "[]"):
        gdata = json.loads(gates_json)
        if isinstance(gdata, dict):
            gate_step = str(gdata.get("step") or "")
            gate_status = str(gdata.get("status") or "")
            gate_summary = str(gdata.get("summary") or "")
            if isinstance(gdata.get("findings"), list):
                gate_findings = gdata["findings"]

    is_terminal = raw_st in TERMINAL_RUN_STATUSES
    if not is_terminal and (awaiting > 0 or gate_step or gate_status in GATE_STEP_STATUSES):
        if awaiting > 0:
            elapsed = max(0, int(now) - awaiting)
            lines.append(f"awaiting_agent: parked {elapsed}s")

    lines.append(f'head: {json.dumps(head_sha[:8], ensure_ascii=False)}')
    lines.append(f'head_sha: {json.dumps(head_sha, ensure_ascii=False)}')
    if pr_url:
        lines.append(f'pr: {json.dumps(pr_url, ensure_ascii=False)}')

    if is_terminal:
        if raw_st == "failed":
            outcome = "failed"
        elif raw_st == "cancelled":
            outcome = "cancelled"
        elif raw_st == "handed_off":
            outcome = "handed-off"
        elif raw_st == "checks_passed_released":
            outcome = "checks-passed"
        else:
            has_override = any(bool((s.get("override_reason") or "").strip()) for s in steps)
            has_skip = any(
                (s.get("step_name") in ("pr", "ci"))
                and s.get("status") == "skipped"
                and bool((s.get("skip_reason") or "").strip())
                for s in steps
            )
            if has_override:
                outcome = "passed-with-override"
            elif has_skip:
                outcome = "passed-with-skips"
            else:
                outcome = "passed"
        lines.append(f"outcome: {outcome}")

    if steps:
        lines.append(f"steps[{len(steps)}]{{step,status,findings,duration_ms}}:")
        for s in steps:
            dur = int(s.get("duration_ms") or 0)
            lines.append(f'  {clean_scalar(s["step_name"])},{clean_scalar(s["status"])},{s["findings_count"]},{dur}')

    active_steps = [s for s in steps if s.get("status") in ("running", "fixing")]
    if active_steps and not is_terminal:
        lines.append(f"active_steps[{len(active_steps)}]{{step,status,round,last_activity}}:")
        for s in active_steps:
            last_act = (s.get("last_activity") or "").replace("\r", " ").replace("\n", " ").strip()
            last_at = int(s.get("last_activity_at") or 0)
            if "quiet" not in last_act and last_at > 0 and (now - last_at) > step_quiet_after:
                last_act = f"quiet: {last_act or 'running'}"
            elif not last_act:
                last_act = "running"
            lines.append(
                f'  {clean_scalar(s["step_name"])},{clean_scalar(s["status"])},starting,{json.dumps(last_act, ensure_ascii=False)}'
            )

    if not is_terminal and (gate_step or gate_status in GATE_STEP_STATUSES):
        lines.append("gate:")
        if gate_step:
            lines.append(f'  step: {json.dumps(gate_step, ensure_ascii=False)}')
        if gate_status:
            lines.append(f'  status: {json.dumps(gate_status, ensure_ascii=False)}')
        if gate_summary:
            lines.append(f'  summary: {json.dumps(gate_summary, ensure_ascii=False)}')
        if gate_findings:
            lines.append(f"  findings[{len(gate_findings)}]{{id,severity,file,action,description}}:")
            for idx, f in enumerate(gate_findings, 1):
                if not isinstance(f, dict):
                    continue
                fid = clean_scalar(str(f.get("id") or f"f{idx}"))
                sev = clean_scalar(str(f.get("severity") or "warning"))
                ffile = clean_scalar(str(f.get("file") or ""))
                raw_act = f.get("action")
                if raw_act is None:
                    raw_act = f.get("authority") or ""
                act = clean_scalar(str(raw_act))
                desc = str(f.get("description") or "").replace("\r", " ").replace("\n", " ").strip()
                lines.append(f'    {fid},{sev},{ffile},{act},{json.dumps(desc, ensure_ascii=False)}')

    return "\n".join(lines)


def format_created_at(val) -> str:
    if isinstance(val, (int, float)) or (isinstance(val, str) and re.fullmatch(r"[0-9]+", val.strip())):
        ts = int(val)
        dt = datetime.datetime.fromtimestamp(ts)
        return dt.strftime("%Y-%m-%d %H:%M")
    if isinstance(val, str):
        m = re.match(r"^([0-9]{4}-[0-9]{2}-[0-9]{2})[T ]([0-9]{2}:[0-9]{2})", val.strip())
        if m:
            return f"{m.group(1)} {m.group(2)}"
    raise ValueError("invalid created_at")


def ci_log_candidates(run: dict, db_real: str):
    nm_home = os.path.dirname(db_real)
    candidates = []
    for s in run.get("steps") or []:
        if s.get("step_name") == "ci":
            lp = (s.get("log_path") or "").strip()
            if lp:
                candidates.append(lp)
    default_log = os.path.join(nm_home, "logs", run["id"], "ci.log")
    if default_log not in candidates:
        candidates.append(default_log)
    return candidates


def _open_confined_ci_log(path: str, db_real: str):
    """Open a regular non-symlink CI log confined strictly under <NM_HOME>/logs."""
    if not path or "\x00" in path or os.path.islink(path):
        return None, None
    logs_root = os.path.realpath(os.path.join(os.path.dirname(db_real), "logs"))
    try:
        real_path = os.path.realpath(path)
        if os.path.commonpath([logs_root, real_path]) != logs_root or real_path == logs_root:
            return None, None
    except ValueError:
        return None, None
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(path, flags)
    except OSError:
        return None, None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            os.close(fd)
            return None, None
        return fd, st
    except OSError:
        os.close(fd)
        return None, None


def read_ci_log_marker(run: dict, db_real: str) -> str:
    if not run:
        return ""
    for path in ci_log_candidates(run, db_real):
        if "\x00" in path:
            return ""
        if not os.path.lexists(path):
            continue
        fd, st = _open_confined_ci_log(path, db_real)
        if fd is None:
            return ""
        try:
            if st.st_size > MAX_CI_LOG_MARKER_BYTES:
                os.close(fd)
                return ""
            last_match = ""
            total = 0
            with os.fdopen(fd, "rb") as fh:
                while True:
                    raw_ln = fh.readline(MAX_CI_LOG_MARKER_BYTES - total + 1)
                    if not raw_ln:
                        break
                    total += len(raw_ln)
                    if total > MAX_CI_LOG_MARKER_BYTES:
                        return ""
                    ln = raw_ln.decode("utf-8", errors="replace").rstrip("\r\n")
                    if CI_MARKER_RE.search(ln):
                        last_match = ln
            if last_match:
                return last_match
        except OSError:
            return ""
    return ""


def read_ci_log_full(run: dict, db_real: str):
    if not run:
        return None
    for path in ci_log_candidates(run, db_real):
        if "\x00" in path:
            return None
        if not os.path.lexists(path):
            continue
        fd, st = _open_confined_ci_log(path, db_real)
        if fd is None:
            return None
        try:
            if st.st_size > MAX_CI_LOG_FULL_BYTES:
                os.close(fd)
                return None
            with os.fdopen(fd, "rb") as fh:
                raw = fh.read(MAX_CI_LOG_FULL_BYTES + 1)
            if len(raw) > MAX_CI_LOG_FULL_BYTES:
                return None
            return raw.decode("utf-8", errors="replace")
        except OSError:
            return None
    return None


def find_run_in_snapshot(wt: str, snap_path: str, db_real: str, run_id: str,
                         expected_schema_ver: int, expected_user_ver: int, ttl: float, now: float):
    snap = load_cached_snapshot(snap_path, db_real, expected_schema_ver, expected_user_ver)
    if snap is None or not is_fresh(snap.get("repos_captured_at"), ttl, now):
        return None, None
    git_layout = resolve_git_layout(wt)
    candidates = get_worktree_candidates(wt, git_layout)
    repo_id = resolve_repo_id(snap["repos"], candidates, git_layout)
    if not repo_id:
        return None, None
    entry = snap["repo_snapshots"].get(repo_id)
    if not isinstance(entry, dict) or not is_fresh(entry.get("captured_at"), ttl, now):
        return None, None
    runs_list = entry.get("runs")
    if not isinstance(runs_list, list):
        return None, None
    for r in runs_list:
        if isinstance(r, dict) and r.get("id") == run_id:
            validate_repo_runs(runs_list)
            return r, runs_list
    return None, None


def format_runs_list(repo_runs: list, runs_limit: int) -> str:
    if runs_limit <= 0:
        return ""
    lines = []
    for r in repo_runs[:runs_limit]:
        ov_st = overview_status_word(r["status"])
        br = r["branch"]
        sha7 = r["head_sha"][:7]
        dt_str = format_created_at(r.get("created_at"))
        pr = (r.get("pr_url") or "").strip()
        if pr.startswith("https://"):
            lines.append(f"{ov_st} {br} {sha7} {dt_str} {pr}")
        else:
            lines.append(f"{ov_st} {br} {sha7} {dt_str}")
    return "\n".join(lines)


def select_branch_snapshot(branch: str, repo_runs: list, step_quiet_after: float, now: float, db_real: str):
    branch_runs = [r for r in repo_runs if r["branch"] == branch]
    if not branch_runs:
        status_out = f"current_branch: {json.dumps(branch, ensure_ascii=False)}\nruns_on_current_branch: 0"
        return status_out, "", "", ""
    selected_run = branch_runs[0]
    selected_id = selected_run["id"]
    selected_out = format_run_detail(selected_run, step_quiet_after, now)
    active_branch_runs = [
        r for r in branch_runs
        if overview_status_word(r["status"]) in ("pending", "running")
    ]
    status_run = active_branch_runs[0] if active_branch_runs else selected_run
    status_out = format_run_detail(status_run, step_quiet_after, now)
    ci_log_out = read_ci_log_marker(selected_run, db_real)
    return status_out, selected_id, selected_out, ci_log_out


def get_repo_bundle(wt: str, snapshot_file: str, db_real: str,
                    expected_schema_ver: int, expected_user_ver: int, ttl: float, snap_cache: dict):
    git_layout = resolve_git_layout(wt)
    candidates = get_worktree_candidates(wt, git_layout)
    cached_bundle = snap_cache.get(db_real)
    if cached_bundle is not None:
        c_repos, c_entries, c_now = cached_bundle
        cid = resolve_repo_id(c_repos, candidates, git_layout)
        if cid and cid in c_entries:
            return c_repos, cid, c_entries[cid], c_now
    repos, repo_id, repo_runs, now = load_or_capture_repo(
        wt, snapshot_file, db_real, expected_schema_ver, expected_user_ver, ttl
    )
    if not repo_id or repo_runs is None:
        return None, None, None, now
    if db_real not in snap_cache:
        snap_cache[db_real] = (repos, {}, now)
    snap_cache[db_real][1][repo_id] = repo_runs
    return repos, repo_id, repo_runs, now


def cmd_load(argv) -> int:
    wt, branch, runs_limit_s, snapshot_file, database, schema_ver_s, user_ver_s, ttl_s = argv
    runs_limit = int(runs_limit_s)
    expected_schema_ver = int(schema_ver_s)
    expected_user_ver = int(user_ver_s)
    ttl = float(ttl_s)
    db_real = os.path.realpath(database)
    step_quiet_after = load_step_quiet_warning(db_real)
    repos, repo_id, repo_runs, now = load_or_capture_repo(
        wt, snapshot_file, db_real, expected_schema_ver, expected_user_ver, ttl
    )
    if not repo_id:
        return 1
    repo_path = repos[repo_id]
    overview_out = format_overview(repo_path, repo_runs)
    status_out, selected_id, selected_out, ci_log_out = select_branch_snapshot(
        branch, repo_runs, step_quiet_after, now, db_real
    )
    runs_list_out = format_runs_list(repo_runs, runs_limit)

    for sec in (status_out, overview_out, selected_id, selected_out, runs_list_out, ci_log_out):
        if sec and any(ln.startswith(SECTION_PREFIX) for ln in sec.splitlines()):
            return 1

    print("__FM_NM_SECTION_STATUS__")
    if status_out:
        print(status_out)
    print("__FM_NM_SECTION_OVERVIEW__")
    if overview_out:
        print(overview_out)
    print("__FM_NM_SECTION_SELECTED_ID__")
    if selected_id:
        print(selected_id)
    print("__FM_NM_SECTION_SELECTED__")
    if selected_out:
        print(selected_out)
    print("__FM_NM_SECTION_RUNS_LIST__")
    if runs_list_out:
        print(runs_list_out)
    print("__FM_NM_SECTION_CI_LOG__")
    if ci_log_out:
        print(ci_log_out)
    print("__FM_NM_SECTION_END__")
    return 0


def cmd_overview(argv) -> int:
    wt, snapshot_file, database, schema_ver_s, user_ver_s, ttl_s = argv
    expected_schema_ver = int(schema_ver_s)
    expected_user_ver = int(user_ver_s)
    ttl = float(ttl_s)
    db_real = os.path.realpath(database)
    load_step_quiet_warning(db_real)
    repos, repo_id, repo_runs, _ = load_or_capture_repo(
        wt, snapshot_file, db_real, expected_schema_ver, expected_user_ver, ttl
    )
    if not repo_id:
        return 1
    print(format_overview(repos[repo_id], repo_runs))
    return 0


def resolve_target_run(run_id: str, wt: str, snapshot_file: str, db_real: str,
                       expected_schema_ver: int, expected_user_ver: int, ttl: float):
    now = time.time()
    target_run, _ = find_run_in_snapshot(
        wt, snapshot_file, db_real, run_id, expected_schema_ver, expected_user_ver, ttl, now
    )
    if target_run is None:
        _, repo_id, repo_runs, now = load_or_capture_repo(
            wt, snapshot_file, db_real, expected_schema_ver, expected_user_ver, ttl
        )
        if not repo_id or not repo_runs:
            return None, now
        for r in repo_runs:
            if r.get("id") == run_id:
                target_run = r
                break
    return target_run, now


def cmd_status_run(argv) -> int:
    run_id, wt, snapshot_file, database, schema_ver_s, user_ver_s, ttl_s = argv
    expected_schema_ver = int(schema_ver_s)
    expected_user_ver = int(user_ver_s)
    ttl = float(ttl_s)
    db_real = os.path.realpath(database)
    step_quiet_after = load_step_quiet_warning(db_real)
    target_run, now = resolve_target_run(
        run_id, wt, snapshot_file, db_real, expected_schema_ver, expected_user_ver, ttl
    )
    if target_run is None:
        return 1
    print(format_run_detail(target_run, step_quiet_after, now))
    return 0


def cmd_ci_log(argv) -> int:
    run_id, wt, snapshot_file, database, schema_ver_s, user_ver_s, ttl_s = argv
    expected_schema_ver = int(schema_ver_s)
    expected_user_ver = int(user_ver_s)
    ttl = float(ttl_s)
    db_real = os.path.realpath(database)
    target_run, _ = resolve_target_run(
        run_id, wt, snapshot_file, db_real, expected_schema_ver, expected_user_ver, ttl
    )
    if target_run is None or not isinstance(target_run.get("steps"), list):
        return 1
    content = read_ci_log_full(target_run, db_real)
    if content is None:
        return 1
    sys.stdout.write(content)
    return 0


def format_select_result(branch: str, repo_runs: list) -> str:
    b_runs = [r for r in repo_runs if r["branch"] == branch]
    if not b_runs:
        return "absent"
    ids = ", ".join(r["id"] for r in b_runs)
    first_id = b_runs[0]["id"]
    first_st = overview_status_word(b_runs[0]["status"])
    live = sum(1 for r in b_runs if overview_status_word(r["status"]) in ("pending", "running"))
    if first_st in ("running", "pending") and live > 1:
        return f"unknown|competing live runs; run ids: {ids}"
    return f"selected|{first_id}|{first_st}|{ids}"


def run_batch_lines(lines, snapshot_file: str, expected_schema_ver: int,
                    expected_user_ver: int, ttl: float, out_dir: str) -> int:
    _ensure_private_dir(out_dir)
    quiet_cache = {}
    snap_cache = {}
    overview_cache = {}
    runs_list_cache = {}

    for raw_line in lines:
        line = raw_line.rstrip("\r\n")
        if not line:
            continue
        parts = line.split("\t")
        if len(parts) not in (4, 5):
            continue
        key, wt, branch, database = parts[:4]
        runs_limit = int(parts[4]) if len(parts) == 5 and parts[4].isdigit() else 50
        if not re.fullmatch(r"[A-Za-z0-9_-]+", key) or not wt or not branch or not database:
            continue
        if not os.path.isfile(database) or not os.access(database, os.R_OK):
            continue
        try:
            db_real = os.path.realpath(database)
            if db_real not in quiet_cache:
                quiet_cache[db_real] = load_step_quiet_warning(db_real)
            step_quiet_after = quiet_cache[db_real]

            repos, repo_id, repo_runs, now = get_repo_bundle(
                wt, snapshot_file, db_real, expected_schema_ver, expected_user_ver, ttl, snap_cache
            )
            if not repo_id or repo_runs is None:
                continue

            ov_key = (db_real, repo_id)
            if ov_key not in overview_cache:
                overview_cache[ov_key] = format_overview(repos[repo_id], repo_runs)
            overview_out = overview_cache[ov_key]

            rl_key = (db_real, repo_id, runs_limit)
            if rl_key not in runs_list_cache:
                runs_list_cache[rl_key] = format_runs_list(repo_runs, runs_limit)
            runs_list_out = runs_list_cache[rl_key]

            status_out, selected_id, selected_out, ci_log_out = select_branch_snapshot(
                branch, repo_runs, step_quiet_after, now, db_real
            )
            select_out = format_select_result(branch, repo_runs)

            for suffix, val in (
                ("status", status_out),
                ("overview", overview_out),
                ("selected_id", selected_id),
                ("selected", selected_out),
                ("select", select_out),
                ("runs_list", runs_list_out),
                ("ci_log", ci_log_out),
                ("meta", f"{wt}\t{branch}\t{database}\t{runs_limit}\t{int(now)}"),
            ):
                _write_private_text(os.path.join(out_dir, f"{key}.{suffix}"), val)
            _write_private_text(os.path.join(out_dir, f"{key}.ok"), "1\n")
        except Exception:
            continue
    return 0


def cmd_batch(argv) -> int:
    snapshot_file, schema_ver_s, user_ver_s, ttl_s, out_dir = argv
    return run_batch_lines(
        sys.stdin, snapshot_file, int(schema_ver_s), int(user_ver_s), float(ttl_s), out_dir
    )


def cmd_ready_pr_preload(argv) -> int:
    snapshot_file, schema_ver_s, user_ver_s, ttl_s, out_dir = argv
    expected_schema_ver = int(schema_ver_s)
    expected_user_ver = int(user_ver_s)
    ttl = float(ttl_s)
    _ensure_private_dir(out_dir)
    quiet_cache = {}
    snap_cache = {}
    db_conns = {}

    def preload_live_runs(run_dir: str, database: str, db_real: str, repo_runs: list,
                          step_quiet_after: float, now: float) -> None:
        for r in repo_runs:
            try:
                if overview_status_word(r["status"]) not in ("pending", "running"):
                    continue
                rid = r["id"]
                if not re.fullmatch(r"[A-Za-z0-9_-]+", rid):
                    continue
                if not isinstance(r.get("steps"), list):
                    continue
                detail = format_run_detail(r, step_quiet_after, now)
                _write_private_text(os.path.join(out_dir, f"run.{rid}.status"), detail)
                _write_private_text(os.path.join(out_dir, f"run.{rid}.meta"), f"{run_dir}\t{database}")
                _write_private_text(os.path.join(out_dir, f"run.{rid}.status.ok"), "1\n")
                ci_marker = read_ci_log_marker(r, db_real)
                if ci_marker:
                    _write_private_text(os.path.join(out_dir, f"run.{rid}.ci_log"), ci_marker)
                    _write_private_text(os.path.join(out_dir, f"run.{rid}.ci_log.ok"), "1\n")
            except Exception:
                continue

    try:
        for raw_line in sys.stdin:
            line = raw_line.rstrip("\r\n")
            if not line:
                continue
            parts = line.split("\t")
            if len(parts) != 4:
                continue
            key, name, clone, database = parts
            if not re.fullmatch(r"[A-Za-z0-9_-]+", key) or not name or not clone or not database:
                continue
            if not os.path.isfile(database) or not os.access(database, os.R_OK):
                continue
            try:
                db_real = os.path.realpath(database)
                if db_real not in quiet_cache:
                    quiet_cache[db_real] = load_step_quiet_warning(db_real)
                step_quiet_after = quiet_cache[db_real]

                repos, repo_id, repo_runs, now = get_repo_bundle(
                    clone, snapshot_file, db_real, expected_schema_ver, expected_user_ver, ttl, snap_cache
                )
                if not repo_id or repo_runs is None:
                    continue
                gate_repo = repos[repo_id]
                overview_out = format_overview(gate_repo, repo_runs)
                _write_private_text(os.path.join(out_dir, f"{key}.overview"), overview_out)
                _write_private_text(os.path.join(out_dir, f"{key}.meta"), f"{clone}\t{database}")
                _write_private_text(os.path.join(out_dir, f"{key}.ok"), "1\n")

                preload_live_runs(clone, database, db_real, repo_runs, step_quiet_after, now)

                if os.path.isabs(gate_repo):
                    try:
                        conn = db_conns.get(db_real)
                        if conn is None:
                            conn = connect_ro(db_real)
                            db_conns[db_real] = conn
                        conn.execute("BEGIN")
                        try:
                            repo_u = conn.execute(
                                "SELECT upstream_url FROM repos WHERE working_path = ?",
                                (gate_repo,),
                            ).fetchall()
                            sib_rows = None
                            if len(repo_u) == 1:
                                sib_rows = conn.execute(
                                    "SELECT repos.working_path, runs.id, runs.branch, runs.status, runs.head_sha FROM runs "
                                    "JOIN repos ON repos.id = runs.repo_id WHERE repos.upstream_url = ? AND repos.working_path != ? "
                                    "AND runs.status IN ('pending', 'running') "
                                    "ORDER BY repos.working_path, runs.created_at DESC, runs.id DESC",
                                    (repo_u[0][0], gate_repo),
                                ).fetchall()
                        finally:
                            conn.rollback()
                        if sib_rows is not None:
                            valid_sibs = True
                            out_sibs = []
                            sib_paths = []
                            for row in sib_rows:
                                if (not all(isinstance(v, str) for v in row) or not os.path.isabs(row[0])
                                        or re.search(r"[\t\n]", row[0]) or not re.fullmatch(r"[A-Za-z0-9_-]+", row[1])
                                        or re.search(r"[\t\n]", row[2]) or not re.fullmatch(r"[a-fA-F0-9]{7,40}", row[4])):
                                    valid_sibs = False
                                    break
                                if not row[0].endswith("/projects/" + name):
                                    out_sibs.append("\t".join(row))
                                    if row[0] not in sib_paths:
                                        sib_paths.append(row[0])
                            if valid_sibs:
                                _write_private_text(
                                    os.path.join(out_dir, f"{key}.siblings"),
                                    "\n".join(out_sibs) + ("\n" if out_sibs else ""),
                                )
                                _write_private_text(os.path.join(out_dir, f"{key}.siblings.ok"), "1\n")
                                for sp in sib_paths:
                                    if os.path.isdir(sp):
                                        try:
                                            _, s_rid, s_runs, s_now = get_repo_bundle(
                                                sp, snapshot_file, db_real, expected_schema_ver, expected_user_ver, ttl, snap_cache
                                            )
                                            if s_rid and s_runs is not None:
                                                preload_live_runs(sp, database, db_real, s_runs, step_quiet_after, s_now)
                                        except Exception:
                                            continue
                    except (OSError, sqlite3.Error, ValueError):
                        pass
            except Exception:
                continue
    finally:
        for conn in db_conns.values():
            try:
                conn.close()
            except Exception:
                pass
    return 0


_CROCKFORD_B32 = {
    ch: idx for idx, ch in enumerate("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
}


def _ulid_epoch(run_id: str):
    if len(run_id) < 10:
        return None
    val = 0
    for ch in run_id[:10]:
        d = _CROCKFORD_B32.get(ch)
        if d is None:
            return None
        val = val * 32 + d
    return val // 1000


def _rpr_project_mode(projects_md: str):
    """Return ordered list of (name, skip_bool) matching registry_names + fm-project-mode.sh."""
    entries = []
    if not os.path.isfile(projects_md):
        return entries
    with open(projects_md, "r", encoding="utf-8", errors="replace") as fh:
        raw_lines = [ln.rstrip("\r\n") for ln in fh]
    # First pass: collect names in registry order (exact match to registry_names)
    names = []
    for line in raw_lines:
        if line.startswith("- "):
            rest = line[2:]
            if " [" in rest:
                names.append(rest.split(" [", 1)[0])
            elif " - " in rest:
                names.append(rest.split(" - ", 1)[0])
            else:
                names.append(rest)
    for name in names:
        prefix = "- " + name
        plen = len(prefix)
        mode = "no-mistakes"
        forge = "none"
        pr = "auto"
        refused = False
        for line in raw_lines:
            if not line.startswith(prefix):
                continue
            after = line[plen:]
            if after != "" and not after.startswith(" [") and not after.startswith(" - "):
                continue
            if after.startswith(" ["):
                parts = after.split()
                btoks = []
                for p in parts:
                    if not p:
                        continue
                    btoks.append(p)
                    if p.endswith("]"):
                        break
                s = " ".join(btoks)
                if s.startswith("["):
                    s = s[1:]
                if s.endswith("]"):
                    s = s[:-1]
                mode_set = False
                for tok in s.split():
                    if not tok:
                        continue
                    if tok == "+yolo":
                        continue
                    if tok.startswith("branch="):
                        continue
                    if tok.startswith("forge="):
                        forge = tok
                        continue
                    if tok.startswith("pr="):
                        pr = tok
                        continue
                    if not mode_set:
                        mode = tok
                        mode_set = True
            break
        if mode not in ("no-mistakes", "direct-PR", "local-only", "no-mistakes-prod-only"):
            mode = "no-mistakes"
        if forge not in ("none", "forge=gerrit", "forge=forgejo", "forge=external"):
            refused = True
        else:
            fval = "none" if forge == "none" else forge[6:]
            if fval != "none" and mode == "local-only":
                refused = True
            if pr not in ("auto", "pr=manual"):
                refused = True
            elif pr == "pr=manual":
                if mode not in ("no-mistakes", "no-mistakes-prod-only") or fval != "none":
                    refused = True
        if refused:
            eff_mode = ""
        elif mode == "no-mistakes-prod-only":
            eff_mode = "no-mistakes"
        else:
            eff_mode = mode
        entries.append((name, eff_mode in ("direct-PR", "local-only")))
    return entries


def _rpr_load_owners(state_dir: str) -> list:
    owners = []
    if not os.path.isdir(state_dir):
        return owners
    try:
        names = sorted(n for n in os.listdir(state_dir) if n.endswith(".meta"))
    except OSError:
        return owners
    for fname in names:
        fpath = os.path.join(state_dir, fname)
        if not os.path.isfile(fpath):
            continue
        branch = ""
        pr = ""
        try:
            with open(fpath, "r", encoding="utf-8", errors="replace") as fh:
                for raw in fh:
                    ln = raw.rstrip("\r\n")
                    if not branch and ln.startswith("branch="):
                        branch = ln[7:]
                    elif not pr and ln.startswith("pr="):
                        pr = ln[3:]
        except OSError:
            continue
        owners.append((fname[:-5], branch, pr))
    return owners


def _rpr_owner_for(owners: list, branch: str, pr: str) -> str:
    for tid, b, p in owners:
        if branch and b == branch:
            return tid
        if pr and p == pr:
            return tid
    return ""


def _rpr_fmt_dur(secs) -> str:
    if secs is None:
        return "unknown"
    if secs >= 86400:
        return f"{secs // 86400}d{(secs % 86400) // 3600}h"
    if secs >= 3600:
        return f"{secs // 3600}h{(secs % 3600) // 60}m"
    return f"{secs // 60}m"


def cmd_ready_pr_discover(argv) -> int:
    (
        mode,
        now_s,
        data_dir,
        projects_dir,
        state_dir,
        snapshot_file,
        database,
        schema_ver_s,
        user_ver_s,
        ttl_s,
        disc_start_s,
        nm_timeout_s,
        rpr_timeout_s,
    ) = argv
    now_epoch = int(now_s)
    expected_schema_ver = int(schema_ver_s)
    expected_user_ver = int(user_ver_s)
    ttl = float(ttl_s)
    disc_start = int(disc_start_s)
    nm_timeout = int(nm_timeout_s)
    rpr_timeout = int(rpr_timeout_s) if rpr_timeout_s.isdigit() else 0

    def expired() -> bool:
        if rpr_timeout <= 0:
            return False
        return (int(time.time()) - disc_start + 2 * nm_timeout) >= rpr_timeout

    entries = _rpr_project_mode(os.path.join(data_dir, "projects.md"))
    owners = _rpr_load_owners(state_dir)
    runs_out = []
    unreadable_out = []
    warnings_out = []

    quiet_cache = {}
    snap_cache = {}
    db_conns = {}

    def process_runs(repo_name: str, gate_repo: str, repo_runs: list,
                     target_ids, db_real: str) -> bool:
        by_id = {r["id"]: r for r in repo_runs if isinstance(r, dict) and r.get("id")}
        for rid in target_ids:
            if expired():
                unreadable_out.append({
                    "repo": repo_name,
                    "reason": f"discovery budget {rpr_timeout}s reached; remaining live runs not read",
                })
                break
            r = by_id.get(rid)
            if not r:
                return False
            raw_st = r.get("status") or ""
            branch = r.get("branch") or ""
            run_head = (r.get("head_sha") or "")[:8]
            run_pr = (r.get("pr_url") or "").strip()
            steps = r.get("steps")
            if not isinstance(steps, list):
                return False
            gates_json = r.get("gates_json") or ""

            gate_step = ""
            gate_status = ""
            for s in steps:
                if not isinstance(s, dict):
                    return False
                sname = s.get("step_name") or ""
                sst = s.get("status") or ""
                if sst not in KNOWN_STEP_STATUSES or not sname or not isinstance(s.get("findings_count"), int):
                    return False
                if not gate_step and sst in GATE_STEP_STATUSES:
                    gate_step = sname
                    gate_status = sst
            if not gate_step and gates_json and gates_json not in ("{}", "[]"):
                try:
                    gdata = json.loads(gates_json)
                except Exception:
                    return False
                if isinstance(gdata, dict):
                    gate_step = str(gdata.get("step") or "")
                    gate_status = str(gdata.get("status") or "")

            try:
                awaiting = int(r.get("awaiting_agent_since") or 0)
            except (TypeError, ValueError):
                awaiting = 0
            is_terminal = raw_st in TERMINAL_RUN_STATUSES
            is_parked = (not is_terminal) and (
                bool(gate_step)
                or gate_status in GATE_STEP_STATUSES
                or raw_st in GATE_STEP_STATUSES
                or awaiting > 0
            )
            kind = ""
            gate = ""
            checks = ""
            if is_parked:
                kind = "gate"
                active_steps = [s.get("step_name") or "" for s in steps if s.get("status") in ("running", "fixing")]
                gate = (active_steps[0] if active_steps else "") or gate_step or raw_st
                if gate in ("running", "pending", "fixing", "ci", ""):
                    gate = "gate"
            elif run_pr:
                ci_active = any(
                    s.get("step_name") == "ci" and s.get("status") in ("running", "fixing")
                    for s in steps
                ) or raw_st == "ci"
                if ci_active:
                    ci_marker = read_ci_log_marker(r, db_real)
                    if not ci_marker:
                        # Distinguish unreadable/missing file (bail to CLI) from readable log with no marker
                        if read_ci_log_full(r, db_real) is None:
                            return False
                        warnings_out.append(f"repo {repo_name}: run {rid} ci log unreadable; not reported as ready")
                        continue
                    if "repository declares no CI (no_ci: true)" in ci_marker:
                        checks = "no-checks"
                        kind = "ci-ready"
                    elif "checks passed" in ci_marker:
                        checks = "green"
                        kind = "ci-ready"
                    elif "no CI checks reported - still monitoring" in ci_marker:
                        checks = "no-checks"
                        kind = "ci-ready"
                    elif any(k in ci_marker for k in (
                        "no CI checks reported yet", "checks failed", "issues detected", "CI checks running"
                    )):
                        continue
                    else:
                        warnings_out.append(f"repo {repo_name}: run {rid} ci log unreadable; not reported as ready")
                        continue
            if not kind:
                continue
            created = _ulid_epoch(rid)
            waited = max(0, now_epoch - created) if created is not None else None
            owner = _rpr_owner_for(owners, branch, run_pr)
            runs_out.append({
                "repo": repo_name,
                "gate_repo": gate_repo or None,
                "branch": branch,
                "pr": run_pr or None,
                "head": run_head,
                "run_id": rid,
                "kind": kind,
                "gate": gate or None,
                "checks": checks or None,
                "waited_seconds": waited,
                "owned": bool(owner),
                "owner_task": owner or None,
            })
        return True

    try:
        for name, skip in entries:
            if expired():
                unreadable_out.append({
                    "repo": name,
                    "reason": f"discovery budget {rpr_timeout}s reached before this repo was read",
                })
                continue
            if skip:
                continue
            if not name or any(ord(c) < 32 or ord(c) == 127 for c in name) or "/" in name or "\\" in name or name in (".", "..") or ".." in name:
                return 2
            projects_real = os.path.realpath(projects_dir)
            clone = os.path.join(projects_dir, name)
            if os.path.islink(clone):
                return 2
            try:
                clone_real = os.path.realpath(clone)
                if os.path.commonpath([projects_real, clone_real]) != projects_real or clone_real == projects_real:
                    return 2
            except ValueError:
                return 2
            if not os.path.isdir(clone):
                unreadable_out.append({"repo": name, "reason": f"no local clone at {clone}"})
                continue
            if not database or not os.path.isfile(database) or not os.access(database, os.R_OK):
                return 2
            db_real = os.path.realpath(database)
            if db_real not in quiet_cache:
                quiet_cache[db_real] = load_step_quiet_warning(db_real)
            repos, repo_id, repo_runs, _ = get_repo_bundle(
                clone, snapshot_file, db_real, expected_schema_ver, expected_user_ver, ttl, snap_cache
            )
            if not repo_id or repo_runs is None:
                return 2
            gate_repo = repos[repo_id]
            live_ids = [
                r["id"] for r in repo_runs
                if overview_status_word(r["status"]) in ("pending", "running")
            ]
            if not process_runs(name, gate_repo, repo_runs, live_ids, db_real):
                return 2

            if expired():
                unreadable_out.append({
                    "repo": name,
                    "reason": f"discovery budget {rpr_timeout}s reached; gates of other checkouts not read",
                })
                continue
            if not os.path.isabs(gate_repo):
                return 2
            conn = db_conns.get(db_real)
            if conn is None:
                conn = connect_ro(db_real)
                db_conns[db_real] = conn
            conn.execute("BEGIN")
            try:
                repo_u = conn.execute(
                    "SELECT upstream_url FROM repos WHERE working_path = ?",
                    (gate_repo,),
                ).fetchall()
                if len(repo_u) != 1:
                    return 2
                sib_rows = conn.execute(
                    "SELECT repos.working_path, runs.id, runs.branch, runs.status, runs.head_sha FROM runs "
                    "JOIN repos ON repos.id = runs.repo_id WHERE repos.upstream_url = ? AND repos.working_path != ? "
                    "AND runs.status IN ('pending', 'running') "
                    "ORDER BY repos.working_path, runs.created_at DESC, runs.id DESC",
                    (repo_u[0][0], gate_repo),
                ).fetchall()
            finally:
                conn.rollback()
            sib_by_path = {}
            sib_path_order = []
            for row in sib_rows:
                if (not all(isinstance(v, str) for v in row) or not os.path.isabs(row[0])
                        or re.search(r"[\t\n]", row[0]) or not re.fullmatch(r"[A-Za-z0-9_-]+", row[1])
                        or re.search(r"[\t\n]", row[2]) or not re.fullmatch(r"[a-fA-F0-9]{7,40}", row[4])):
                    return 2
                if row[0].endswith("/projects/" + name):
                    continue
                if row[0] not in sib_by_path:
                    sib_by_path[row[0]] = []
                    sib_path_order.append(row[0])
                sib_by_path[row[0]].append(row[1])
            for sp in sib_path_order:
                if not os.path.isdir(sp):
                    unreadable_out.append({
                        "repo": name,
                        "reason": f"live runs recorded for missing checkout {sp} were not read",
                    })
                    continue
                _, s_rid, s_runs, _ = get_repo_bundle(
                    sp, snapshot_file, db_real, expected_schema_ver, expected_user_ver, ttl, snap_cache
                )
                if not s_rid or s_runs is None:
                    return 2
                if not process_runs(name, sp, s_runs, sib_by_path[sp], db_real):
                    return 2
    finally:
        for conn in db_conns.values():
            try:
                conn.close()
            except Exception:
                pass

    if mode == "json":
        print(json.dumps({
            "schema": "fm-ready-pr-discovery.v1",
            "generated_epoch": now_epoch,
            "runs": runs_out,
            "unreadable": unreadable_out,
            "warnings": warnings_out,
        }, ensure_ascii=False, indent=2))
    else:
        for r in runs_out:
            owned_s = "yes" if r["owned"] else "no"
            print(
                f"ready-pr: repo={r['repo']} branch={r['branch']} pr={r['pr'] or '-'} "
                f"head={r['head']} waited={_rpr_fmt_dur(r['waited_seconds'])} owned={owned_s} "
                f"kind={r['kind']} gate={r['gate'] or '-'} checks={r['checks'] or '-'} run={r['run_id']}"
            )
        for u in unreadable_out:
            print(f"ready-pr-unreadable: repo={u['repo']} reason={u['reason']}")
        for w in warnings_out:
            print(f"ready-pr-warning: {w}")
    return 0


def main() -> int:
    if len(sys.argv) < 2:
        return 1
    sub = sys.argv[1]
    args = sys.argv[2:]
    try:
        if sub == "load" and len(args) == 8:
            return cmd_load(args)
        if sub == "overview" and len(args) == 6:
            return cmd_overview(args)
        if sub == "status-run" and len(args) == 7:
            return cmd_status_run(args)
        if sub == "ci-log" and len(args) == 7:
            return cmd_ci_log(args)
        if sub == "batch" and len(args) == 5:
            return cmd_batch(args)
        if sub == "ready-pr-preload" and len(args) == 5:
            return cmd_ready_pr_preload(args)
        if sub == "ready-pr-discover" and len(args) == 13:
            return cmd_ready_pr_discover(args)
        return 1
    except Exception:
        return 1


if __name__ == "__main__":
    sys.exit(main())
