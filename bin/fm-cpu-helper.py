#!/usr/bin/env python3
"""Read-only local batch helper for Firstmate CPU optimization.

Consolidates repetitive fork/exec work (local git ref reads, fleet snapshot
task/inventory/report/final JSON assembly, and heartbeat local batch reads)
using Python 3 stdlib only, with zero external dependencies.
"""

import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

HEX40_RE = re.compile(r"^[0-9a-fA-F]{40}$")
PR_URL_RE = re.compile(r'https?://[^\s\)"]+/pull/[0-9]+')


def _atomic_write_private(path: str, data: str) -> None:
    parent = os.path.dirname(os.path.abspath(path))
    if os.path.islink(path):
        raise OSError(f"refusing symlink target: {path}")
    fd, tmp = tempfile.mkstemp(prefix=".fm-cpu-", dir=parent)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(data)
        os.replace(tmp, path)
    except Exception:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def _resolve_git_dirs(wt: str):
    """Return (gitdir, commondir) for worktree wt, or (None, None)."""
    dot_git = os.path.join(wt, ".git")
    if os.path.isdir(dot_git):
        return dot_git, dot_git
    if os.path.isfile(dot_git):
        try:
            with open(dot_git, "r", encoding="utf-8", errors="replace") as fh:
                first = fh.readline().strip()
        except OSError:
            return None, None
        if not first.startswith("gitdir:"):
            return None, None
        gdir = first[7:].strip()
        if not os.path.isabs(gdir):
            gdir = os.path.normpath(os.path.join(wt, gdir))
        if not os.path.isdir(gdir):
            return None, None
        cfile = os.path.join(gdir, "commondir")
        if os.path.isfile(cfile):
            try:
                with open(cfile, "r", encoding="utf-8", errors="replace") as cfh:
                    crel = cfh.readline().strip()
                common = crel if os.path.isabs(crel) else os.path.normpath(os.path.join(gdir, crel))
            except OSError:
                common = gdir
        else:
            common = gdir
        return gdir, common
    return None, None


def _load_packed_refs(commondir: str, cache: dict) -> dict:
    if commondir in cache:
        return cache[commondir]
    refs = {}
    pfile = os.path.join(commondir, "packed-refs")
    if os.path.isfile(pfile):
        try:
            with open(pfile, "r", encoding="utf-8", errors="replace") as fh:
                last_ref = None
                for raw in fh:
                    line = raw.strip()
                    if not line or line.startswith("#"):
                        continue
                    if line.startswith("^"):
                        # Peeled tag commit SHA supersedes tag object SHA for ^{commit}
                        if last_ref and HEX40_RE.match(line[1:]):
                            refs[last_ref] = line[1:].lower()
                        continue
                    parts = line.split(None, 1)
                    if len(parts) == 2 and HEX40_RE.match(parts[0]):
                        refs[parts[1]] = parts[0].lower()
                        last_ref = parts[1]
                    else:
                        last_ref = None
        except OSError:
            pass
    cache[commondir] = refs
    return refs


def _resolve_ref_pure(gitdir: str, commondir: str, refname: str, packed_cache: dict, depth: int = 0) -> str:
    if depth > 8:
        return ""
    # Check loose ref in gitdir first, then commondir
    candidates = [os.path.join(gitdir, refname)]
    if commondir != gitdir:
        candidates.append(os.path.join(commondir, refname))
    for path in candidates:
        if os.path.isfile(path):
            try:
                with open(path, "r", encoding="utf-8", errors="replace") as fh:
                    val = fh.readline().strip()
            except OSError:
                continue
            if val.startswith("ref:"):
                return _resolve_ref_pure(gitdir, commondir, val[4:].strip(), packed_cache, depth + 1)
            if HEX40_RE.match(val):
                return val.lower()
    packed = _load_packed_refs(commondir, packed_cache)
    return packed.get(refname, "")


def _git_fallback(wt: str, args: list) -> tuple:
    try:
        p = subprocess.run(
            ["git", "-C", wt] + args,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=3,
            check=False,
        )
        return p.returncode, p.stdout.strip()
    except Exception:
        return 1, ""


def read_worktree_git(wt: str, want_branch: str, packed_cache: dict, with_push: bool = False) -> dict:
    """Read symbolic branch, HEAD SHA, and optional remote push ref/SHA for wt."""
    branch = ""
    branch_rc = 1
    head_sha = ""
    push_ref = ""
    push_sha = ""

    gitdir, commondir = _resolve_git_dirs(wt)
    # Reftable repos cannot be read via loose/packed-refs; fall back to git.
    is_reftable = bool(commondir and os.path.isdir(os.path.join(commondir, "reftable")))
    if gitdir and commondir and not is_reftable:
        head_file = os.path.join(gitdir, "HEAD")
        if os.path.isfile(head_file):
            try:
                with open(head_file, "r", encoding="utf-8", errors="replace") as fh:
                    hline = fh.readline().strip()
                if hline.startswith("ref:"):
                    target_ref = hline[4:].strip()
                    if target_ref.startswith("refs/heads/"):
                        branch = target_ref[len("refs/heads/"):]
                        branch_rc = 0
                    else:
                        # Non-heads symbolic ref (rare); ask git for exact symbolic-ref --short
                        branch_rc, branch = _git_fallback(wt, ["symbolic-ref", "--quiet", "--short", "HEAD"])
                    head_sha = _resolve_ref_pure(gitdir, commondir, target_ref, packed_cache)
                elif HEX40_RE.match(hline):
                    branch = ""
                    branch_rc = 1
                    head_sha = hline.lower()
            except OSError:
                pass
        if not head_sha:
            rc, out = _git_fallback(wt, ["rev-parse", "--verify", "HEAD"])
            if rc == 0 and out:
                head_sha = out
                if branch_rc != 0 and not branch:
                    branch_rc, branch = _git_fallback(wt, ["symbolic-ref", "--quiet", "--short", "HEAD"])
        if with_push and want_branch:
            for remote in ("no-mistakes", "origin"):
                ref = f"refs/remotes/{remote}/{want_branch}"
                sha = _resolve_ref_pure(gitdir, commondir, ref, packed_cache)
                if sha:
                    push_ref = f"{remote}/{want_branch}"
                    push_sha = sha
                    break
    else:
        branch_rc, branch = _git_fallback(wt, ["symbolic-ref", "--quiet", "--short", "HEAD"])
        rc, out = _git_fallback(wt, ["rev-parse", "--verify", "HEAD"])
        if rc == 0:
            head_sha = out
        if with_push and want_branch:
            for remote in ("no-mistakes", "origin"):
                rc, out = _git_fallback(wt, ["rev-parse", "--verify", "--quiet", f"refs/remotes/{remote}/{want_branch}^{{commit}}"])
                if rc == 0 and out:
                    push_ref = f"{remote}/{want_branch}"
                    push_sha = out
                    break

    return {
        "wt": wt,
        "branch": branch,
        "branch_rc": branch_rc,
        "head_sha": head_sha,
        "push_ref": push_ref,
        "push_sha": push_sha,
    }


def cmd_git_batch(args: list) -> int:
    if len(args) < 1:
        return 2
    out_file = args[0]
    wts = args[1:]
    packed_cache = {}
    lines = []
    seen = set()
    for wt in wts:
        if not wt or wt in seen or not os.path.isdir(wt):
            continue
        seen.add(wt)
        info = read_worktree_git(wt, "", packed_cache, with_push=False)
        b = info["branch"].replace("\t", " ").replace("\n", "")
        h = info["head_sha"].replace("\t", " ").replace("\n", "")
        if h or b:
            lines.append(f"{wt}\t{b}\t{h}\n")
    _atomic_write_private(out_file, "".join(lines))
    return 0


def _parse_meta(path: str) -> dict:
    meta = {}
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            for raw in fh:
                line = raw.rstrip("\r\n")
                if "=" in line:
                    k, v = line.split("=", 1)
                    meta[k] = v
    except OSError:
        pass
    return meta


def _first_pr_url(path: str) -> str:
    if not path or not os.path.isfile(path):
        return ""
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                m = PR_URL_RE.search(line)
                if m:
                    return m.group(0)
    except OSError:
        pass
    return ""


def _parse_endpoint(path: str) -> tuple:
    exists = None
    alive = "not_checked"
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        for raw in fh:
            line = raw.rstrip("\r\n")
            if line.startswith("endpoint_exists="):
                val = line[len("endpoint_exists="):]
                if val == "true":
                    exists = True
                elif val == "false":
                    exists = False
                else:
                    exists = None
            elif line.startswith("agent_alive="):
                alive = line[len("agent_alive="):]
    return exists, alive


def _parse_open_decisions(tsv: str) -> list:
    out = []
    if not tsv:
        return out
    for line in tsv.split("\n"):
        if not line:
            continue
        parts = line.split("\t", 2)
        if len(parts) == 3:
            out.append({"key": parts[0], "verb": parts[1], "summary": parts[2]})
    return out


def cmd_assemble_tasks(args: list) -> int:
    if len(args) != 2:
        return 2
    manifest_path, out_tasks_path = args
    with open(manifest_path, "r", encoding="utf-8") as fh:
        manifest = json.load(fh)

    state_dir = manifest["state"]
    data_dir = manifest["data"]
    task_dir = manifest["task_dir"]
    observed_at = manifest["observed_at"]
    tasks = []

    for item in manifest["tasks"]:
        tid = item["id"]
        meta_path = item["captured_meta"]
        original_meta = os.path.join(state_dir, f"{tid}.meta")
        m = _parse_meta(meta_path)
        kind = m.get("kind") or "ship"
        harness = m.get("harness", "")
        mode = m.get("mode", "")
        yolo = m.get("yolo", "")
        project = m.get("project", "")
        worktree = m.get("worktree", "")
        home = m.get("home", "")
        projects = m.get("projects", "")
        spawn_gen = m.get("spawn_gen", "")
        branch = m.get("branch", "")
        remote_host = m.get("remote_host", "")
        remote_root = m.get("remote_root", "")
        backend = item["backend"]
        target = item["target"]

        status_log_capture = os.path.join(task_dir, f"{tid}.status")
        report_capture = os.path.join(task_dir, f"{tid}.report")

        pr = m.get("pr", "")
        pr_head = m.get("pr_head", "")
        pr_source = "meta"
        if not pr:
            pr = _first_pr_url(status_log_capture)
            pr_source = "status_event"
        if not pr:
            pr_source = "absent"

        current_file = os.path.join(task_dir, f"{tid}.json")
        with open(current_file, "r", encoding="utf-8") as cfh:
            current_state = json.load(cfh)

        c_state = current_state.get("state") or ""
        c_source = current_state.get("source") or ""

        event_obj = item["event"]
        open_tsv = item.get("open_decisions_tsv", "")
        if kind != "secondmate" and (
            (c_source in ("run-step", "pane") and c_state not in ("parked", "blocked"))
            or c_state in ("done", "failed")
        ):
            open_tsv = ""
        open_decisions = _parse_open_decisions(open_tsv)

        endpoint_file = os.path.join(task_dir, f"{tid}.endpoint")
        endpoint_exists, agent_alive = _parse_endpoint(endpoint_file)

        report_present = os.path.isfile(report_capture)
        meta_present = os.path.exists(meta_path)
        report_file_present = os.path.exists(report_capture)
        worktree_present = bool(worktree and os.path.exists(worktree))
        if home and remote_host:
            home_present = None
        elif home and os.path.exists(home):
            home_present = True
        else:
            home_present = False

        if endpoint_exists is False:
            ep_status = "absent"
        elif agent_alive in ("alive", "dead"):
            ep_status = agent_alive
        else:
            ep_status = "unknown"

        sm_projects = [p.strip() for p in projects.split(",") if p.strip()] if projects else []

        if kind == "secondmate":
            actions = {
                "send": f"bin/fm-send.sh fm-{tid} '<request>'",
                "watch": "read status/doc return channel; do not routinely fm-peek a secondmate for answers",
                "return_channel_note": "Secondmate answers come back through status/doc paths after a marked fm-send request.",
            }
        else:
            actions = {
                "watch": f"bin/fm-peek.sh fm-{tid}",
                "steer": f"bin/fm-send.sh fm-{tid} '<instruction>'",
                "return_channel_note": None,
            }

        cs_out = dict(current_state)
        cs_out["observed_at"] = observed_at
        cs_out["freshness"] = "fresh"

        row = {
            "id": tid,
            "kind": kind,
            "harness": harness,
            "mode": mode,
            "yolo": yolo,
            "branch": branch if branch else None,
            "project": project,
            "spawn_gen": spawn_gen if spawn_gen else None,
            "backend": backend,
            "remote": None if not remote_host else {"host": remote_host, "root": remote_root},
            "paths": {
                "meta": {"path": original_meta, "present": meta_present},
                "status_log": event_obj,
                "worktree": {"path": worktree if worktree else None, "present": worktree_present},
                "home": {"path": home if home else None, "present": home_present},
                "report": {"path": os.path.join(data_dir, tid, "report.md"), "present": report_file_present},
            },
            "secondmate_projects": sm_projects,
            "current_state": cs_out,
            "endpoint": {
                "target": target if target else None,
                "exists": endpoint_exists,
                "agent_alive": agent_alive,
                "status": ep_status,
                "observed_at": observed_at,
                "freshness": "fresh",
            },
            "pr": {
                "url": pr if pr else None,
                "source": pr_source,
                "head": pr_head if pr_head else None,
            },
            "hints": {
                "pending_decision": any(d["verb"] == "needs-decision" for d in open_decisions),
                "blocked_event": any(d["verb"] == "blocked" for d in open_decisions),
                "open_decisions": open_decisions,
                "scout_report_present": report_present,
                "last_event_text": (event_obj.get("last_event") or {}).get("raw") or "",
            },
            "actions": actions,
        }
        tasks.append(row)

    tasks.sort(key=lambda r: r["id"])
    _atomic_write_private(out_tasks_path, json.dumps(tasks, separators=(",", ":")) + "\n")
    return 0


def cmd_assemble_final(args: list) -> int:
    if len(args) != 1:
        return 2
    with open(args[0], "r", encoding="utf-8") as fh:
        cfg = json.load(fh)

    with open(cfg["backlog_file"], "r", encoding="utf-8") as fh:
        backlog = json.load(fh)
    with open(cfg["tasks_file"], "r", encoding="utf-8") as fh:
        tasks = json.load(fh)
    with open(cfg["contributions_file"], "r", encoding="utf-8") as fh:
        contributions = json.load(fh)
    with open(cfg["secondmate_current_file"], "r", encoding="utf-8") as fh:
        sm_current = json.load(fh)
    with open(cfg["secondmate_landed_file"], "r", encoding="utf-8") as fh:
        sm_landed = json.load(fh)

    records = backlog.get("records") or []
    task_ids = {t["id"] for t in tasks}
    unstructured_current = [
        r for r in records
        if r.get("state") in ("in_flight", "queued") and not r.get("structured")
    ]
    orphan_in_flight = [
        r["id"] for r in records
        if r.get("state") == "in_flight" and r.get("structured") and r.get("requires_child_metadata")
        and r.get("id") not in task_ids
    ]
    valid = (len(unstructured_current) == 0 and len(orphan_in_flight) == 0)
    if len(unstructured_current) > 0:
        reason = "unstructured current backlog row"
    elif len(orphan_in_flight) > 0:
        reason = "in-flight backlog item has no child metadata"
    else:
        reason = None
    main_inventory = {
        "valid": valid,
        "reason": reason,
        "orphan_in_flight": orphan_in_flight,
        "unstructured_current_count": len(unstructured_current),
    }

    # First matching structured backlog row by id (matches jq's first match semantics)
    backlog_by_id = {}
    for r in records:
        if r.get("structured") is True and r.get("id") not in backlog_by_id:
            backlog_by_id[r["id"]] = r
    task_by_id = {}
    for t in tasks:
        if t.get("id") not in task_by_id:
            task_by_id[t["id"]] = t

    data_dir = cfg["data"]
    scout_reports = []
    # Match POSIX `find "$DATA" -mindepth 2 -maxdepth 2 -type f -name report.md`:
    # do not traverse when data_dir itself is a symlink.
    if os.path.isdir(data_dir) and not os.path.islink(data_dir):
        try:
            for entry in os.scandir(data_dir):
                if entry.is_dir(follow_symlinks=False):
                    rpath = os.path.join(entry.path, "report.md")
                    if os.path.isfile(rpath) and not os.path.islink(rpath):
                        rid = entry.name
                        t_row = task_by_id.get(rid)
                        b_row = backlog_by_id.get(rid)
                        rkind = (t_row.get("kind") if t_row else None) or (b_row.get("kind") if b_row else None) or "scout"
                        scout_reports.append({"id": rid, "path": rpath, "kind": rkind})
        except OSError:
            pass
    scout_reports.sort(key=lambda r: r["id"])

    enriched_tasks = []
    for t in tasks:
        nt = dict(t)
        nt["backlog"] = backlog_by_id.get(t["id"])
        enriched_tasks.append(nt)

    out = {
        "schema": "fm-fleet-snapshot.v1",
        "generated": cfg["generated"],
        "fm_home": cfg["fm_home"],
        "session": {
            "endpoint": {
                "backend": cfg["session_backend"],
                "target": cfg["session_target"],
            }
        },
        "roots": {
            "fm_root": cfg["fm_root"],
            "state": cfg["state"],
            "data": cfg["data"],
            "config": cfg["config"],
            "projects": cfg["projects"],
        },
        "backlog": backlog,
        "tasks": enriched_tasks,
        "main_inventory": main_inventory,
        "contributions": contributions,
        "scout_reports": scout_reports,
        "secondmate_current": sm_current,
        "secondmate_landed": sm_landed,
        "secondmate_guidance": {
            "note": "For kind=secondmate, bearings selects validated structured state from that registered home; parent events and bounded terminal evidence are fallback-only supplements and never current-state authority."
        },
    }
    sys.stdout.write(json.dumps(out, ensure_ascii=False, separators=(",", ":")) + "\n")
    return 0


def main() -> int:
    if len(sys.argv) < 2:
        return 2
    sub = sys.argv[1]
    if sub == "git-batch":
        return cmd_git_batch(sys.argv[2:])
    if sub == "assemble-tasks":
        return cmd_assemble_tasks(sys.argv[2:])
    if sub == "assemble-final":
        return cmd_assemble_final(sys.argv[2:])
    return 2


if __name__ == "__main__":
    sys.exit(main())
