#!/usr/bin/env python3
"""Local Python batch helper for Firstmate fleet snapshot and heartbeat scripts.

Invoked by bin/fm-fleet-snapshot.sh and bin/fm-heartbeat.sh using Python 3
stdlib only (zero external dependencies).

Subcommands:
  snapshot-prep <cfg.json>          Parse backlog, preload git refs, nm-batch, and tmux panes/tails.
  snapshot-init <bl> <d> <now> <age> <out> [<git-tsv> <wt...>]
                                    Parse backlog and optional git batch.
  git-batch <out.tsv> <wt...>       Batch local git branch/HEAD reads.
  assemble-tasks <manifest> <out>   Assemble task JSON rows from captured observations.
  assemble-final <cfg.json>         Assemble fm-fleet-snapshot.v1 JSON to stdout.
  stale-prescreen <state> <epoch> <days> <out>
                                    Classify local task metas into keep / stale_unknown / probe.
  heartbeat-batch <cfg.json> <dir>  Preload transcripts, git refs, inbox counts, tmux panes, and ps.
  heartbeat-publish <cfg.json>      Atomically publish fm-heartbeat.v1 ledger to cfg["ledger_path"].

Write & failure contract:
  - All file writes use _atomic_write_private (mode 0600, refuses symlink targets, atomic os.replace).
  - All private directories use _ensure_private_dir (mode 0700, refuses symlinks).
  - A non-zero stale-prescreen exit stops home-summary collection. The shell
    uses the Bash prescreen only when python3 or this helper is unavailable.
  - Other subcommands return non-zero on failure so callers can fall back to Bash/jq.
"""

import base64
import datetime
import importlib.util
import json
import math
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HEX40_RE = re.compile(r"^[0-9a-fA-F]{40}$")
PR_URL_RE = re.compile(r'https?://[^\s\)"]+/pull/[0-9]+')
ANSI_CSI_RE = re.compile(r"\x1b\[[0-9;:?]*[A-Za-z]")
NON_ALNUM_RE = re.compile(r"[^A-Za-z0-9]")
SPAWN_GEN_RE = re.compile(r"^s([0-9]+)\.")
STALE_SPAWN_GEN_EPOCH_RE = re.compile(r"^s?([0-9]+)(?:\.|$)")
CORR_TOKEN_RE = re.compile(r"^corr=[0-9A-Fa-f]{16}$")
RUN_ID_FIELD_RE = re.compile(r"^run: ([0-9A-Za-z]+)$")
WEEKLY_ID_RE = re.compile(r"week|seven_day", re.IGNORECASE)
FOOTER_RE_1 = re.compile(r".*[^0-9]([0-9]{1,3})% until auto-compact.*")
FOOTER_RE_2 = re.compile(r"^([0-9]{1,3})% until auto-compact.*")
FOOTER_RE_3 = re.compile(r".*until auto-compact: ([0-9]{1,3})%.*")
SAFE_TTY_RE = re.compile(r"^/dev/[A-Za-z0-9/_-]+$")

MAX_GIT_META_BYTES = 4096
MAX_PACKED_REFS_BYTES = 16 * 1024 * 1024
MAX_TRANSCRIPT_TAIL_BYTES = 16 * 1024 * 1024


def _has_ctrl(s: str) -> bool:
    return any(ord(c) < 32 or ord(c) == 127 for c in s)


def _safe_task_id(tid: str) -> bool:
    return (
        bool(tid)
        and not _has_ctrl(tid)
        and "/" not in tid
        and "\\" not in tid
        and ".." not in tid
        and tid not in (".", "..")
    )


def _ensure_private_dir(path: str) -> None:
    if os.path.islink(path):
        raise OSError(f"refusing symlink directory: {path}")
    os.makedirs(path, mode=0o700, exist_ok=True)
    st = os.lstat(path)
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
        raise OSError(f"refusing non-directory or symlink: {path}")
    if hasattr(os, "getuid") and st.st_uid != os.getuid():
        raise OSError(f"refusing directory not owned by current user: {path}")
    if stat.S_IMODE(st.st_mode) & 0o077:
        os.chmod(path, 0o700)


def _atomic_write_private(path: str, data: str) -> None:
    parent = os.path.dirname(os.path.abspath(path))
    if os.path.islink(parent):
        raise OSError(f"refusing symlink parent directory: {parent}")
    if os.path.islink(path):
        raise OSError(f"refusing symlink target: {path}")
    fd, tmp = tempfile.mkstemp(prefix=".fm-cpu-", dir=parent)
    try:
        if hasattr(os, "fchmod"):
            os.fchmod(fd, 0o600)
        fh = os.fdopen(fd, "w", encoding="utf-8", newline="\n")
        fd = -1
        with fh:
            fh.write(data)
        os.replace(tmp, path)
    except Exception:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def _read_regular_nofollow(path: str, max_bytes: int):
    """Read a non-symlink regular file up to max_bytes, returning bytes or None."""
    if not path or "\x00" in path or os.path.islink(path):
        return None
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(path, flags)
    except OSError:
        return None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_size > max_bytes:
            os.close(fd)
            return None
        with os.fdopen(fd, "rb") as fh:
            fd = -1
            raw = fh.read(max_bytes + 1)
        if len(raw) > max_bytes:
            return None
        return raw
    except OSError:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass
        return None


def _is_safe_git_ref(refname: str, require_refs_prefix: bool = True) -> bool:
    if not refname or _has_ctrl(refname):
        return False
    if refname.startswith(("/", "\\")) or "\\" in refname:
        return False
    if require_refs_prefix and not refname.startswith("refs/"):
        return False
    parts = refname.split("/")
    if any(p in ("", ".", "..") for p in parts):
        return False
    return True


def _confined_child(root: str, rel: str):
    if not root or not rel or "\x00" in root or "\x00" in rel:
        return None
    try:
        root_real = os.path.realpath(root)
        cand = os.path.join(root_real, rel)
        if os.path.islink(cand):
            return None
        cand_real = os.path.realpath(cand)
        if os.path.commonpath([root_real, cand_real]) != root_real or cand_real == root_real:
            return None
        return cand_real
    except (OSError, ValueError):
        return None


def _format_git_head_tsv_row(wt: str, branch: str, head_sha: str) -> str:
    if not wt or (not head_sha and not branch):
        return ""
    if _has_ctrl(wt) or _has_ctrl(branch) or _has_ctrl(head_sha):
        return ""
    if head_sha and not HEX40_RE.match(head_sha):
        return ""
    return f"{wt}\t{branch}\t{head_sha}\n"


def _resolve_git_dirs(wt: str):
    """Return (gitdir, commondir) for worktree wt, or (None, None)."""
    dot_git = os.path.join(wt, ".git")
    if os.path.islink(dot_git):
        return None, None
    if os.path.isdir(dot_git):
        return dot_git, dot_git
    raw = _read_regular_nofollow(dot_git, MAX_GIT_META_BYTES)
    if raw is None:
        return None, None
    first = raw.decode("utf-8", errors="replace").splitlines()[0].strip() if raw else ""
    if not first.startswith("gitdir:"):
        return None, None
    gdir = first[7:].strip()
    if not gdir or _has_ctrl(gdir):
        return None, None
    if not os.path.isabs(gdir):
        gdir = os.path.join(wt, gdir)
    gdir = os.path.normpath(gdir)
    if os.path.islink(gdir) or not os.path.isdir(gdir):
        return None, None
    cfile = os.path.join(gdir, "commondir")
    if os.path.lexists(cfile):
        craw = _read_regular_nofollow(cfile, MAX_GIT_META_BYTES)
        if craw is None:
            return None, None
        crel = craw.decode("utf-8", errors="replace").splitlines()[0].strip() if craw else ""
        if not crel or _has_ctrl(crel):
            return None, None
        common = os.path.normpath(crel if os.path.isabs(crel) else os.path.join(gdir, crel))
        if os.path.islink(common) or not os.path.isdir(common):
            return None, None
    else:
        common = gdir
    return gdir, common


def _load_packed_refs(commondir: str, cache: dict):
    if commondir in cache:
        return cache[commondir]
    refs = {}
    pfile = os.path.join(commondir, "packed-refs")
    if os.path.lexists(pfile):
        raw = _read_regular_nofollow(pfile, MAX_PACKED_REFS_BYTES)
        if raw is None:
            cache[commondir] = None
            return None
        last_ref = None
        for raw_ln in raw.decode("utf-8", errors="replace").splitlines():
            line = raw_ln.strip()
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
    cache[commondir] = refs
    return refs


def _resolve_ref_pure(gitdir: str, commondir: str, refname: str, packed_cache: dict, depth: int = 0):
    """Resolve refname to 40-hex SHA, "" if absent, or None if refused/unsafe (caller falls back to git)."""
    if depth > 8 or not _is_safe_git_ref(refname, require_refs_prefix=True):
        return None
    # Check loose ref in gitdir first, then commondir
    roots = [gitdir] if commondir == gitdir else [gitdir, commondir]
    for root in roots:
        raw_cand = os.path.join(root, refname)
        if os.path.islink(raw_cand):
            return None
        path = _confined_child(root, refname)
        if path is None:
            return None
        if os.path.lexists(path):
            raw = _read_regular_nofollow(path, MAX_GIT_META_BYTES)
            if raw is None:
                return None
            val = raw.decode("utf-8", errors="replace").splitlines()[0].strip() if raw else ""
            if val.startswith("ref:"):
                return _resolve_ref_pure(gitdir, commondir, val[4:].strip(), packed_cache, depth + 1)
            if HEX40_RE.match(val):
                return val.lower()
            return None
    packed = _load_packed_refs(commondir, packed_cache)
    if packed is None:
        return None
    return packed.get(refname, "")


def _git_is_real_binary() -> bool:
    gpath = shutil.which("git")
    if not gpath:
        return False
    try:
        with open(gpath, "rb") as fh:
            return fh.read(2) != b"#!"
    except OSError:
        return False


def _git_fallback(wt: str, args: list, timeout: float = 3.0) -> tuple:
    try:
        p = subprocess.run(
            ["git", "-C", wt] + args,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout,
            check=False,
        )
        return p.returncode, p.stdout.strip()
    except subprocess.TimeoutExpired:
        return 124, ""
    except Exception:
        return 1, ""


def read_worktree_git(wt: str, want_branch: str, packed_cache: dict, with_push: bool = False, timeout: float = 3.0, use_direct=None) -> dict:
    """Read symbolic branch, HEAD SHA, and optional remote push ref/SHA for wt."""
    branch = ""
    branch_rc = 1
    head_sha = ""
    push_ref = ""
    push_sha = ""

    if use_direct is None:
        use_direct = _git_is_real_binary()
    gitdir, commondir = _resolve_git_dirs(wt) if use_direct else (None, None)
    # Reftable repos cannot be read via loose/packed-refs; fall back to git.
    is_reftable = bool(commondir and os.path.isdir(os.path.join(commondir, "reftable")))
    if use_direct and gitdir and commondir and not is_reftable:
        head_file = os.path.join(gitdir, "HEAD")
        hraw = _read_regular_nofollow(head_file, MAX_GIT_META_BYTES)
        if hraw is not None:
            hline = hraw.decode("utf-8", errors="replace").splitlines()[0].strip() if hraw else ""
            if hline.startswith("ref:"):
                target_ref = hline[4:].strip()
                if _is_safe_git_ref(target_ref, require_refs_prefix=True):
                    if target_ref.startswith("refs/heads/"):
                        branch = target_ref[len("refs/heads/"):]
                        branch_rc = 0
                    else:
                        # Non-heads symbolic ref (rare); ask git for exact symbolic-ref --short
                        branch_rc, branch = _git_fallback(wt, ["symbolic-ref", "--quiet", "--short", "HEAD"], timeout)
                    resolved = _resolve_ref_pure(gitdir, commondir, target_ref, packed_cache)
                    if resolved:
                        head_sha = resolved
                    elif resolved is None:
                        branch = ""
                        branch_rc = 1
            elif HEX40_RE.match(hline):
                branch = ""
                branch_rc = 1
                head_sha = hline.lower()
        if not head_sha:
            rc, out = _git_fallback(wt, ["rev-parse", "--verify", "HEAD"], timeout)
            if rc == 0 and out:
                head_sha = out
                if branch_rc != 0 and not branch:
                    branch_rc, branch = _git_fallback(wt, ["symbolic-ref", "--quiet", "--short", "HEAD"], timeout)
        if with_push and want_branch:
            if _is_safe_git_ref(want_branch, require_refs_prefix=False):
                for remote in ("no-mistakes", "origin"):
                    ref = f"refs/remotes/{remote}/{want_branch}"
                    sha = _resolve_ref_pure(gitdir, commondir, ref, packed_cache)
                    if sha is None:
                        rc, out = _git_fallback(wt, ["rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}"], timeout)
                        if rc == 0 and out:
                            push_ref = f"{remote}/{want_branch}"
                            push_sha = out
                            break
                    elif sha:
                        push_ref = f"{remote}/{want_branch}"
                        push_sha = sha
                        break
            else:
                for remote in ("no-mistakes", "origin"):
                    rc, out = _git_fallback(wt, ["rev-parse", "--verify", "--quiet", f"refs/remotes/{remote}/{want_branch}^{{commit}}"], timeout)
                    if rc == 0 and out:
                        push_ref = f"{remote}/{want_branch}"
                        push_sha = out
                        break
    else:
        branch_rc, branch = _git_fallback(wt, ["symbolic-ref", "--quiet", "--short", "HEAD"], timeout)
        rc, out = _git_fallback(wt, ["rev-parse", "--verify", "HEAD"], timeout)
        if rc == 0:
            head_sha = out
        if with_push and want_branch:
            for remote in ("no-mistakes", "origin"):
                rc, out = _git_fallback(wt, ["rev-parse", "--verify", "--quiet", f"refs/remotes/{remote}/{want_branch}^{{commit}}"], timeout)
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


_BL_SECTION_RE = re.compile(r"^##[ \t]+")
_BL_ROW_CHECK_RE = re.compile(r"^[-*][ \t]+\[(?P<check>[ xX])\][ \t]+(?P<id>[^ \t]+)[ \t]+-[ \t]+(?P<rest>.*)$")
_BL_ROW_BOLD_RE = re.compile(r"^[-*][ \t]+\*\*(?P<id>[^*]+)\*\*[ \t]+-[ \t]+(?P<rest>.*)$")
_BL_URL_RE = re.compile(r'https?://[^\s\)"<>]+')
_BL_WRAPPED_URL_RE = re.compile(r'<?https?://[^\s\)"<>]+>?')
_BL_TRAILING_META_RE = re.compile(
    r"[ \t]*\([ \t]*(?:(?:repo|kind|priority|hold|hold-kind|hold-until):[ \t]*[^)]*|(?:since|merged|reported|done)[ \t]+[^)]*)[ \t]*\)[ \t]*$"
)
_BL_ART_1_RE = re.compile(r"[ \t]+-[ \t]+data/[^\s)]+/report\.md$")
_BL_ART_2_RE = re.compile(r"[ \t]+data/[^\s)]+/report\.md$")
_BL_ART_3_RE = re.compile(r"[ \t]+-[ \t]+local main$")
_BL_ART_4_RE = re.compile(r"[ \t]+local main$")
_BL_ART_5_RE = re.compile(r"[ \t]+-[ \t]*$")
_BL_BLOCKED_REASON_STRIP_RE = re.compile(r"[ \t]*blocked-by:[ \t]+[^\s)]+[ \t]+-[ \t]+.*$")
_BL_BLOCKED_TOKEN_STRIP_RE = re.compile(r"[ \t]*blocked-by:[ \t]+[^\s]+")
_BL_BLOCKED_IDS_RE = re.compile(r"blocked-by:[ \t]+([^\s)]+)")
_BL_BLOCKED_BY_RE = re.compile(r".*blocked-by:[ \t]*(?P<v>[^\s)]+).*")
_BL_BLOCKED_REASON_RE = re.compile(r".*blocked-by:[ \t]*[^\s)]+[ \t]+-[ \t]*(?P<v>.*)$")
_BL_HOLD_META_RE = re.compile(r".*\(hold:[ \t]*(?P<v>[^)]*)")
_BL_LOCAL_NOTE_RE = re.compile(r".*(?:^|[ \t]+-[ \t]+|[ \t])(?P<v>local main)$")
_BL_REPORT_PATH_RE = re.compile(r".*(?P<v>data/[^\s)]+/report\.md).*")
_BL_SCOUT_PREFIX_RE = re.compile(r"^SCOUT(?![A-Za-z0-9_])")
_BL_SHIP_PREFIX_RE = re.compile(r"^SHIP(?![A-Za-z0-9_])")
_BL_HOLD_SET_RE = re.compile(r"^Captain hold set:[ \t]*(?P<v>[0-9]{4}-[0-9]{2}-[0-9]{2}(?:T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)?)$")
_BL_RES_REC_RE = re.compile(r"^Resolution recorded by fm-(?:captain|decision)-hold\.$")
_BL_PULL_RE = re.compile(r"/pull/[0-9]+")
_BL_WS_RE = re.compile(r"[ \t]+")
_BL_META_CACHE = {}
_BL_META_WORD_CACHE = {}


def _bl_cap(text: str, pat) -> object:
    m = pat.search(text)
    if not m:
        return None
    return m.group("v").strip()


def _bl_metadata(rest: str, key: str):
    pat = _BL_META_CACHE.get(key)
    if pat is None:
        pat = re.compile(r".*(?:\(|,[ \t]*)" + re.escape(key) + r":[ \t]*(?P<v>[^,)]*)")
        _BL_META_CACHE[key] = pat
    return _bl_cap(rest, pat)


def _bl_metadata_word(rest: str, key: str):
    pat = _BL_META_WORD_CACHE.get(key)
    if pat is None:
        pat = re.compile(r".*(?:\(|,[ \t]*)" + re.escape(key) + r"[ \t]+(?P<v>[^,)]*)")
        _BL_META_WORD_CACHE[key] = pat
    return _bl_cap(rest, pat)


def _bl_strip_trailing_metadata(s: str) -> str:
    for _ in range(20):
        ns = _BL_TRAILING_META_RE.sub("", s)
        if ns == s:
            break
        s = ns
    return s


def _bl_clean_title(s: str) -> str:
    s = _bl_strip_trailing_metadata(s)
    s = _BL_ART_1_RE.sub("", s)
    s = _BL_ART_2_RE.sub("", s)
    s = _BL_ART_3_RE.sub("", s)
    s = _BL_ART_4_RE.sub("", s)
    s = _BL_ART_5_RE.sub("", s)
    s = _BL_WS_RE.sub(" ", s)
    return s.strip()


def _bl_timestamp_epoch(d):
    if not isinstance(d, str):
        return None
    try:
        if "T" in d:
            dt = datetime.datetime.strptime(d, "%Y-%m-%dT%H:%M:%SZ")
        else:
            dt = datetime.datetime.strptime(d + "T00:00:00Z", "%Y-%m-%dT%H:%M:%SZ")
        return int(dt.replace(tzinfo=datetime.timezone.utc).timestamp())
    except ValueError:
        return None


def _bl_decode_hold_reason(value):
    if not isinstance(value, str) or not value.startswith("fm-hold-v1:"):
        return value
    payload = value[len("fm-hold-v1:"):]
    try:
        raw = base64.b64decode(payload, validate=True)
        if base64.b64encode(raw).decode("ascii") != payload:
            return value
        return raw.decode("utf-8")
    except Exception:
        return value


def parse_backlog(backlog_path: str, snapshot_today: str, snapshot_now: str, age_days: int) -> dict:
    if not os.path.isfile(backlog_path):
        return {"path": backlog_path, "present": False, "records": []}
    records = []
    section = None
    order = 0
    sec_map = {"In flight": "in_flight", "Queued": "queued", "Done": "done"}
    with open(backlog_path, "r", encoding="utf-8", errors="replace") as fh:
        for raw_line in fh:
            line = raw_line.rstrip("\n")
            if _BL_SECTION_RE.match(line):
                sec_name = _BL_SECTION_RE.sub("", line).strip()
                section = sec_map.get(sec_name)
                continue
            if section is None or line.strip() == "":
                continue
            m = _BL_ROW_CHECK_RE.match(line)
            if m:
                check = m.group("check")
                rid = m.group("id").strip()
                rest = m.group("rest")
            else:
                m2 = _BL_ROW_BOLD_RE.match(line)
                if m2:
                    check = " "
                    rid = m2.group("id").strip()
                    rest = m2.group("rest")
                else:
                    m = None
            if m or (not m and 'm2' in locals() and m2):
                order += 1
                kind = _bl_metadata(rest, "kind")
                if kind is None:
                    if _BL_SCOUT_PREFIX_RE.match(rest):
                        kind = "scout"
                    elif _BL_SHIP_PREFIX_RE.match(rest):
                        kind = "ship"
                links = _BL_URL_RE.findall(rest)
                pr_url = next((u for u in links if _BL_PULL_RE.search(u)), None)
                merged = _bl_metadata_word(rest, "merged")
                reported = _bl_metadata_word(rest, "reported")
                done = _bl_metadata_word(rest, "done")
                if merged is not None:
                    comp = {"verb": "merged", "date": merged}
                elif reported is not None:
                    comp = {"verb": "reported", "date": reported}
                elif done is not None:
                    comp = {"verb": "done", "date": done}
                else:
                    comp = {"verb": None, "date": None}
                t = _BL_WRAPPED_URL_RE.sub("", rest)
                t = _BL_BLOCKED_REASON_STRIP_RE.sub("", t)
                t = _BL_BLOCKED_TOKEN_STRIP_RE.sub("", t)
                title = _bl_clean_title(t)
                b_ids = []
                for bid in _BL_BLOCKED_IDS_RE.findall(rest):
                    if bid not in b_ids:
                        b_ids.append(bid)
                br_raw = _bl_cap(rest, _BL_BLOCKED_REASON_RE)
                if br_raw is None:
                    br = None
                else:
                    br_c = _bl_clean_title(br_raw)
                    br = br_c if br_c != "" else None
                rec = {
                    "order": order,
                    "state": section,
                    "structured": True,
                    "id": rid,
                    "checked": check in ("x", "X"),
                    "title": title,
                    "repo": _bl_metadata(rest, "repo"),
                    "kind": kind,
                    "priority": _bl_metadata(rest, "priority"),
                    "hold_reason": _bl_cap(rest, _BL_HOLD_META_RE),
                    "hold_kind": _bl_metadata(rest, "hold-kind"),
                    "hold_until": _bl_metadata(rest, "hold-until"),
                    "hold_set": None,
                    "blocked_by": _bl_cap(rest, _BL_BLOCKED_BY_RE),
                    "blocked_by_ids": b_ids,
                    "blocked_reason": br,
                    "since": _bl_metadata_word(rest, "since"),
                    "merged": merged,
                    "reported": reported,
                    "done": done,
                    "completion": comp,
                    "links": links,
                    "pr_url": pr_url,
                    "report_path": _bl_cap(rest, _BL_REPORT_PATH_RE),
                    "local_note": _bl_cap(_bl_strip_trailing_metadata(rest), _BL_LOCAL_NOTE_RE),
                    "raw": line,
                    "body_lines": [],
                    "body_excerpt": None,
                }
                records.append(rec)
                m2 = None
            elif records and records[-1]["structured"] is True and line[:1] in (" ", "\t"):
                body = line.strip()
                if body:
                    records[-1]["body_lines"].append(body)
            else:
                order += 1
                records.append({
                    "order": order,
                    "state": section,
                    "structured": False,
                    "id": None,
                    "raw": line,
                    "body_lines": [],
                    "body_excerpt": None,
                })

    for rec in records:
        blines = rec["body_lines"]
        if blines:
            rec["hold_set"] = _bl_cap(blines[0], _BL_HOLD_SET_RE)
            if rec.get("local_note") is None:
                if not any(_BL_RES_REC_RE.search(b) for b in blines):
                    if blines[-1] == "local main":
                        rec["local_note"] = "local main"
            rec["body_excerpt"] = " ".join(blines)[:240]

    resolved_ids = {}
    for rec in records:
        if rec["structured"]:
            rid = rec["id"]
            resolved_ids[rid] = resolved_ids.get(rid, True) and (rec["state"] == "done")

    now_epoch = _bl_timestamp_epoch(snapshot_now)
    for rec in records:
        if rec["structured"]:
            unres = [b for b in rec["blocked_by_ids"] if resolved_ids.get(b) is not True]
            rec["unresolved_blocker_ids"] = unres
            st = rec["state"]
            if st == "in_flight" and rec["hold_reason"] is not None and rec["hold_kind"] is not None:
                role = "held"
            elif st == "in_flight" and rec["kind"] == "program":
                role = "program"
            elif st == "in_flight":
                role = "worker"
            elif st == "queued":
                role = "queued"
            else:
                role = "done"
            rec["current_role"] = role
            rec["requires_child_metadata"] = (role == "worker")
            from_ts = rec["hold_set"] if rec["hold_set"] is not None else rec["since"]
            from_epoch = _bl_timestamp_epoch(from_ts)
            if from_epoch is None or now_epoch is None:
                age = None
            else:
                age = math.floor((now_epoch - from_epoch) / 86400)
            rec["hold_age_days"] = age
            if rec["hold_kind"] != "captain" or rec["hold_reason"] is None or st == "done":
                bucket = None
            elif len(unres) > 0:
                bucket = "blocked"
            elif rec["hold_until"] is not None and rec["hold_until"] > snapshot_today:
                bucket = "dated"
            elif rec["hold_until"] is None and age is not None and age >= age_days:
                bucket = "aged"
            else:
                bucket = "live"
            rec["hold_bucket"] = bucket
            rec["captain_actionable"] = (bucket == "live")
            if rec["hold_reason"] is not None:
                rec["hold_reason"] = _bl_decode_hold_reason(rec["hold_reason"])

    return {"path": backlog_path, "present": True, "records": records}


def _tmux_target_in_panes(target: str, pane_lines: list) -> bool:
    for ln in pane_lines:
        parts = ln.split("\x1f", 5)
        if len(parts) < 6:
            continue
        sess, wid, widx, pid, pidx, wname = parts
        if not wid.startswith("@") or not pid.startswith("%"):
            continue
        if target in (
            pid,
            f"{sess}:{wname}",
            f"{sess}:{widx}",
            f"{sess}:{wid}",
            f"{sess}:{wname}.{pidx}",
            f"{sess}:{widx}.{pidx}",
        ):
            return True
    return False


def cmd_snapshot_prep(args: list) -> int:
    if len(args) != 1:
        return 2
    with open(args[0], "r", encoding="utf-8") as fh:
        cfg = json.load(fh)

    bl = parse_backlog(
        cfg["backlog_path"], cfg["today"], cfg["now"], int(cfg["age_days"])
    )
    _atomic_write_private(
        cfg["out_backlog"], json.dumps(bl, ensure_ascii=False, separators=(",", ":")) + "\n"
    )

    out_git = cfg.get("out_git") or ""
    if out_git:
        packed_cache = {}
        lines = []
        seen = set()
        for wt in cfg.get("worktrees") or []:
            if not wt or wt in seen or not os.path.isdir(wt):
                continue
            seen.add(wt)
            info = read_worktree_git(wt, "", packed_cache, with_push=False)
            row = _format_git_head_tsv_row(wt, info["branch"], info["head_sha"])
            if row:
                lines.append(row)
        _atomic_write_private(out_git, "".join(lines))

    nm_cfg = cfg.get("nm_batch")
    nm_out_dir = ""
    nm_pinned_script = os.path.join(os.path.dirname(os.path.realpath(__file__)), "fm-nm-snapshot.py")
    if nm_cfg and nm_cfg.get("lines") and os.path.isfile(nm_pinned_script) and not os.path.islink(nm_pinned_script):
        try:
            spec = importlib.util.spec_from_file_location("_fm_nm_snap_mod", nm_pinned_script)
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
            nm_out_dir = nm_cfg["out_dir"]
            mod.run_batch_lines(
                nm_cfg["lines"],
                nm_cfg["snapshot_file"],
                int(nm_cfg["schema_ver"]),
                int(nm_cfg["user_ver"]),
                float(nm_cfg["ttl"]),
                nm_out_dir,
            )
        except Exception:
            nm_out_dir = ""

    tmux_cfg = cfg.get("tmux")
    deadline_secs = float(cfg.get("deadline_secs") or 0)
    deadline_at = (time.monotonic() + deadline_secs) if deadline_secs > 0 else None
    if tmux_cfg and tmux_cfg.get("out_panes"):
        ep_timeout = float(tmux_cfg.get("endpoint_timeout") or 2)
        pane_timeout = float(tmux_cfg.get("pane_timeout") or 3)
        try:
            rem_ep = ep_timeout if deadline_at is None else min(ep_timeout, max(0.1, deadline_at - time.monotonic()))
            if deadline_at is None or time.monotonic() < deadline_at:
                p = subprocess.run(
                    [
                        "tmux", "list-panes", "-a", "-F",
                        "#{session_name}\x1f#{window_id}\x1f#{window_index}\x1f#{pane_id}\x1f#{pane_index}\x1f#{window_name}",
                    ],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.DEVNULL,
                    text=True,
                    encoding="utf-8",
                    errors="replace",
                    timeout=rem_ep,
                    check=False,
                )
            else:
                p = None
            pane_lines = [ln for ln in p.stdout.splitlines() if ln] if (p is not None and p.returncode == 0) else []
            if pane_lines and pane_lines[0].count("\x1f") >= 5:
                _atomic_write_private(tmux_cfg["out_panes"], "\n".join(pane_lines) + "\n")
                tail_dir = tmux_cfg.get("tail40_dir") or ""
                targets = tmux_cfg.get("targets") or []
                if tail_dir and targets:
                    _ensure_private_dir(tail_dir)
                    for item in targets:
                        if deadline_at is not None and time.monotonic() >= deadline_at:
                            break
                        tid = item.get("id") or ""
                        tgt = item.get("target") or ""
                        if not _safe_task_id(tid) or not tgt or not _tmux_target_in_panes(tgt, pane_lines):
                            continue
                        # Skip pane tail capture if nm-batch already selected a run for this ship task
                        if nm_out_dir:
                            sel_p = os.path.join(nm_out_dir, f"{tid}.select")
                            if os.path.isfile(sel_p) and not os.path.islink(sel_p):
                                try:
                                    with open(sel_p, "r", encoding="utf-8") as sfh:
                                        sel_val = sfh.read().strip()
                                    if sel_val.startswith("selected|"):
                                        continue
                                except OSError:
                                    pass
                        try:
                            rem_p = pane_timeout if deadline_at is None else min(pane_timeout, max(0.1, deadline_at - time.monotonic()))
                            cp = subprocess.run(
                                ["tmux", "capture-pane", "-p", "-t", tgt, "-S", "-40"],
                                stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL,
                                text=True,
                                encoding="utf-8",
                                errors="replace",
                                timeout=rem_p,
                                check=False,
                            )
                            if cp.returncode == 0:
                                _atomic_write_private(os.path.join(tail_dir, f"{tid}.tail40"), cp.stdout)
                                _atomic_write_private(os.path.join(tail_dir, f"{tid}.tail40.target"), tgt)
                                _atomic_write_private(os.path.join(tail_dir, f"{tid}.tail40.ok"), "1\n")
                        except Exception:
                            continue
        except Exception:
            pass
    return 0


def cmd_snapshot_init(args: list) -> int:
    # snapshot-init <backlog_path> <today> <now> <age_days> <out_backlog_json> [<out_git_tsv> <wt...>]
    if len(args) < 5:
        return 2
    backlog_path, today, now, age_days_s, out_backlog = args[:5]
    bl = parse_backlog(backlog_path, today, now, int(age_days_s))
    _atomic_write_private(out_backlog, json.dumps(bl, ensure_ascii=False, separators=(",", ":")) + "\n")
    if len(args) >= 6 and args[5]:
        out_git = args[5]
        wts = args[6:]
        packed_cache = {}
        lines = []
        seen = set()
        for wt in wts:
            if not wt or wt in seen or not os.path.isdir(wt):
                continue
            seen.add(wt)
            info = read_worktree_git(wt, "", packed_cache, with_push=False)
            row = _format_git_head_tsv_row(wt, info["branch"], info["head_sha"])
            if row:
                lines.append(row)
        _atomic_write_private(out_git, "".join(lines))
    return 0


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
        row = _format_git_head_tsv_row(wt, info["branch"], info["head_sha"])
        if row:
            lines.append(row)
    _atomic_write_private(out_file, "".join(lines))
    return 0


def _parse_meta(path: str) -> dict:
    meta = {}
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        for raw in fh:
            line = raw.rstrip("\r\n")
            if "=" in line:
                k, v = line.split("=", 1)
                meta[k] = v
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


def _build_tasks_list(manifest: dict) -> list:
    state_dir = manifest["state"]
    data_dir = manifest["data"]
    task_dir = manifest["task_dir"]
    tasks = []

    for item in manifest["tasks"]:
        tid = item["id"]
        if not _safe_task_id(tid):
            raise ValueError(f"unsafe task id in manifest: {tid!r}")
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

        observed_at, freshness = manifest["observed_at"], "fresh"
        observation = os.path.join(task_dir, f"{tid}.observed")
        if os.path.isfile(observation):
            with open(observation, encoding="utf-8") as stamp:
                observed_at, freshness = stamp.readline().rstrip("\n").split("\t")
        cs_out = dict(current_state)
        cs_out["observed_at"] = observed_at
        cs_out["freshness"] = freshness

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
                "freshness": freshness,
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
    return tasks


def cmd_assemble_tasks(args: list) -> int:
    if len(args) != 2:
        return 2
    manifest_path, out_tasks_path = args
    with open(manifest_path, "r", encoding="utf-8") as fh:
        manifest = json.load(fh)
    tasks = _build_tasks_list(manifest)
    _atomic_write_private(out_tasks_path, json.dumps(tasks, separators=(",", ":")) + "\n")
    return 0


def cmd_assemble_final(args: list) -> int:
    if len(args) != 1:
        return 2
    with open(args[0], "r", encoding="utf-8") as fh:
        cfg = json.load(fh)

    with open(cfg["backlog_file"], "r", encoding="utf-8") as fh:
        backlog = json.load(fh)
    if cfg.get("tasks_manifest_file"):
        with open(cfg["tasks_manifest_file"], "r", encoding="utf-8") as fh:
            tasks = _build_tasks_list(json.load(fh))
    else:
        with open(cfg["tasks_file"], "r", encoding="utf-8") as fh:
            tasks = json.load(fh)
    with open(cfg["contributions_file"], "r", encoding="utf-8") as fh:
        contributions = json.load(fh)
    if cfg.get("secondmate_current_file"):
        with open(cfg["secondmate_current_file"], "r", encoding="utf-8") as fh:
            sm_current = json.load(fh)
    else:
        sm_current = {
            "registry": {
                "present": False,
                "available": True,
                "complete": True,
                "reason": None,
                "provenance": "registered-table",
                "path": os.path.join(cfg["data"], "secondmates.md"),
                "freshness": {"status": "fresh", "observed_at": cfg["generated"]},
                "records": [],
                "input_truncated": False,
                "records_truncated": False,
                "reasons": [],
                "lines_in_window": 0,
                "records_in_window": 0,
            },
            "records": [],
            "total_registered": 0,
            "total": 0,
            "shown": 0,
            "truncated": 0,
        }
    if cfg.get("secondmate_landed_file"):
        with open(cfg["secondmate_landed_file"], "r", encoding="utf-8") as fh:
            sm_landed = json.load(fh)
    else:
        sm_landed = {"records": [], "truncated": [], "unreadable": [], "partial": []}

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


def _tail_lines(path: str, n: int) -> list:
    if not path or "\x00" in path or os.path.islink(path):
        return []
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(path, flags)
    except OSError:
        return []
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            os.close(fd)
            return []
        chunks = []
        total_bytes = 0
        nl_count = 0
        with os.fdopen(fd, "rb") as fh:
            fd = -1
            fh.seek(0, os.SEEK_END)
            pos = fh.tell()
            while pos > 0 and nl_count <= n and total_bytes < MAX_TRANSCRIPT_TAIL_BYTES:
                step = min(65536, pos, MAX_TRANSCRIPT_TAIL_BYTES - total_bytes)
                if step <= 0:
                    break
                pos -= step
                fh.seek(pos)
                chunk = fh.read(step)
                if not chunk:
                    break
                chunks.append(chunk)
                total_bytes += len(chunk)
                nl_count += chunk.count(b"\n")
        buf = b"".join(reversed(chunks))
        text = buf.decode("utf-8", errors="replace")
        lines = text.rstrip("\n").split("\n") if text else []
        return lines[-n:] if len(lines) > n else lines
    except OSError:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass
        return []


def _iso_to_epoch(ts: str) -> str:
    if not ts:
        return ""
    cleaned = re.sub(r"\.[^Z]*Z$", "Z", ts)
    if not cleaned.endswith("Z"):
        cleaned += "Z"
    try:
        dt = datetime.datetime.strptime(cleaned, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)
        return str(int(dt.timestamp()))
    except ValueError:
        return ""


def _transcript_metrics(path: str) -> tuple:
    lines = _tail_lines(path, 400)
    if not lines:
        return "", "", ""
    ts = ""
    for raw in lines[-200:]:
        if not raw or raw[0] != "{":
            continue
        try:
            obj = json.loads(raw)
        except ValueError:
            continue
        if isinstance(obj, dict) and obj.get("type") in ("turn_ended", "assistant"):
            v = obj.get("timestamp")
            if isinstance(v, str) and v and not _has_ctrl(v):
                ts = v
    epoch = _iso_to_epoch(ts) if ts else ""
    tok = ""
    for raw in lines:
        if not raw or raw[0] != "{":
            continue
        try:
            obj = json.loads(raw)
        except ValueError:
            continue
        if not isinstance(obj, dict):
            continue
        t = obj.get("type")
        if t == "system" and obj.get("subtype") == "compact_boundary":
            tok = ""
        elif t == "assistant":
            msg = obj.get("message")
            if isinstance(msg, dict):
                usage = msg.get("usage")
                if isinstance(usage, dict):
                    try:
                        total = (
                            int(usage.get("input_tokens") or 0)
                            + int(usage.get("cache_read_input_tokens") or 0)
                            + int(usage.get("cache_creation_input_tokens") or 0)
                        )
                    except (ValueError, TypeError):
                        continue
                    tok = str(total)
    return ts, epoch, tok


def _find_primary_transcript(session_id: str, claude_dir: str) -> str:
    if not session_id or _has_ctrl(session_id) or "/" in session_id or "\\" in session_id or ".." in session_id:
        return ""
    proj_root = os.path.join(claude_dir, "projects")
    if os.path.islink(proj_root) or not os.path.isdir(proj_root):
        return ""
    try:
        for entry in sorted(os.scandir(proj_root), key=lambda e: e.name):
            if entry.is_dir(follow_symlinks=False):
                cand = os.path.join(entry.path, f"{session_id}.jsonl")
                if not os.path.islink(cand) and os.path.isfile(cand):
                    return cand
    except OSError:
        pass
    return ""


def _find_worktree_transcript(wt: str, spawn_gen: str, claude_dir: str) -> tuple:
    m = SPAWN_GEN_RE.match(spawn_gen or "")
    if not m or not wt or _has_ctrl(wt):
        return "none", "", ""
    spawn_epoch = int(m.group(1))
    slug = NON_ALNUM_RE.sub("-", wt)
    pdir = os.path.join(claude_dir, "projects", slug)
    if os.path.islink(pdir) or not os.path.isdir(pdir):
        return "none", "", ""
    found = ""
    found_m = 0
    count = 0
    try:
        for entry in os.scandir(pdir):
            if not entry.name.endswith(".jsonl"):
                continue
            if not entry.is_file(follow_symlinks=False):
                continue
            try:
                mt = int(entry.stat(follow_symlinks=False).st_mtime)
            except OSError:
                continue
            if mt >= spawn_epoch:
                count += 1
                found = entry.path
                found_m = mt
    except OSError:
        return "none", "", ""
    if count > 1:
        return "ambiguous", "", ""
    if count == 1:
        return "ok", found, str(found_m)
    return "none", "", ""


def _footer_percent_from_pane(pane_text: str) -> str:
    plain = ANSI_CSI_RE.sub("", pane_text)
    if "until auto-compact" not in plain:
        return ""
    non_empty = [ln for ln in plain.splitlines() if ln.strip()]
    tail5 = non_empty[-5:]
    val = ""
    for ln in tail5:
        for pat in (FOOTER_RE_1, FOOTER_RE_2, FOOTER_RE_3):
            m = pat.match(ln)
            if m:
                val = m.group(1)
    if not val:
        return ""
    try:
        n = int(val, 10)
    except ValueError:
        return ""
    return str(n) if 0 <= n <= 100 else ""


def _clean_field(s: str) -> str:
    return s.replace("\r", " ").replace("\n", " ").replace("\t", " ").replace("\x1f", " ")


_AWK_NUM_RE = re.compile(r"^\s*([+-]?(?:\d+(?:\.\d*)?|\.\d+))")


def _awk_num(s: str) -> float:
    m = _AWK_NUM_RE.match(s)
    return float(m.group(1)) if m else 0.0


def _sgr_skip_color_payload(a: list, p: int, k: int) -> int:
    if ":" in a[p]:
        return p
    if p >= k - 1:
        return p
    mode = a[p + 1]
    code = mode.split(":", 1)[0] or "0"
    if ":" in mode:
        return p + 1
    if code == "5":
        return p + 2
    if code == "2":
        return p + 4
    return p + 1


def _sgr_fg38_is_dark(a: list, p: int, k: int, lumamax: float) -> bool:
    spec = a[p]
    if ":" in spec:
        f = spec.split(":")
        if len(f) < 5 or f[1] != "2":
            return False
        r, g, b = _awk_num(f[-3]), _awk_num(f[-2]), _awk_num(f[-1])
        return ((299.0 * r + 587.0 * g + 114.0 * b) / 1000.0) < lumamax
    if p + 1 >= k:
        return False
    if a[p + 1] != "2" or p + 4 >= k:
        return False
    r, g, b = _awk_num(a[p + 2]), _awk_num(a[p + 3]), _awk_num(a[p + 4])
    return ((299.0 * r + 587.0 * g + 114.0 * b) / 1000.0) < lumamax


def _strip_ghost_line(line: str, lumamax: float = 128.0) -> str:
    if "\x1b" not in line:
        return line
    out = []
    dim = False
    darkfg = False
    n = len(line)
    i = 0
    while i < n:
        c = line[i]
        if c == "\x1b":
            if i + 1 < n and line[i + 1] == "[":
                j = i + 2
                start_p = j
                while j < n and not ("@" <= line[j] <= "~"):
                    j += 1
                params = line[start_p:j]
                if j < n and line[j] == "m":
                    if params == "":
                        params = "0"
                    a = params.split(";")
                    k = len(a)
                    p = 0
                    while p < k:
                        v = a[p]
                        code = v.split(":", 1)[0] or "0"
                        if code == "38":
                            darkfg = _sgr_fg38_is_dark(a, p, k, lumamax)
                            p = _sgr_skip_color_payload(a, p, k)
                        elif code == "48" or code == "58":
                            p = _sgr_skip_color_payload(a, p, k)
                        elif code == "2":
                            dim = True
                        elif code == "0":
                            dim = False
                            darkfg = False
                        elif code == "22":
                            dim = False
                        elif code == "39":
                            darkfg = False
                        else:
                            cn = _awk_num(code)
                            if (30.0 <= cn <= 37.0) or (90.0 <= cn <= 97.0):
                                darkfg = False
                        p += 1
                if j < n:
                    i = j + 1
                    continue
            i += 1
            continue
        if not dim and not darkfg:
            out.append(c)
        i += 1
    return "".join(out)


def _strip_ghost_screen(text: str, lumamax: float = 128.0) -> str:
    if "\x1b" not in text:
        return text
    return "\n".join(_strip_ghost_line(ln, lumamax) for ln in text.split("\n"))


def cmd_heartbeat_batch(args: list) -> int:
    if len(args) != 2:
        return 2
    cfg_path, out_dir = args
    with open(cfg_path, "r", encoding="utf-8") as fh:
        cfg = json.load(fh)

    _ensure_private_dir(out_dir)
    claude_dir = cfg.get("claude_dir") or ""
    state_dir = cfg.get("state") or ""
    read_timeout = int(cfg.get("read_timeout") or 3)
    deadline_secs = float(cfg.get("deadline_secs") or 0)
    deadline_at = (time.monotonic() + deadline_secs) if deadline_secs > 0 else None
    primary_sid = cfg.get("primary_session_id") or ""

    # 1. Primary transcript metrics
    pt_path = _find_primary_transcript(primary_sid, claude_dir)
    if pt_path:
        pt_ts, pt_ep, pt_tok = _transcript_metrics(pt_path)
    else:
        pt_ts, pt_ep, pt_tok = "", "", ""
    _atomic_write_private(
        os.path.join(out_dir, "primary.tsv"),
        "\x1f".join([_clean_field(pt_path), _clean_field(pt_ts), _clean_field(pt_ep), _clean_field(pt_tok), "END"]) + "\n",
    )
    pt_nul_fields = [pt_path, pt_ts, pt_ep, pt_tok, "END"]
    if any("\x00" in f for f in pt_nul_fields):
        pt_nul_row = ["0", "", "", "", "", "END"]
    else:
        pt_nul_row = ["1"] + pt_nul_fields
    _atomic_write_private(
        os.path.join(out_dir, "primary.nul"),
        "".join(f + "\x00" for f in pt_nul_row),
    )

    snap_file = cfg.get("snapshot_file") or ""
    if not cfg.get("snapshot_ok") or not snap_file or not os.path.isfile(snap_file):
        _atomic_write_private(os.path.join(out_dir, "tasks.tsv"), "")
        _atomic_write_private(os.path.join(out_dir, "tasks.nul"), "")
        _atomic_write_private(os.path.join(out_dir, "git-heads.tsv"), "")
        return 0

    with open(snap_file, "r", encoding="utf-8") as fh:
        snap = json.load(fh)
    tasks = snap.get("tasks") or []

    # 2. Preload tmux pane metadata in ONE call if any local live tmux task exists
    need_tmux = any(
        (t.get("endpoint") or {}).get("exists") is True
        and not (t.get("remote") or {}).get("host")
        and t.get("backend") == "tmux"
        and (t.get("endpoint") or {}).get("target")
        for t in tasks
    )
    tmux_meta = {}
    if need_tmux and (deadline_at is None or time.monotonic() < deadline_at):
        try:
            rem_t = read_timeout if deadline_at is None else min(read_timeout, max(0.1, deadline_at - time.monotonic()))
            p = subprocess.run(
                [
                    "tmux", "list-panes", "-a", "-F",
                    "#{window_id}\x1f#{pane_id}\x1f#{pane_active}\x1f#{cursor_y}\x1f#{pane_tty}\x1f#{pane_current_command}\x1f#{session_name}:#{window_name}",
                ],
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=rem_t,
                check=False,
            )
            if p.returncode == 0:
                for raw in p.stdout.splitlines():
                    parts = raw.split("\x1f", 6)
                    if len(parts) == 7:
                        wid, pid, active, cy, tty, cmd, sw = parts
                        info = (cy, tty, cmd)
                        tmux_meta[pid] = info
                        if active == "1":
                            tmux_meta[sw] = info
                            tmux_meta[wid] = info
        except Exception:
            pass

    ps_by_tty = {}
    if tmux_meta and shutil.which("ps") in ("/bin/ps", "/usr/bin/ps") and (deadline_at is None or time.monotonic() < deadline_at):
        ttys = sorted({
            info[1][5:] for info in tmux_meta.values()
            if SAFE_TTY_RE.match(info[1]) and len(info[1]) > 5
        })
        if ttys:
            try:
                rem_t = read_timeout if deadline_at is None else min(read_timeout, max(0.1, deadline_at - time.monotonic()))
                pp = subprocess.run(
                    ["ps", "-t", ",".join(ttys), "-o", "tty=,pid=,pgid=,tpgid=,comm="],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.DEVNULL,
                    text=True,
                    encoding="utf-8",
                    errors="replace",
                    timeout=rem_t,
                    check=False,
                    env={**os.environ, "LC_ALL": "C"},
                )
                if pp.returncode == 0:
                    for tname in ttys:
                        ps_by_tty["/dev/" + tname] = []
                    for pline in pp.stdout.splitlines():
                        parts = pline.split(None, 4)
                        if len(parts) == 5:
                            ptty, ppid, ppgid, ptpgid, pcomm = parts
                            key = ptty if ptty.startswith("/dev/") else "/dev/" + ptty
                            if key not in ps_by_tty and not ptty.startswith(("/dev/", "tty")):
                                alt = "/dev/tty" + ptty
                                if alt in ps_by_tty:
                                    key = alt
                            if key in ps_by_tty:
                                ps_by_tty[key].append(f"{ppid} {ppgid} {ptpgid} {pcomm}")
            except Exception:
                ps_by_tty = {}

    packed_cache = {}
    skip_git = bool(cfg.get("skip_git")) or (not _git_is_real_binary())
    git_lines = []
    seen_wts = set()
    task_lines = []
    task_nul_records = []
    us = "\x1f"

    def u_obj(reason: str) -> dict:
        return {"unknown": True, "reason": reason}

    for t in tasks:
        tid = t.get("id") or ""
        if not tid:
            continue
        wt = ((t.get("paths") or {}).get("worktree") or {}).get("path") or ""
        branch = t.get("branch") or ""
        backend = t.get("backend") or ""
        ep = t.get("endpoint") or {}
        target = ep.get("target") or ""
        ep_exists = ep.get("exists")
        exists_str = "" if ep_exists is None else ("true" if ep_exists else "false")
        remote = (t.get("remote") or {}).get("host") or ""
        harness = t.get("harness") or ""
        spawn_gen = t.get("spawn_gen") or ""
        kind = t.get("kind") or ""

        cs = t.get("current_state") or {}
        snapshot_run = ""
        if cs.get("source") == "run-step" and isinstance(cs.get("detail"), str):
            detail = cs["detail"]
            dparts = detail.split(" \u00b7 ")
            if len(dparts) > 1 and dparts[-1].startswith("pr="):
                dparts = dparts[:-1]
            tail_part = dparts[-1] if dparts else ""
            rm = RUN_ID_FIELD_RE.match(tail_part)
            if rm:
                snapshot_run = rm.group(1)

        terminal_json = json.dumps({
            "backend": t.get("backend") or u_obj("no backend recorded"),
            "target": ep.get("target") if ep.get("target") else u_obj("no endpoint recorded"),
            "exists": ep_exists if isinstance(ep_exists, bool) else u_obj("endpoint not read"),
            "observed_at": ep.get("observed_at"),
            "freshness": ep.get("freshness"),
        }, separators=(",", ":"))
        stage_json = json.dumps({
            "state": cs.get("state") or "unknown",
            "source": cs.get("source") or "unknown",
            "detail": cs.get("detail") if cs.get("detail") is not None else None,
            "observed_at": cs.get("observed_at"),
            "freshness": cs.get("freshness"),
        }, separators=(",", ":"))
        pr = t.get("pr") or {}
        if pr.get("head"):
            pr_head_val = pr["head"]
        elif pr.get("url"):
            pr_head_val = u_obj("PR head not recorded")
        else:
            pr_head_val = None
        pr_head_json = json.dumps(pr_head_val, separators=(",", ":"))
        hints = t.get("hints") or {}
        open_dec_val = hints.get("open_decisions") if hints.get("open_decisions") is not None else u_obj("open decisions not read")
        open_decisions_json = json.dumps(open_dec_val, separators=(",", ":"))

        local_wt = "" if remote else wt

        # Transcript
        tr_status, tr_path, tr_mtime = ("none", "", "")
        tr_ts, tr_ep, tr_tok = ("", "", "")
        if harness == "claude" and local_wt:
            tr_status, tr_path, tr_mtime = _find_worktree_transcript(local_wt, spawn_gen, claude_dir)
            if tr_status == "ok" and tr_path:
                tr_ts, tr_ep, tr_tok = _transcript_metrics(tr_path)

        # .hash-* mtime
        hash_mtime = ""
        if target and kind != "secondmate":
            # Match bash $(window_key "$target"): fold :/. to _ and strip trailing newlines.
            wkey = target.replace(":", "_").replace("/", "_").replace(".", "_").rstrip("\n")
            if wkey and "\x00" not in wkey and "/" not in wkey and "\\" not in wkey and ".." not in wkey:
                hfile = os.path.join(state_dir, f".hash-{wkey}")
                if not os.path.islink(hfile) and os.path.isfile(hfile):
                    try:
                        hash_mtime = str(int(os.lstat(hfile).st_mtime))
                    except OSError:
                        pass

        # Inbox unhandled count
        inbox_dir = os.path.join(state_dir, f"{tid}.inbox") if _safe_task_id(tid) else ""
        if inbox_dir and os.path.isdir(inbox_dir) and not os.path.islink(inbox_dir):
            cnt = 0
            try:
                for ent in os.scandir(inbox_dir):
                    if ent.name.endswith(".msg") and ent.is_file(follow_symlinks=False):
                        cnt += 1
            except OSError:
                pass
            inbox_val = str(cnt)
        else:
            inbox_val = "UNKNOWN"

        # Git info (branch, HEAD sha, remote push ref/sha)
        git_br, git_br_rc, git_sha, push_ref, push_sha = "", "", "", "", ""
        if skip_git:
            git_br_rc = "SKIP"
        elif local_wt and os.path.isdir(local_wt):
            ginfo = read_worktree_git(local_wt, branch, packed_cache, with_push=True, timeout=read_timeout, use_direct=True)
            git_br = ginfo["branch"]
            git_br_rc = str(ginfo["branch_rc"])
            git_sha = ginfo["head_sha"]
            push_ref = ginfo["push_ref"]
            push_sha = ginfo["push_sha"]
            if local_wt not in seen_wts:
                grow = _format_git_head_tsv_row(local_wt, git_br, git_sha)
                if grow:
                    seen_wts.add(local_wt)
                    git_lines.append(grow)

        # Tmux pane capture + metadata + context footer percent
        pane_file, pane_cy, pane_tty, pane_cmd, pane_pct, pane_timeout = "", "", "", "", "", "0"
        if ep_exists is True and not remote and backend == "tmux" and target and _safe_task_id(tid) \
                and (deadline_at is None or time.monotonic() < deadline_at):
            tkey = target.lstrip("=")
            if ":" in tkey:
                s_part, w_part = tkey.split(":", 1)
                tkey = f"{s_part}:{w_part.lstrip('=')}"
            meta_info = tmux_meta.get(tkey)
            if meta_info:
                pane_cy, pane_tty, pane_cmd = meta_info
                try:
                    rem_t = read_timeout if deadline_at is None else min(read_timeout, max(0.1, deadline_at - time.monotonic()))
                    cap = subprocess.run(
                        ["tmux", "capture-pane", "-e", "-p", "-t", target, "-S", "0", "-E", "-"],
                        stdout=subprocess.PIPE,
                        stderr=subprocess.DEVNULL,
                        text=True,
                        encoding="utf-8",
                        errors="replace",
                        timeout=rem_t,
                        check=False,
                    )
                    if cap.returncode == 0:
                        pf = os.path.join(out_dir, f"{tid}.pane")
                        _atomic_write_private(pf, cap.stdout)
                        plain_text = ANSI_CSI_RE.sub("", cap.stdout)
                        _atomic_write_private(pf + ".plain", plain_text)
                        _atomic_write_private(pf + ".ghost", _strip_ghost_screen(cap.stdout))
                        ps_lines = ps_by_tty.get(pane_tty) or []
                        if ps_lines:
                            _atomic_write_private(pf + ".ps", "\n".join(ps_lines) + "\n")
                        pane_file = pf
                        pane_pct = _footer_percent_from_pane(cap.stdout)
                except subprocess.TimeoutExpired:
                    pane_timeout = "1"
                except Exception:
                    pass

        fields = [
            tid, wt, branch, backend, target, exists_str, remote, harness, spawn_gen, kind,
            snapshot_run, terminal_json, stage_json, pr_head_json, open_decisions_json,
            tr_status, tr_path, tr_mtime, tr_ts, tr_ep, tr_tok,
            hash_mtime, inbox_val,
            git_br, git_br_rc, git_sha, push_ref, push_sha,
            pane_file, pane_cy, pane_tty, pane_cmd, pane_pct, pane_timeout, "END",
        ]
        str_fields = [str(f) for f in fields]
        task_lines.append(us.join(_clean_field(f) for f in str_fields) + "\n")
        if any("\x00" in f for f in str_fields):
            nul_row = ["0"] + [""] * len(str_fields)
        else:
            nul_row = ["1"] + str_fields
        task_nul_records.append("".join(f + "\x00" for f in nul_row))

    _atomic_write_private(os.path.join(out_dir, "tasks.tsv"), "".join(task_lines))
    _atomic_write_private(os.path.join(out_dir, "tasks.nul"), "".join(task_nul_records))
    _atomic_write_private(os.path.join(out_dir, "git-heads.tsv"), "".join(git_lines))
    return 0


def _parse_weekly_allowance(raw_file: str, stopped: bool) -> dict:
    if stopped or not raw_file or not os.path.isfile(raw_file) or os.path.getsize(raw_file) == 0:
        return {"unknown": True, "reason": "quota-axi could not be read"}
    try:
        with open(raw_file, "r", encoding="utf-8") as fh:
            data = json.load(fh)
    except Exception:
        return {"unknown": True, "reason": "quota-axi output was not readable"}
    if not isinstance(data, dict):
        return {"unknown": True, "reason": "quota-axi output was not readable"}
    windows = []
    for p in data.get("providers") or []:
        if not isinstance(p, dict):
            continue
        prov = p.get("id") or p.get("name") or p.get("provider") or "unknown"
        for w in p.get("windows") or []:
            if not isinstance(w, dict):
                continue
            wid = w.get("id") or ""
            wkind = w.get("kind") or ""
            if not (WEEKLY_ID_RE.search(wid) or wkind == "weekly"):
                continue
            left = None
            if isinstance(w.get("percentRemaining"), (int, float)) and not isinstance(w.get("percentRemaining"), bool):
                left = w["percentRemaining"]
            elif isinstance(w.get("percent_remaining"), (int, float)) and not isinstance(w.get("percent_remaining"), bool):
                left = w["percent_remaining"]
            elif isinstance(w.get("percentUsed"), (int, float)) and not isinstance(w.get("percentUsed"), bool):
                left = 100 - w["percentUsed"]
            if left is not None:
                windows.append({
                    "provider": prov,
                    "id": wid or "unknown",
                    "percent_remaining": left,
                })
    if not windows:
        return {"unknown": True, "reason": "no weekly model allowance window"}
    return {"status": "ok", "windows": windows}


def cmd_heartbeat_publish(args: list) -> int:
    if len(args) != 1:
        return 2
    with open(args[0], "r", encoding="utf-8") as fh:
        cfg = json.load(fh)

    weekly = _parse_weekly_allowance(cfg.get("weekly_raw_file") or "", bool(cfg.get("stopped")))

    ready_pr = {"unknown": True, "reason": "ready-pr discovery unreadable"}
    rpr_file = cfg.get("ready_pr_file") or ""
    if rpr_file and os.path.isfile(rpr_file):
        try:
            with open(rpr_file, "r", encoding="utf-8") as fh:
                rpr_obj = json.load(fh)
            if isinstance(rpr_obj, dict):
                ready_pr = rpr_obj
        except Exception:
            pass

    with open(cfg["primary_file"], "r", encoding="utf-8") as fh:
        primary_obj = json.load(fh)

    rows = []
    rows_file = cfg.get("rows_file") or ""
    if rows_file and os.path.isfile(rows_file):
        with open(rows_file, "r", encoding="utf-8") as fh:
            for ln in fh:
                ln = ln.strip()
                if not ln:
                    continue
                rows.append(json.loads(ln))

    if cfg.get("snapshot_ok"):
        with open(cfg["snapshot_file"], "r", encoding="utf-8") as fh:
            snap = json.load(fh)
        snapshot_meta = {
            "ok": True,
            "schema": snap.get("schema"),
            "generated": snap.get("generated"),
            "failure": None,
        }
        seen = {r.get("id") for r in rows}
        u = {"unknown": True, "reason": "heartbeat stopped before this task was read"}
        for st in snap.get("tasks") or []:
            tid = st.get("id")
            if tid not in seen:
                cs = st.get("current_state") or {}
                rows.append({
                    "id": tid,
                    "terminal": u,
                    "session": u,
                    "last_turn": u,
                    "composer_state": "unknown",
                    "context_left": u,
                    "stage": {
                        "state": cs.get("state") or "unknown",
                        "source": cs.get("source") or "unknown",
                        "detail": cs.get("detail") if cs.get("detail") is not None else None,
                        "observed_at": cs.get("observed_at"),
                        "freshness": cs.get("freshness"),
                    },
                    "last_commit": u,
                    "last_push": u,
                    "pr_head": u,
                    "no_mistakes_run": u,
                    "last_output_time": u,
                    "open_asks": {"decisions": u, "inbox_unhandled": u},
                })
        rows.sort(key=lambda r: r.get("id") or "")
    else:
        snapshot_meta = {
            "ok": False,
            "schema": None,
            "generated": None,
            "failure": {"reason": cfg.get("snapshot_failure") or "snapshot not read"},
        }
        rows = []

    failures = []
    fail_file = cfg.get("failures_file") or ""
    if fail_file and os.path.isfile(fail_file):
        with open(fail_file, "r", encoding="utf-8", errors="replace") as fh:
            failures = [ln for ln in fh.read().splitlines() if ln]

    failure_obj = None if not failures else {"reason": "; ".join(failures[:10]), "count": len(failures)}
    ledger = {
        "schema": "fm-heartbeat.v1",
        "generated": cfg["generated"],
        "generated_epoch": int(cfg["generated_epoch"]),
        "published_epoch": int(time.time()),
        "fm_home": cfg["fm_home"],
        "stale_after_secs": cfg["stale_after_secs"],
        "throttled": bool(cfg["throttled"]),
        "snapshot": snapshot_meta,
        "primary": primary_obj,
        "tasks": rows,
        "weekly_allowance": weekly,
        "ready_pr_discovery": ready_pr,
        "failure": failure_obj,
    }
    _atomic_write_private(cfg["ledger_path"], json.dumps(ledger, ensure_ascii=False, indent=2) + "\n")
    return 0


def _status_unstamped(line: str) -> str:
    # Mirror bin/fm-classify-lib.sh:_fm_status_unstamped (lines 724-735):
    # strip every [at=...] tag occurring before the first head/note colon so
    # colons inside timestamps (e.g. [at=10:30]) never move the note boundary.
    rest = line
    keep = []
    while True:
        start = rest.find("[at=")
        if start == -1:
            break
        end = rest.find("]", start + 4)
        if end == -1:
            break
        before = rest[:start]
        if ":" in before:
            break
        keep.append(before[:-1] if before.endswith(" ") else before)
        rest = rest[end + 1:]
    return "".join(keep) + rest


def _status_line_verb(line: str) -> str:
    unstamped = _status_unstamped(line)
    head = unstamped.split(":", 1)[0]
    head = head.split("[", 1)[0]
    head = head.strip()
    if "corr=" in head:
        toks = head.split()
        if toks:
            first = toks[0]
            kept = [t for t in toks[1:] if not CORR_TOKEN_RE.match(t)]
            head = " ".join([first] + kept)
    return head


def _status_line_note(line: str) -> str:
    # Mirror bin/fm-classify-lib.sh:_fm_status_line_note_into (lines 953-968).
    unstamped = _status_unstamped(line)
    if ":" not in unstamped:
        return unstamped
    head_part, _, note = unstamped.partition(":")
    note = note.lstrip()
    if not re.search(r"\[key=[^\]]+\]", head_part):
        km = re.match(r"\[key=([A-Za-z0-9._-]+)\]\s*", note)
        if km:
            note = note[km.end():]
    return note


def _status_done_pr_url(status_path: str) -> str:
    last_done = ""
    try:
        with open(status_path, "r", encoding="utf-8", errors="replace") as fh:
            for raw in fh:
                line = raw.rstrip("\r\n")
                if _status_line_verb(line) == "done":
                    last_done = line
    except FileNotFoundError:
        return ""
    if not last_done:
        return ""
    note = _status_line_note(last_done)
    handoff = re.match(r"PR (https?://\S+)", note)
    if handoff:
        return handoff.group(1)
    urls = PR_URL_RE.findall(note)
    return urls[-1] if urls else ""


def cmd_stale_prescreen(args: list) -> int:
    # stale-prescreen <state-dir> <snapshot-epoch> <stale-days> <out-tsv>
    if len(args) != 4:
        return 2
    state_dir, epoch_s, stale_days_s, out_path = args
    try:
        now_epoch = int(epoch_s)
        stale_days = int(stale_days_s)
    except ValueError:
        return 2
    rows = []
    if os.path.islink(state_dir):
        return 1
    if os.path.isdir(state_dir):
        try:
            names = sorted(
                n for n in os.listdir(state_dir)
                if not n.startswith(".") and n.endswith(".meta")
            )
        except OSError:
            return 1
        for name in names:
            tid = name[:-5]
            meta_path = os.path.join(state_dir, name)
            if not _safe_task_id(tid):
                return 1
            if os.path.islink(meta_path) or not os.path.isfile(meta_path):
                rows.append(f"keep\x1f{tid}\x1f\x1f\n")
                continue
            try:
                st = os.stat(meta_path)
                m = _parse_meta(meta_path)
            except OSError:
                return 1
            kind = m.get("kind") or "ship"
            remote_host = m.get("remote_host") or ""
            if kind == "secondmate" or remote_host:
                rows.append(f"keep\x1f{tid}\x1f\x1f\n")
                continue
            gen = m.get("spawn_gen") or ""
            gm = STALE_SPAWN_GEN_EPOCH_RE.match(gen)
            if gm:
                task_epoch = int(gm.group(1))
            else:
                task_epoch = int(st.st_mtime)
            secs = max(0, now_epoch - task_epoch)
            if (secs // 86400) < stale_days:
                rows.append(f"keep\x1f{tid}\x1f\x1f\n")
                continue
            pr = m.get("pr") or ""
            if not pr:
                status_path = os.path.join(state_dir, f"{tid}.status")
                if os.path.islink(status_path) or (os.path.exists(status_path) and not os.path.isfile(status_path)):
                    rows.append(f"keep\x1f{tid}\x1f\x1f\n")
                    continue
                try:
                    pr = _status_done_pr_url(status_path)
                except OSError:
                    return 1
            if pr:
                rows.append(f"keep\x1f{tid}\x1f\x1f\n")
                continue
            backend = m.get("backend") or "tmux"
            if backend == "orca" and m.get("terminal"):
                target = m["terminal"]
            elif backend == "t3code" and m.get("t3_thread_id"):
                target = m["t3_thread_id"]
            else:
                target = m.get("window") or ""
                if backend == "tmux" and not target and m.get("tmux_window_id"):
                    target = m["tmux_window_id"]
            if _has_ctrl(backend) or _has_ctrl(target) or (
                backend == "orca" and any(c.isspace() for c in target)
            ):
                rows.append(f"keep\x1f{tid}\x1f\x1f\n")
                continue
            if not target:
                rows.append(f"stale_unknown\x1f{tid}\x1f{backend}\x1f\n")
            else:
                rows.append(f"probe\x1f{tid}\x1f{backend}\x1f{target}\n")
    _atomic_write_private(out_path, "".join(rows))
    return 0


def main() -> int:
    if len(sys.argv) < 2:
        return 2
    sub = sys.argv[1]
    if sub == "snapshot-prep":
        return cmd_snapshot_prep(sys.argv[2:])
    if sub == "snapshot-init":
        return cmd_snapshot_init(sys.argv[2:])
    if sub == "git-batch":
        return cmd_git_batch(sys.argv[2:])
    if sub == "assemble-tasks":
        return cmd_assemble_tasks(sys.argv[2:])
    if sub == "assemble-final":
        return cmd_assemble_final(sys.argv[2:])
    if sub == "stale-prescreen":
        return cmd_stale_prescreen(sys.argv[2:])
    if sub == "heartbeat-batch":
        return cmd_heartbeat_batch(sys.argv[2:])
    if sub == "heartbeat-publish":
        return cmd_heartbeat_publish(sys.argv[2:])
    return 2


if __name__ == "__main__":
    sys.exit(main())
